"""Turn raw model answers into clean issue rows: validate, clamp, map to the full image, merge."""
from __future__ import annotations

import math
import re
from collections.abc import Iterable

from . import grain, judge, prompts
from .images import Box, clamp_box, covered, from_crop, iou
from .people import People, face_frame

Issue = dict  # columns of the `issues` table except id and image_id

_FULL_FRAME: Box = (0.0, 0.0, 1.0, 1.0)
_BODY = {"hands", "limbs", "anatomy"}
_HEAD = {"face", "eyes", "teeth"}


def make_issue(category: str, severity: int, confidence: float, description: str, detector: str,
               box: Box | None = None) -> Issue:
    x, y, w, h = (round(v, 5) for v in box) if box else (None,) * 4
    return {
        "category": category, "severity": severity, "confidence": round(confidence, 3),
        "description": description, "detector": detector, "x": x, "y": y, "w": w, "h": h,
    }


def box_of(issue: Issue) -> Box | None:
    return None if issue["x"] is None else (issue["x"], issue["y"], issue["w"], issue["h"])


def _finite(value) -> float | None:
    if isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return number if math.isfinite(number) else None


def _parse_box(raw) -> Box | None:
    if not isinstance(raw, dict):
        return None
    edges = [_finite(raw.get(k)) for k in ("x1", "y1", "x2", "y2")]
    if any(e is None for e in edges):
        return None
    x1, y1, x2, y2 = (min(1000.0, max(0.0, e)) / 1000 for e in edges)
    return clamp_box(min(x1, x2), min(y1, y2), abs(x2 - x1), abs(y2 - y1))


def parse_issues(answer: dict, categories: Iterable[str], detector: str, frame: Box = _FULL_FRAME) -> list[Issue]:
    allowed = set(categories)
    raw_list = answer.get("issues")
    issues = []
    for raw in raw_list[:20] if isinstance(raw_list, list) else []:
        if not isinstance(raw, dict):
            continue
        description = " ".join(str(raw.get("description") or "").split())[:300]
        severity, confidence = _finite(raw.get("severity")), _finite(raw.get("confidence"))
        if not description or severity is None:
            continue
        if confidence is None:
            confidence = 0.5
        elif 1 < confidence <= 100:
            confidence /= 100  # some models answer in percent
        box = _parse_box(raw.get("box"))
        category = raw.get("category")
        issues.append(make_issue(
            category if category in allowed else "other",
            int(min(5, max(1, round(severity)))), min(1.0, max(0.0, confidence)), description, detector,
            # A problem found in a crop is at least somewhere in that crop.
            from_crop(box, frame) if box else (None if frame == _FULL_FRAME else frame),
        ))
    return issues


_MISSING_DIGIT = re.compile(
    r"\b(?:missing|lacks?|lacking|without|absent)\b[^.]*\b(?:fingers?|thumbs?|digits?|pinky)\b"
    r"|\b(?:fingers?|thumbs?|digits?|pinky)\b[^.]*\b(?:missing|absent)\b"
    r"|\bonly (?:one|two|three|four|[1-4]) (?:visible )?(?:fingers?|digits?)\b", re.I)
_EITHER_OR = re.compile(r"\bmissing or (?:fused|merged|malformed|deformed) ", re.I)
_OTHER_DEFECT = re.compile(
    r"fus|melt|merg|split|extra|deform|malform|distort|stump|sever|bent|twist|float|detach|joint|webbed|blend", re.I)


def missing_digit(issue: Issue) -> bool:
    text = _EITHER_OR.sub("missing ", issue["description"])
    return issue["category"] in _BODY and bool(_MISSING_DIGIT.search(text)) and not _OTHER_DEFECT.search(text)


def drop_hidden_digits(answer: dict, found: list[Issue]) -> tuple[list[Issue], list[Issue]]:
    """(kept, dropped). A finger behind the palm is hidden, not missing, but the model often calls it missing with full
    confidence. The claim counts only when the model also says that the place where it should attach is in plain view.
    Even then it asks for a look instead of failing the image."""
    hands = answer.get("hands")
    hands = [h for h in hands if isinstance(h, dict)] if isinstance(hands, list) else []

    def gone(h: dict) -> bool:
        if h.get("partly_hidden") is True:
            return False
        if "missing_in_plain_view" in h:
            return (_finite(h["missing_in_plain_view"]) or 0) >= 1
        n = _finite(h.get("fingers_visible"))  # saved before the model was asked; one or two unseen is an ordinary pose
        return n is not None and 0 < n <= 2

    if any(gone(h) for h in hands):
        return [{**i, "severity": min(i["severity"], 4)} if missing_digit(i) else i for i in found], []
    return [i for i in found if not missing_digit(i)], [i for i in found if missing_digit(i)]


_MERGED = re.compile(r"fus|merg|melt|blend|webbed", re.I)
_PART = re.compile(r"\b(?:finger|thumb|pinky|digit|hand)s?\b", re.I)


def serious(found: list[Issue]) -> bool:
    return any(i["category"] in _BODY and i["severity"] >= 3 for i in found)


def needs_second_look(issue: Issue) -> bool:
    """Arms, legs and bodies get no close-up of their own, and one such complaint can fail an image."""
    return issue["category"] in ("limbs", "anatomy") and issue["severity"] >= 4


# ---- spot checks ----

_ABOUT = {category: about for about, categories in prompts.SPOTS.items() for category in categories}
_ASK = "ask"  # on an issue while it is being worked on: whether another look has to settle it, when that isn't the usual rule


def needs_confirming(issue: Issue) -> bool:
    """A serious complaint from one look counts only when a second, neutral look at that place confirms it. Hands with a
    close-up have been seen twice and by the hand checker already."""
    return issue["category"] in _ABOUT and issue["severity"] >= 3 and issue.get(_ASK, issue["detector"] in ("vlm:full", "vlm:face"))


def spot_of(issue: Issue, faces: Iterable[Box]) -> tuple[str, Box]:
    """What to ask about, and where. Every complaint about one head is one question."""
    about, box = _ABOUT[issue["category"]], box_of(issue) or _FULL_FRAME
    if about == "head" and (face := max(faces, key=lambda f: covered(box, face_frame(f) or f), default=None)) and covered(box, face_frame(face) or face) > 0.6:
        return about, tuple(face)
    return about, box


def _same_spot(a: tuple[str, Box], b: tuple[str, Box]) -> bool:
    """One answer holds for both. A large area says little about something small in it."""
    size = lambda box: box[2] * box[3]
    small, large = sorted((a[1], b[1]), key=size)
    return a[0] == b[0] and (iou(small, large) > 0.3 or covered(small, large) > 0.7 and size(small) > 0.15 * size(large))


def spots(found: list[Issue], faces: Iterable[Box], most: int) -> list[tuple[str, Box]]:
    """Up to `most` places that need another look, the worst first."""
    places: list[tuple[str, Box]] = []
    for issue in sorted(filter(needs_confirming, found), key=lambda i: i["severity"] * i["confidence"] * (0.5 if _ABOUT[i["category"]] == "thing" else 1), reverse=True):
        place = spot_of(issue, faces)
        if len(places) < most and not any(_same_spot(place, p) for p in places):
            places.append(place)
    return places


def was_checked(place: tuple[str, Box], records: list[dict]) -> bool:
    return any(r["kind"] == "spot" and _same_spot(place, (r["about"], tuple(r["spot"]))) for r in records)


def counted_too_many(full_answer: dict) -> set[str]:
    """What the look at the whole image counted more of than one person can have."""
    people = full_answer.get("people")
    people = [p for p in people if isinstance(p, dict)] if isinstance(people, list) else []
    most = lambda key: max((_finite(p.get(key)) or 0 for p in people), default=0)
    return ({"body"} if max(most("arms_visible"), most("legs_visible")) > 2 else set()) | ({"head"} if most("heads") > 1 else set())


def settle(found: list[Issue], records: list[dict], faces: Iterable[Box], too_many: set[str] = frozenset()) -> tuple[list[Issue], list[Issue]]:
    """(kept, dropped) after the spot checks. A complaint that nobody checked, as in grades from before there were such
    checks, asks for a look. It can't fail an image, however many there are. The same goes for one that was found to be
    fine although the first look had also counted `too_many`, and for one the model wasn't sure about: a person should decide."""
    checks = [((r["about"], tuple(r["spot"])), r["answer"]) for r in records if r["kind"] == "spot" and isinstance(r.get("answer"), dict)]
    kept, dropped, unchecked = [], [], []
    for issue in found:
        if not needs_confirming(issue):
            kept.append(issue)
            continue
        place = spot_of(issue, faces)
        answer = next((a for spot, a in checks if _same_spot(place, spot)), None)
        verdict = answer and answer.get("verdict")
        if verdict == "fine" and place[0] in too_many:
            unchecked.append(issue)
            kept.append(issue)
        elif verdict == "fine":
            dropped.append(issue)
        elif verdict == "defect":
            severity = max(3, min(issue["severity"], int(_finite(answer.get("severity")) or 3) + 1))
            what = " ".join(str(answer.get("what") or "").split())[:300]
            kept.append({**issue, "severity": severity, "confidence": max(issue["confidence"], 0.8), "description": what or issue["description"]})
        else:  # nobody asked, or the model couldn't tell
            unchecked.append(issue)
            kept.append(issue)
    if unchecked:
        worst = max(unchecked, key=lambda i: i["severity"] * i["confidence"])
        kept = [({**i, "severity": 3} if i is worst else _soften(i, 2)) if any(i is u for u in unchecked) else i for i in kept]
    clean = lambda issues: [{k: v for k, v in i.items() if k != _ASK} for i in issues]
    return dedupe(clean(kept)), clean(dropped)


def not_a_face(answer: dict) -> bool:
    return answer.get("is_face") is False


def _one_digit_merged(issue: Issue) -> bool:
    """The claim that a single finger has melted into something, not the whole hand."""
    part = _PART.search(issue["description"])
    return bool(_MERGED.search(issue["description"]) and part) and part[0].lower() in ("finger", "thumb", "pinky", "digit")


def _counted(answer: dict) -> bool:
    """Whether the model could tell the fingers of every hand apart. Then they have not melted into a mass."""
    counts = [_finite(h.get("fingers_visible")) for h in answer.get("hands") or [] if isinstance(h, dict)]
    return bool(counts) and all(n is not None and 4 <= n <= 5 for n in counts)


def doubt(answer: dict, found: list[Issue]) -> list[Issue]:
    """For answers from a time when only one view was asked for: a finger resting on something is easily taken for one
    that has melted into it, so such a claim counts for less when the fingers could all be counted."""
    if not _counted(answer):
        return found
    return [_soften(i, 2 if _one_digit_merged(i) else 3) if i["category"] in _BODY and _MERGED.search(i["description"]) else i
            for i in found]


def closer_frame(frame: Box) -> Box:
    """The middle of a hand close-up, for the second view."""
    x, y, w, h = frame
    return x + w * 0.15, y + h * 0.15, w * 0.7, h * 0.7


def mirrored(box: Box) -> Box:
    return 1 - box[0] - box[2], *box[1:]


def _hand_view(answer: dict, categories: tuple[str, ...], frame: Box) -> tuple[list[Issue], list[Issue]]:
    found, dropped = drop_hidden_digits(answer, parse_issues(answer, categories, "vlm:hand", frame))
    if extra := finger_count_issue(answer, found, frame):
        found.append(extra)
    return found, dropped


def two_views(answer: dict, again: dict, categories: tuple[str, ...], frame: Box) -> tuple[list[Issue], list[Issue]]:
    """(found, dropped) for a hand that was looked at twice. The closer view sees more, the wide one also sees what lies
    beside the hand. A problem seen in only one of them asks for a look. It takes both to fail an image."""
    wide, dropped = _hand_view(answer, categories, frame)
    near = []
    for issue in _hand_view(again, categories, mirrored(closer_frame(frame)))[0]:  # the closer view was mirrored
        x, y, w, h = mirrored(box_of(issue))
        near.append({**issue, "x": round(x, 5), "y": round(y, 5), "w": w, "h": h})

    def weigh(issue: Issue, view: dict, others: list[Issue], is_wide: bool) -> Issue:
        if issue["category"] not in _BODY or issue["severity"] < 3:
            return issue
        single = _one_digit_merged(issue) and _counted(view)
        agreed = any(i["category"] in _BODY and i["severity"] >= 3 and (_MERGED.search(i["description"]) or not _one_digit_merged(issue))
                     for i in others)
        if single and is_wide and not agreed:
            return _soften(issue, 2)
        return {**issue, "severity": min(issue["severity"], 3)} if single or not agreed else issue

    found = [weigh(i, again, wide, False) for i in near]
    for issue in (weigh(i, answer, near, True) for i in wide):
        box = box_of(issue)
        twin = next((n for n in found if n["category"] in _BODY and issue["category"] in _BODY
                     and max(covered(box, box_of(n)), covered(box_of(n), box)) > 0.3), None)
        if twin:  # one problem, two descriptions: the closer view's is the better one
            twin.update(severity=max(twin["severity"], issue["severity"]), confidence=max(twin["confidence"], issue["confidence"]))
        else:
            found.append(issue)
    return dedupe(found), dropped


FINE, BROKEN, SURELY_BROKEN = 0.5, judge.BROKEN, 0.65  # the hand checker's doubt, see judge.py


def with_opinion(found: list[Issue], opinion: dict, frame: Box) -> list[Issue]:
    """What the vision model said about a hand, weighed by the hand checker. A complaint they share can fail an image.
    One that only the hand checker has asks for a look, and one it finds no reason for counts for little."""
    doubt = judge.doubt(opinion)
    if doubt is None:
        return found
    body = [i for i in found if i["category"] in _BODY]
    if doubt < FINE:
        return [_soften(i, 3 if i["severity"] >= 4 else 2) if i in body else i for i in found]
    if doubt >= BROKEN and (worst := max((i for i in body if i["severity"] >= 2), key=lambda i: i["severity"], default=None)):
        raised = {**worst, "severity": max(worst["severity"], 4), "confidence": max(worst["confidence"], 0.8)}
        return [raised if i is worst else i for i in found]
    if doubt >= SURELY_BROKEN and not body:
        return [*found, make_issue("hands", 3, 0.8, judge.describe(opinion), "vlm:hand", frame)]
    return found


def _soften(issue: Issue, severity: int) -> Issue:
    return {**issue, "severity": min(issue["severity"], severity), "confidence": min(issue["confidence"], 0.5)}


_SMOOTH = re.compile(r"wax|plastic|silicone|pore|smooth|smear|texture|blurr", re.I)
_ENLARGED = 1.5


def drop_enlarged_skin(found: list[Issue], enlarged: float) -> tuple[list[Issue], list[Issue]]:
    """(kept, dropped). A small face blown up for the close-up has no pores left to show, whoever made the picture."""
    if enlarged < _ENLARGED:
        return found, []
    away = [i for i in found if i["category"] == "skin" and _SMOOTH.search(i["description"])]
    return [i for i in found if i not in away], away


_FOREIGN = 40  # of 100, how likely the model finds it that face and body were made together. Untouched photos get 95 and more


def fit_issues(record: dict) -> list[Issue]:
    """Whether the main face looks put in from another picture: what the model saw when it compared both sides, and the
    measured grain. That is worth a look and never fails an image by itself."""
    answer, measured = record.get("answer") if isinstance(record.get("answer"), dict) else {}, record.get("grain")
    fits, differences = _finite(answer.get("fits")), answer.get("differences")
    count = len(differences) if isinstance(differences, list) else 0
    text, box = grain.differs(measured), tuple(measured["box"] if measured else record["box"])
    if fits is not None and fits <= _FOREIGN and count:
        plain = bool(text) or count >= 2 or fits <= 25
        return [make_issue("seam", 3 if plain else 2, 0.9 if plain else 0.6, _FOREIGN_FACE + (f" {text}" if text else ""), "vlm:fit", box)]
    return [make_issue("seam", 2, 0.6, text, "vision", box)] if text else []


_FOREIGN_FACE = "The face looks put in from another picture: it does not go with the neck, hair or light around it."


def good_teeth(answer: dict) -> bool:
    mouth = answer.get("mouth")
    return isinstance(mouth, dict) and all(mouth.get(k) is True for k in ("teeth_visible", "separate", "regular"))


def finger_count_issue(answer: dict, found: list[Issue], frame: Box) -> Issue | None:
    """The model sometimes counts six fingers, or a loose one, and then forgets to report it."""
    if any(i["category"] in _BODY for i in found):
        return None
    hands = answer.get("hands")
    if isinstance(hands, list) and any(
        1 <= (_finite(h.get("stray_fingertips")) or 0) <= 5 for h in hands if isinstance(h, dict)
    ):
        return make_issue("hands", 4, 0.55, "A fingertip near the hand is not attached to it.", "vlm:hand", frame)
    counts = [_finite(h.get("fingers_visible")) for h in hands if isinstance(h, dict)] if isinstance(hands, list) else []
    # Above 7 it has most likely counted two hands as one.
    extra = [int(c) for c in counts if c is not None and 6 <= c <= 7]
    if not extra:
        return None
    return make_issue("hands", 4, 0.55, f"A hand appears to have {max(extra)} fingers.", "vlm:hand", frame)


def shows_hand(answer: dict) -> bool:
    hands = answer.get("hands")
    return isinstance(hands, list) and any(isinstance(h, dict) and (_finite(h.get("fingers_visible")) or 0) > 0 for h in hands)


def no_hand(answer: dict) -> bool:
    return isinstance(answer.get("hands"), list) and not shows_hand(answer)


def ruled_out(full: list[Issue], crops: list[tuple[str, Box, list[Issue]]], hands: Iterable[Box]) -> list[Issue]:
    """Hand complaints from the wide view, where hands are small, that a clean close-up of the hand didn't confirm.

    `hands` are the close-ups that clearly show a hand. Each of those counted the fingers and looked for loose ones."""
    clean = [frame for kind, frame, found in crops if kind == "hand" and frame in set(hands)
             and not serious(found)]
    return [i for i in full if (i["category"] == "hands" or missing_digit(i)) and (box := box_of(i)) and any(covered(box, frame) > 0.6 for frame in clean)]


def close_up_issues(kind: str, record: dict, categories: tuple[str, ...]) -> tuple[list[Issue], list[Issue]]:
    """(found, dropped) for one close-up."""
    answer, frame = record["answer"], tuple(record["box"])
    found, dropped = parse_issues(answer, categories, f"vlm:{kind}", frame), []
    if kind == "face" and not_a_face(answer):
        return [], found
    if kind == "hand" and isinstance(record.get("again"), dict):
        found, dropped = two_views(answer, record["again"], categories, frame)
    elif kind == "hand":
        found, dropped = _hand_view(answer, categories, frame)
        found = doubt(answer, found)
    if kind == "hand" and isinstance(record.get("judge"), dict):
        found = with_opinion(found, record["judge"], closer_frame(frame))
    if kind == "hand" and all(no_hand(a) for a in (answer, record.get("again")) if isinstance(a, dict)):
        # Often a wrist that was guessed from the pose, on a back or a sleeve. Whatever is wrong there has to show in a spot check.
        dropped += [i for i in found if i["category"] == "hands" and i["severity"] < 3]
        found = [{**i, _ASK: True} for i in found if i["category"] != "hands" or i["severity"] >= 3]
    elif kind == "face":
        found, dropped = drop_enlarged_skin(found, _finite(record.get("enlarged")) or 1)
    elif kind == "mouth" and good_teeth(answer):
        found, dropped = [], found
    return found, dropped


def combine(full_answer: dict, records: list[dict], categories: dict[str, tuple[str, ...]],
            faces: Iterable[Box] = (), again: dict | None = None, unsure: Iterable[Box] = ()) -> tuple[list[Issue], list[Issue]]:
    """(issues, dropped) from everything the model said about one image. `faces` are all faces that were detected, `unsure`
    those of them that may be something else. `again` is a second look at the whole image, which earlier versions took."""
    faces = real_faces(faces, records)
    found, dropped = weigh(full_answer, records, categories, faces, again, unsure)
    kept, away = settle(found, records, faces, counted_too_many(full_answer))
    return kept, dropped + away


def real_faces(faces: Iterable[Box], records: list[dict]) -> list[Box]:
    """Without those that turned out to be something else when the model looked closely."""
    wrong = [tuple(r["box"]) for r in records if r["kind"] == "face" and isinstance(r.get("answer"), dict) and not_a_face(r["answer"])]
    return [f for f in map(tuple, faces) if not any((own := face_frame(f)) and iou(own, w) > 0.9 for w in wrong)]


def weigh(full_answer: dict, records: list[dict], categories: dict[str, tuple[str, ...]], faces: list[Box],
          again: dict | None = None, unsure: Iterable[Box] = ()) -> tuple[list[Issue], list[Issue]]:
    """`combine` before the spot checks: what they are needed for follows from this."""
    people = People(faces, [tuple(f) for f in unsure])
    full = parse_issues(full_answer, categories["full"], "vlm:full")
    # The wide view is too small to tell a missing finger from a hidden one, so it is only a hint.
    full = [_soften(i, 2) if missing_digit(i) else i for i in full]
    full = [{**i, "category": "background", "severity": min(i["severity"], 2)}
            if people.is_about_bystander(i["description"], box_of(i)) else i for i in full]
    if again is not None and not serious(parse_issues(again, categories["full"], "vlm:full")):
        full = [_soften(i, 2) if needs_second_look(i) else i for i in full]
    crops, hands, mouths, dropped = [], [], [], []
    scenery = lambda i: people.is_about_bystander(i["description"], box_of(i))
    for r in records:
        if r["kind"] == "fit":
            full += fit_issues(r)
    for r in records:  # the look of the whole scene is another question about the whole image, not a close-up that could overrule it
        if r["kind"] == "scene" and isinstance(r.get("answer"), dict):
            full += [{**i, "severity": min(i["severity"], 2)} if scenery(i) else i for i in parse_issues(r["answer"], categories["scene"], "vlm:scene")]
    for r in records:
        if r["kind"] in ("scene", "fit", "spot") or not isinstance(r.get("answer"), dict) or people.is_bystander_crop(r["kind"], tuple(r["box"])):
            continue
        frame = tuple(r["box"])
        found, away = close_up_issues(r["kind"], r, categories[r["kind"]])
        dropped += away
        crops.append((r["kind"], frame, found))
        if r["kind"] == "hand" and shows_hand(r["answer"]):
            hands.append(frame)
        if r["kind"] == "mouth" and good_teeth(r["answer"]):
            mouths.append(frame)

    def fine_teeth(issue: Issue) -> bool:
        """The mouth close-up saw good teeth where a wider view did not."""
        box = box_of(issue)
        return issue["category"] == "teeth" and bool(box) and any(max(covered(box, m), covered(m, box)) > 0.5 for m in mouths)

    overruled = ruled_out(full, crops, hands) + [i for i in full if fine_teeth(i)]
    for i in full:
        if i["category"] == "hands" and (box := box_of(i)) and any(covered(box, h) > 0.6 for h in hands):
            i[_ASK] = False  # that close-up knows better than a spot check
    for n, (kind, frame, found) in enumerate(crops):
        overruled += [i for i in found if fine_teeth(i)]
        crops[n] = (kind, frame, [i for i in found if not fine_teeth(i)])
    return reconcile([i for i in full if i not in overruled], crops), dropped + overruled


def reconcile(full: list[Issue], crops: list[tuple[str, Box, list[Issue]]]) -> list[Issue]:
    """Combine the full-image pass with close-ups. A clean close-up casts doubt on what the wide view reported."""
    result = []
    for issue in full:
        box = box_of(issue)
        for kind, frame, found in crops:
            group = {"hand": _BODY, "face": _HEAD, "mouth": {"teeth"}}[kind]
            relevant = {"hands"} if kind == "hand" else group
            if (box and issue["category"] in relevant and covered(box, frame) > 0.6
                    and not any(f["category"] in group for f in found)):
                issue = {**issue, "confidence": round(issue["confidence"] * 0.6, 3)}
                break
        result.append(issue)
    for _, _, found in crops:
        result += found
    return dedupe(result)


def _same(a: Issue, b: Issue) -> bool:
    if a["category"] != b["category"]:
        return False
    box_a, box_b = box_of(a), box_of(b)
    if box_a is None or box_b is None:
        return a["detector"] != b["detector"] or a["description"].lower() == b["description"].lower()
    return iou(box_a, box_b) > 0.3 or max(covered(box_a, box_b), covered(box_b, box_a)) > 0.7


def dedupe(issues: list[Issue]) -> list[Issue]:
    """Merge overlapping issues of one category. Two passes agreeing raises confidence a little."""
    kept: list[Issue] = []
    for issue in sorted(issues, key=lambda i: (i["severity"] * i["confidence"], i["detector"] != "vlm:full"), reverse=True):
        twin = next((k for k in kept if _same(k, issue)), None)
        if twin is None:
            kept.append(dict(issue))
        elif twin["detector"] != issue["detector"]:
            twin["confidence"] = round(min(1.0, max(twin["confidence"], issue["confidence"]) + 0.1), 3)
            if twin["x"] is None:
                twin.update({k: issue[k] for k in "xywh"})
    return kept
