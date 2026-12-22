"""Turn raw model answers into clean issue rows: validate, clamp, map to the full image, merge."""
from __future__ import annotations

import math
import re
from collections.abc import Iterable

from .images import Box, clamp_box, covered, from_crop, iou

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


def ruled_out(full: list[Issue], crops: list[tuple[str, Box, list[Issue]]], hands: Iterable[Box]) -> list[Issue]:
    """Hand complaints from the wide view, where hands are small, that a clean close-up of the hand didn't confirm.

    `hands` are the close-ups that clearly show a hand. Each of those counted the fingers and looked for loose ones."""
    clean = [frame for kind, frame, found in crops if kind == "hand" and frame in set(hands)
             and not any(f["category"] in _BODY for f in found)]
    return [i for i in full if (i["category"] == "hands" or missing_digit(i)) and (box := box_of(i)) and any(covered(box, frame) > 0.6 for frame in clean)]


def close_up_issues(kind: str, answer: dict, categories: tuple[str, ...], frame: Box) -> tuple[list[Issue], list[Issue]]:
    """(found, dropped) for one close-up."""
    found, dropped = parse_issues(answer, categories, f"vlm:{kind}", frame), []
    if kind == "hand":
        found, dropped = drop_hidden_digits(answer, found)
        if extra := finger_count_issue(answer, found, frame):
            found.append(extra)
    return found, dropped


def combine(full_answer: dict, records: list[dict], categories: dict[str, tuple[str, ...]]) -> tuple[list[Issue], list[Issue]]:
    """(issues, dropped) from everything the model said about one image."""
    # The wide view is too small to tell a missing finger from a hidden one, so it is only a hint.
    full = [{**i, "severity": min(i["severity"], 2), "confidence": min(i["confidence"], 0.5)} if missing_digit(i) else i
            for i in parse_issues(full_answer, categories["full"], "vlm:full")]
    crops, hands, dropped = [], [], []
    for r in records:
        if not isinstance(r.get("answer"), dict):
            continue
        frame = tuple(r["box"])
        found, away = close_up_issues(r["kind"], r["answer"], categories[r["kind"]], frame)
        dropped += away
        crops.append((r["kind"], frame, found))
        if r["kind"] == "hand" and shows_hand(r["answer"]):
            hands.append(frame)
    overruled = ruled_out(full, crops, hands)
    return reconcile([i for i in full if i not in overruled], crops), dropped + overruled


def reconcile(full: list[Issue], crops: list[tuple[str, Box, list[Issue]]]) -> list[Issue]:
    """Combine the full-image pass with close-ups. A clean close-up casts doubt on what the wide view reported."""
    result = []
    for issue in full:
        box = box_of(issue)
        for kind, frame, found in crops:
            group = _BODY if kind == "hand" else _HEAD
            relevant = {"hands"} if kind == "hand" else _HEAD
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
