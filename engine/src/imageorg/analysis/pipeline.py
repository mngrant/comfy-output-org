"""Analyze one image: look with Apple Vision, inspect with the local vision model, compare faces, grade."""
from __future__ import annotations

import contextlib
import functools
import json
import sqlite3
import threading
import time
from collections.abc import Callable
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass

from PIL import Image, ImageOps

from .. import __version__
from ..common import DEFAULTS, EngineError
from . import findings, grading, grain, judge, likeness, ollama, prompts, remote, vision, wanted
from .images import CROP_SIDE, Box, ImageProblem, View, clamp_box, covered, crop, fit, iou, jpeg, load_rgb, sharpness
from .people import People, face_frame, unsure_faces

_FULL_SIDE = 1536
_WHOLE = (0.0, 0.0, 1.0, 1.0)
_MAX_FACES = 3
_MAX_HANDS = 4
_MIN_FACE_PX = 24
_MIN_HAND_PX = 16
_MIN_FIT_PX = 64
_MAX_MOUTHS = 2
_MAX_SPOTS = remote.SPOTS  # places that are looked at again after a serious complaint
_MIN_MOUTH_PX = 60  # across; in smaller ones even good teeth run together
_BLURRY = 40.0  # sharpness below this: even the sharpest parts are soft


Tell = Callable[..., None]  # called with kind=… and details as each part of the work happens


@dataclass
class Prepared:
    """What is known about an image before any model has written about it."""
    im: Image.Image
    seen: vision.Detections
    faces: list | None
    face_seen: bool
    frames: list[tuple[str, Box]]
    hand_checks: dict[Box, Future]  # those that are done ahead
    grain: dict | None  # of the main face, see `_fit`


_NOT_YET = {}  # instead of the hand checker's opinion, when this Mac was kept free


# Finding faces and comparing them happens in two threads when images are prepared ahead.
_one_at_a_time = threading.Lock()


def _prepare(image, quick: bool, away: remote.Sending | None, here: Callable[[View], dict] | None = None,
             check_hand: Callable[[View], Future] | None = None, scene: bool = True) -> Prepared:
    """Everything that needs no written answer. Ends by sending what may be sent. `here` and `check_hand` are for images that
    are prepared ahead: the models on this Mac then don't have to wait for their turn either."""
    im = load_rgb(image["path"])
    with _one_at_a_time:
        seen = vision.detect(im)
        faces = likeness.find_faces(im)
    face_seen = bool(seen.faces)
    # The two detectors miss different faces; either one is reason enough for a close look.
    for face in faces or []:
        if not any(iou(face.box, f.box) > 0.2 or covered(face.box, f.box) > 0.6 for f in seen.faces):
            seen.faces.append(vision.Face(face.box, round(face.confidence, 4)))
    seen.faces.sort(key=lambda f: f.box[2] * f.box[3], reverse=True)
    fit, measured = _fit(image, im, seen, bool(away and away.whole)) if scene and not quick else ([], None)
    frames = [] if quick else [*([("scene", _WHOLE)] if scene else []), *fit, *choose_crops(seen, im)]
    hand_checks = {}
    if away:
        def second_look(view: View, answer: dict) -> list[View]:
            """The spot checks that will most likely follow, so that nobody has to wait for them later."""
            record = {"kind": view.kind, "box": list(view.frame), "answer": answer, "enlarged": view.factor}
            full, records = (answer, []) if view.kind == "full" else ({}, [record])
            hands = [frame for kind, frame in frames if kind == "hand"]
            found = [i for i in _weigh(full, records, [f.box for f in seen.faces], _unsure(seen))[0]  # hands have close-ups that may settle it
                     if not (i["category"] == "hands" and i["x"] is not None and any(covered(findings.box_of(i), h) > 0.6 for h in hands))]
            return [_spot_view(im, *place) for place in findings.spots(found, [f.box for f in seen.faces], _MAX_SPOTS)] if not quick else []

        views = [view for kind, frame in frames for view in close_up_views(kind, im, frame, image["is_composite"])]
        away.start(([_whole_view(im, image["is_composite"])] if away.whole else []) + views, [f.box for f in seen.faces], here, second_look)
        if check_hand:
            hand_checks = {view.frame: check_hand(view) for view in views if view.name == "closer"}
    return Prepared(im, seen, faces, face_seen, frames, hand_checks, measured)


class Ahead:
    """Prepares the next images and gets their pictures on the way while the current one is finished. Worth it only when
    whole images may be sent: otherwise the model on this Mac is what everything waits for."""

    IMAGES = 6  # for each pod, about half a minute of its work. What still waits in line when the person stops is never sent

    def __init__(self, away: remote.CloseUps, settings: dict):
        self._away, self._settings = away, settings
        self._worker, self._hand_checker = ThreadPoolExecutor(1), ThreadPoolExecutor(1)
        self._ready: dict[int, tuple[remote.Sending, Future]] = {}
        away.line.help_out()

    @property
    def count(self) -> int:
        return self.IMAGES * max(1, len(self._away.pods()[0]))

    def plan(self, images: list) -> None:
        """The image that is next, and up to `count` after it."""
        for image in images:
            if not self._away.pods()[0]:
                return
            if image["id"] not in self._ready:
                sending = self._away.begin(image["id"])
                here = functools.partial(_ask_here, self._settings["vision_model"], image["positive_prompt"])
                self._ready[image["id"]] = sending, self._worker.submit(
                    self._prepare, image, False, sending, here, self._check_hand, self._settings["scene_check"] != "0")

    def _prepare(self, *how) -> Prepared:
        with self._away.speed.during("images"):
            return _prepare(*how)

    def _check_hand(self, view: View) -> Future:
        def check() -> dict | None:
            if self._away.mac_is_free:
                return _NOT_YET
            with self._away.line.hand_check():
                return judge.look(self._settings["hand_model"], view)

        return self._hand_checker.submit(check)

    def take(self, image_id: int) -> tuple[remote.Sending, Future] | None:
        return self._ready.pop(image_id, None)

    def close(self) -> dict[int, list[dict]]:
        """Stops sending. Returns what had been sent of each image that nobody took any more."""
        self._away.line.stop_helping()
        self._worker.shutdown(wait=True, cancel_futures=True)
        self._hand_checker.shutdown(wait=True, cancel_futures=True)
        return {image_id: sending.sent() for image_id, (sending, _) in self._ready.items()}


def analyze_image(conn: sqlite3.Connection, image_row: sqlite3.Row, settings: dict, quick: bool = False,
                  tell: Tell | None = None, away: remote.CloseUps | None = None, ahead: Ahead | None = None) -> dict:
    """`away` is None unless the person agreed to send this image's close-ups to a rented GPU. Never raises for a bad image. Raises EngineError when no image could be analyzed at all."""
    settings = {**DEFAULTS, **{k: v for k, v in settings.items() if v not in (None, "")}}
    started = time.time()
    analysis = {
        "engine_version": __version__, "model": settings["vision_model"], "grade": None, "letter": None,
        "verdict": None, "summary": None, "likeness_score": None, "likeness_cosine": None,
        "likeness_verdict": "not_graded", "likeness_reason": "The image could not be analyzed",
        "likeness_source_id": None, "sharpness": None, "aesthetic": None, "duration_s": None, "analyzed_at": None,
        "error": None, "raw_json": None,
    }
    issues: list[dict] = []
    ready = ahead.take(image_row["id"]) if ahead else None
    sending = ready[0] if ready else away.begin(image_row["id"]) if away else None
    try:
        issues = _analyze(conn, image_row, settings, quick, analysis, tell, sending, ready and ready[1])
    except (EngineError, remote.PutBack):
        raise
    except (ImageProblem, ollama.BadReply) as e:
        analysis["error"] = str(e)
    except Exception as e:  # noqa: BLE001 - one odd file must not stop a batch
        analysis["error"] = f"Unexpected problem while analyzing: {type(e).__name__}: {e}"
    if sending and analysis["error"] and (crops := sending.sent()):
        analysis["raw_json"] = json.dumps({"crops": crops})  # nothing else is kept of a failed image, but this has to be
    analysis["duration_s"] = round(time.time() - started, 3)
    analysis["analyzed_at"] = time.time()
    return {"analysis": analysis, "issues": issues}


def finish_image(conn: sqlite3.Connection, image_row: sqlite3.Row, settings: dict, tell: Tell | None = None) -> dict | None:
    """The checks that were postponed while this Mac was kept free, and the grade with them. Everything else stays as it was
    answered. None when there is nothing to go on, so that the image needs a whole analysis. Raises ImageProblem."""
    settings = {**DEFAULTS, **{k: v for k, v in settings.items() if v not in (None, "")}}
    model, prompt, say, started = settings["vision_model"], image_row["positive_prompt"], tell or (lambda **_: None), time.time()
    old = conn.execute("SELECT * FROM analyses WHERE image_id=? AND grade IS NOT NULL", (image_row["id"],)).fetchone()
    try:
        raw = json.loads(old["raw_json"])
        records, faces = raw["crops"], raw["vision"]["faces"]
        waiting = [r for r in records if r.get("later")]
    except (TypeError, ValueError, LookupError):
        return None
    if not waiting:
        return None
    im = load_rgb(image_row["path"])
    say(kind="open", model=settings["hand_model"] if all(r["later"] == "hand" for r in waiting) else model, rest=True)
    for record in waiting:
        kind = record["kind"]
        views = close_up_views(kind, im, tuple(record["box"]), image_row["is_composite"])
        if record.pop("later") == "prompt":
            _ask_about_prompt(model, prompt, views[0], record, tell, None)
        elif opinion := judge.look(settings["hand_model"], views[1]):
            _hear_opinion(record, opinion, tell)
    boxes, unsure = [f["box"] for f in faces], unsure_faces(faces)
    _check_spots(model, prompt, im, raw["full"], records, boxes, unsure, say, None)
    issues, dropped = findings.combine(raw["full"], records, prompts.CATEGORIES, boxes, raw.get("again"), unsure)
    issues += [dict(r) for r in conn.execute("SELECT * FROM issues WHERE image_id=? AND detector NOT LIKE 'vlm:%'", (image_row["id"],))]
    analysis = {k: old[k] for k in old.keys() if k != "image_id"} | grading.grade(issues, settings, old["likeness_verdict"])
    analysis |= {"raw_json": json.dumps(raw, ensure_ascii=False), "duration_s": round((old["duration_s"] or 0) + time.time() - started, 3)}
    say(kind="graded", issues=issues, ruled_out=[i["description"] for i in dropped], likeness=old["likeness_verdict"],
        **{k: analysis[k] for k in ("grade", "letter", "verdict", "summary")})
    return {"analysis": analysis, "issues": issues}


def _listener(tell: Tell | None, categories: tuple[str, ...], detector: str, frame: Box | None = None):
    """Turns parts of the model's answer into plain notes and issues placed on the whole image."""
    if tell is None:
        return None
    hands: list[dict] = []

    def heard(piece: dict | None) -> None:
        if piece is None:
            hands.clear()
            tell(kind="again")
        elif "subject" in piece:
            tell(kind="note", text=f"Main subject: {' '.join(str(piece['subject']).split())[:60]}")
        elif "who" in piece:
            who = " ".join(str(piece["who"]).split())[:60]
            tell(kind="note", text=f"{who[:1].upper()}{who[1:]}: " + ", ".join(
                _count(piece.get(key), word) for key, word in (("heads", "head"), ("arms_visible", "arm"), ("legs_visible", "leg"))))
        elif "fingers_visible" in piece:
            hands.append(piece)
            hidden = ", partly hidden" if piece.get("partly_hidden") is True else ""
            stray = f", {_count(piece['stray_fingertips'], 'stray fingertip')}" if piece.get("stray_fingertips") else ""
            tell(kind="note", text=f"Hand: {_count(piece['fingers_visible'], 'finger')} visible{hidden}{stray}")
        else:
            args = (frame,) if frame else ()
            for issue in findings.drop_hidden_digits(
                {"hands": hands}, findings.parse_issues({"issues": [piece]}, categories, detector, *args)
            )[0]:
                tell(kind="found", issue=issue)

    return heard


def _count(n, word: str) -> str:
    return f"{n} {word}" if n == 1 else f"{n} {word}s"


def _analyze(conn, image, settings: dict, quick: bool, analysis: dict, tell: Tell | None,
             away: remote.Sending | None, prepared: Future | None = None) -> list[dict]:
    model, prompt = settings["vision_model"], image["positive_prompt"]
    say = tell or (lambda **_: None)
    say(kind="open", model=model)
    ready = prepared.result() if prepared else _prepare(image, quick, away, scene=settings["scene_check"] != "0")
    im, seen, faces, face_seen, frames = ready.im, ready.seen, ready.faces, ready.face_seen, ready.frames
    analysis["sharpness"], analysis["aesthetic"] = sharpness(im), seen.aesthetic
    say(kind="plan", faces=[f.box for f in seen.faces], hands=[h.box for h in seen.hands],
        crops=[{"part": part, "box": frame} for part, frame in frames])

    say(kind="look", step=1)
    whole = {"kind": "full", "box": list(_WHOLE)}

    def look(heard) -> dict:
        view = _whole_view(im, image["is_composite"])

        def here() -> dict:
            return _ask_here(model, prompt, view, heard)

        return away.ask(view, whole, heard, tell, here) if away and away.whole else here()

    answer = look(_listener(tell, prompts.FULL_CATEGORIES, "vlm:full"))
    subject = " ".join(str(answer.get("subject") or "").split())[:60] or None
    raw = {
        "subject": subject, "quick": bool(quick), "full": answer, "crops": [], "vision": seen.as_dict(), "likeness": None,
        **({"whole": whole} if "checks" in whole else {}),
    }

    for step, (kind, frame) in enumerate(frames, 2):
        say(kind="look", step=step)
        record = {"kind": kind, "box": [round(v, 5) for v in frame]}
        raw["crops"].append(record)
        if kind == "fit":
            record["grain"] = ready.grain
        # When this Mac would have to ask, a drawing isn't worth ten seconds: its look is a choice.
        if kind == "scene" and answer.get("style") in ("illustration", "graphic") and not (away and away.whole):
            say(kind="note", text="Not a photo, so its look counts as a choice.")
            continue
        try:
            _inspect_crop(model, prompt, im, kind, frame, record, tell, away, settings["hand_model"], ready.hand_checks.get(frame), image["is_composite"])
        except ollama.BadReply as e:
            record["error"] = str(e)  # the full-image pass still stands
            say(kind="note", text="No usable answer, so this close-up doesn’t count.")
            if away:
                away.skip(record)
        if kind == "face" and findings.not_a_face(record.get("answer") or {}):
            say(kind="note", text="This isn’t a face, so nothing about it counts.")
    if not quick:
        _check_spots(model, prompt, im, answer, raw["crops"], [f.box for f in seen.faces], _unsure(seen), say, away)
    if away:
        raw["crops"] += away.rest()
    boxes = [f.box for f in seen.faces]
    issues, dropped = findings.combine(answer, raw["crops"], prompts.CATEGORIES, boxes, unsure=_unsure(seen))

    if analysis["sharpness"] is not None and analysis["sharpness"] < _BLURRY and not any(
        i["category"] == "blur" for i in issues
    ):
        issues.append(findings.make_issue("blur", 2, 0.6, "The whole image is soft or blurry.", "vision"))

    say(kind="look", step=len(frames) + 2)
    with _one_at_a_time:
        match = likeness.compare(conn, image, im, settings, faces, face_seen)
        wrong = set(boxes) - set(findings.real_faces(boxes, raw["crops"]))
        if match.verdict != "pass" and match.box and any(_same_face(match.box, w) for w in wrong):  # that only resembles a face
            match = likeness.compare(conn, image, im, settings, [f for f in faces if not any(_same_face(f.box, w) for w in wrong)], True)
    if match.verdict == "fail":
        text = (f"The face does not match the source photo {match.source_name}." if match.cosine is not None
                else f"{match.reason}.")
        issues.append(findings.make_issue("likeness", 4, 0.8, text, "likeness", match.box))
    say(kind="note", text=f"{match.reason}.".replace("..", "."))
    raw["likeness"] = match.details
    analysis.update(
        likeness_verdict=match.verdict, likeness_reason=match.reason, likeness_score=match.score,
        likeness_cosine=match.cosine, likeness_source_id=match.source_id,
        raw_json=json.dumps(raw, ensure_ascii=False), **grading.grade(issues, settings, match.verdict),
    )
    say(kind="graded", issues=issues, ruled_out=[i["description"] for i in dropped], likeness=match.verdict, **{k: analysis[k] for k in ("grade", "letter", "verdict", "summary")})
    return issues


def _unsure(seen: vision.Detections) -> list[Box]:
    return unsure_faces([vars(f) for f in seen.faces])


def _weigh(answer: dict, records: list[dict], faces: list[Box], unsure: list[Box]) -> tuple[list[dict], list[dict]]:
    return findings.weigh(answer, records, prompts.CATEGORIES, findings.real_faces(faces, records), unsure=unsure)


def _same_face(a: Box, b: Box) -> bool:
    return iou(a, b) > 0.2 or covered(a, b) > 0.6


def _check_spots(model: str, prompt: str | None, im: Image.Image, answer: dict, records: list[dict], found_faces: list[Box],
                 unsure: list[Box], say: Tell, away: remote.Sending | None) -> None:
    """Looks once more, and without saying what for, at every place with a serious complaint. Adds the answers to `records`."""
    faces = findings.real_faces(found_faces, records)
    places = findings.spots(_weigh(answer, records, found_faces, unsure)[0], faces, _MAX_SPOTS)
    for about, spot in places:
        if findings.was_checked((about, spot), records):  # before this Mac caught up
            continue
        view = _spot_view(im, about, spot)
        record = {"kind": "spot", "about": about, "box": [round(v, 5) for v in view.frame], "spot": [round(v, 5) for v in spot]}
        records.append(record)
        say(kind="note", text="Checking one place again, to be sure.")
        here = functools.partial(_ask_here, model, prompt, view)
        try:
            record["answer"] = away.ask(view, record, None, say, here) if away else here()
        except ollama.BadReply as e:
            record["error"] = str(e)  # then the complaint only asks for a look
            continue
        what = {"fine": "It is fine", "defect": "It is a mistake"}.get(record["answer"].get("verdict"), "It isn’t clear")
        say(kind="note", text=f"{what}: {' '.join(str(record['answer'].get('shows') or '').split())[:80]}")


def _ask_here(model: str, prompt: str | None, view: View, heard=None) -> dict:
    """The model on this Mac, which may also know the image's own prompt."""
    text, schema = prompts.question(view.kind, view.factor, view.sheet, prompt, view.name, view.mark)
    return ollama.ask(model, prompts.SYSTEM, text, jpeg(view.part), schema, heard)


def _whole_view(im: Image.Image, sheet: int | None) -> View:
    """The whole image as the model is shown it."""
    return View("full", "whole", _WHOLE, _WHOLE, fit(im, _FULL_SIDE), 1.0, sheet)


def _spot_view(im: Image.Image, about: str, spot: Box) -> View:
    """A place in the image with enough around it to tell what it belongs to."""
    x, y, w, h = spot[0] * im.width, spot[1] * im.height, spot[2] * im.width, spot[3] * im.height
    side = max(2.4 * max(w, h), (0.5 if about == "body" else 0.25) * max(im.size))
    width, height = min(side, im.width), min(side, im.height)
    left = min(max(0.0, x + w / 2 - width / 2), im.width - width)
    top = min(max(0.0, y + h / 2 - height / 2), im.height - height)
    frame = (left / im.width, top / im.height, width / im.width, height / im.height)
    part = crop(im, frame, CROP_SIDE)
    mark = tuple(round(min(1000.0, max(0.0, v))) for v in (
        1000 * (x - left) / width, 1000 * (y - top) / height, 1000 * (x + w - left) / width, 1000 * (y + h - top) / height))
    return View("spot", about, frame, frame, part, part.width / max(1.0, width), 0, mark)


def close_up_views(kind: str, im: Image.Image, frame: Box, sheet: int | None = 0) -> list[View]:
    """What the model is shown for one close-up. Every hand gets a second view: closer, and mirrored as well, because a
    slip rarely survives a different view and a broken hand does."""
    if kind == "scene":
        return [View(kind, "whole", _WHOLE, _WHOLE, fit(im, _FULL_SIDE), 1.0, sheet)]

    def view(name: str, im: Image.Image, cut: Box, spot: Box) -> View:
        part = crop(im, cut, CROP_SIDE)
        return View(kind, name, frame, spot, part, part.width / max(1.0, cut[2] * im.width))

    views = [view("wide", im, frame, frame)]
    if kind == "hand":
        closer = findings.closer_frame(frame)
        views.append(view("closer", ImageOps.mirror(im), findings.mirrored(closer), closer))
    return views


def _may_be_wanted(kind: str, record: dict, prompt: str | None) -> bool:
    """Whether a rented GPU complained about a look that the prompt may have asked for. Measured grain is no such complaint."""
    if record.get("checks", [{}])[-1].get("on") != "runpod" or not prompts.may_want_unreal(prompt):
        return False
    if kind == "fit":
        return any(i["detector"] == "vlm:fit" for i in findings.fit_issues(record))
    return kind == "scene" and bool(record["answer"].get("issues"))


def _ask_about_prompt(model: str, prompt: str | None, view: View, record: dict, tell: Tell | None, away: remote.Sending | None) -> None:
    """Whether the prompt asked for the look that a rented GPU complained about. `record` holds the answer that counts then."""
    here = away.only_here if away else contextlib.nullcontext
    with here():
        settled = wanted.settle(model, prompt, record, tell)
    if not settled:
        if tell:
            tell(kind="again", text="The prompt may have asked for this look. Prompts stay on this Mac, so it checks that here.")
        record["checks"].append({"view": "prompt", "on": "mac", "sent": False})
        with contextlib.suppress(ollama.BadReply), here():  # then the first answer stands
            record["answer"] = _ask_here(model, prompt, view, _listener(tell, prompts.CATEGORIES[record["kind"]], "vlm:scene", view.frame))


def _hear_opinion(record: dict, opinion: dict, tell: Tell | None) -> float:
    record["judge"], doubt = opinion, judge.doubt(opinion)
    if tell:
        tell(kind="note", text="The hand checker sees a problem." if doubt >= findings.BROKEN
             else "The hand checker finds this hand fine." if doubt < findings.FINE else "The hand checker isn’t sure.")
    return doubt


def _inspect_crop(model: str, prompt: str | None, im: Image.Image, kind: str, frame: Box, record: dict,
                  tell: Tell | None, away: remote.Sending | None = None, hand_model: str = judge.OFF,
                  hand_check: Future | None = None, sheet: int | None = 0) -> list[dict]:
    categories = prompts.CATEGORIES[kind]

    def look(view: View, heard) -> dict:
        def here() -> dict:
            return _ask_here(model, prompt, view, heard)

        return away.ask(view, record, heard, tell, here) if away else here()

    wide, *closer = close_up_views(kind, im, frame, sheet)
    record["answer"] = look(wide, _listener(tell, categories, f"vlm:{kind}", frame))
    record["enlarged"] = round(wide.factor, 2)
    # A rented GPU is never told the prompt. If that may have asked for this look, the model here decides, from the text if that is enough.
    if _may_be_wanted(kind, record, prompt):
        if away.mac_is_free:
            record["later"] = "prompt"
            if tell:
                tell(kind="note", text="The prompt may have asked for this look. This Mac checks that later.")
        else:
            _ask_about_prompt(model, prompt, wide, record, tell, away)
    opinion = None
    if closer:
        opinion = hand_check.result() if hand_check else _NOT_YET
        if opinion == _NOT_YET:
            if away and away.mac_is_free:
                if judge.available(hand_model):
                    record["later"] = "hand"
                    if tell:
                        tell(kind="note", text="The hand checker on this Mac looks at this later.")
            else:
                opinion = judge.look(hand_model, closer[0])
    if opinion:
        doubt = _hear_opinion(record, opinion, tell)
        # When both find it fine, another written answer would only cost time. A view that was sent away is there already.
        if away is None and doubt < findings.FINE and not findings.serious(findings.close_up_issues(kind, record, categories)[0]):
            closer = []
    if closer:
        if tell:
            tell(kind="note", text="Looking again from closer.")
        try:
            record["again"] = look(closer[0], None)
        except ollama.BadReply:
            pass  # the first look stands
    found = findings.fit_issues(record) if kind == "fit" else findings.close_up_issues(kind, record, categories)[0]
    if kind == "fit" and tell:
        for issue in found:
            tell(kind="found", issue=issue)
    if kind == "hand" and tell and "again" in record and "judge" not in record:
        alone = findings.close_up_issues(kind, {k: v for k, v in record.items() if k != "again"}, categories)[0]
        if findings.serious(found) or findings.serious(alone):
            both = any(i["severity"] >= 4 for i in found)
            tell(kind="note", text="Both views show a problem." if both else "Only a possible problem, so this asks for a look.")
    return found


def _fit(image, im: Image.Image, seen: vision.Detections, sent: bool) -> tuple[list[tuple[str, Box]], dict | None]:
    """The main person, to compare the face with the rest, and the measured grain of that face. A rented GPU does this within
    a second. On this Mac it takes about seven, so there it needs a reason: the workflow transfers a face, or the grain differs."""
    face = max((f.box for f in seen.faces), key=lambda b: b[2] * b[3], default=None)
    if not face or image["is_composite"] or min(face[2] * im.width, face[3] * im.height) < _MIN_FIT_PX:
        return [], None
    x, y, w, h = face
    found = grain.compare(im, face)
    measured = found and {"box": [round(v, 5) for v in face], **found}
    wanted = sent or image["has_likeness_transfer"] or grain.differs(found)
    return ([("fit", clamp_box(x - 1.1 * w, y - 0.7 * h, 3.2 * w, 3.4 * h))] if wanted else []), measured


def choose_crops(seen: vision.Detections, im: Image.Image) -> list[tuple[str, Box]]:
    """Up to 3 faces, 2 open mouths and 4 hands, none of them a bystander's. One place is kept for a wrist whose hand Vision could not find."""
    aspect = im.width / im.height
    unsure = _unsure(seen)
    people = People([f.box for f in seen.faces], unsure)
    # Those that may be something else come last, so they never take the place of a real face.
    ordered = sorted(seen.faces, key=lambda f: f.box in unsure)
    faces = [
        frame for f in ordered
        if (frame := face_frame(f.box)) and not people.is_bystander_crop("face", frame) and min(f.box[2] * im.width, f.box[3] * im.height) >= _MIN_FACE_PX
    ][:_MAX_FACES]
    mouths = [
        _mouth_frame(f.mouth) for f in ordered
        if f.mouth and f.box not in people.bystanders and f.mouth[2] * im.width >= _MIN_MOUTH_PX
    ][:_MAX_MOUTHS]
    hands = [
        frame for h in seen.hands
        if max(h.box[2] * im.width, h.box[3] * im.height) >= _MIN_HAND_PX
        and (frame := _hand_frame(h.box, aspect)) and not people.is_bystander_crop("hand", frame)
    ]
    wrists = [w.crop for w in sorted(seen.lone_wrists, key=lambda w: w.confidence, reverse=True)
              if not people.is_bystander_crop("hand", w.crop)]
    first = _MAX_HANDS - min(1, len(wrists))
    spots = (hands[:first] + wrists + hands[first:])[:_MAX_HANDS]
    return [("face", b) for b in faces] + [("mouth", b) for b in mouths if b] + [("hand", b) for b in spots]


def _mouth_frame(lips: Box) -> Box | None:
    x, y, w, h = lips
    return clamp_box(x - 0.25 * w, y - 0.5 * h, 1.5 * w, 2 * h)


def _hand_frame(box: Box, aspect: float) -> Box | None:
    """Square around the joints, with room for undetected fingers and ones that ended up beside the hand."""
    x, y, w, h = box
    half = max(w * aspect, h) * 1.15
    cx, cy = x + w / 2, y + h / 2
    return clamp_box(cx - half / aspect, cy - half, 2 * half / aspect, 2 * half)
