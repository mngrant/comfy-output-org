"""Analyze one image: look with Apple Vision, inspect with the local vision model, compare faces, grade."""
from __future__ import annotations

import json
import sqlite3
import time
from collections.abc import Callable

from PIL import Image, ImageOps

from .. import __version__
from ..common import DEFAULTS, EngineError
from . import findings, grading, judge, likeness, ollama, prompts, remote, vision
from .images import CROP_SIDE, Box, ImageProblem, View, clamp_box, covered, crop, fit, iou, jpeg, load_rgb, sharpness
from .people import People, face_frame

_FULL_SIDE = 1536
_MAX_FACES = 3
_MAX_HANDS = 4
_MIN_FACE_PX = 24
_MIN_HAND_PX = 16
_MAX_MOUTHS = 2
_MIN_MOUTH_PX = 60  # across; in smaller ones even good teeth run together
_BLURRY = 40.0  # sharpness below this: even the sharpest parts are soft


Tell = Callable[..., None]  # called with kind=… and details as each part of the work happens


def analyze_image(conn: sqlite3.Connection, image_row: sqlite3.Row, settings: dict, quick: bool = False,
                  tell: Tell | None = None, away: remote.CloseUps | None = None) -> dict:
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
    if away:
        away.begin(image_row["id"])
    try:
        issues = _analyze(conn, image_row, settings, quick, analysis, tell, away)
    except EngineError:
        raise
    except (ImageProblem, ollama.BadReply) as e:
        analysis["error"] = str(e)
    except Exception as e:  # noqa: BLE001 - one odd file must not stop a batch
        analysis["error"] = f"Unexpected problem while analyzing: {type(e).__name__}: {e}"
    if away and analysis["error"] and (crops := away.sent()):
        analysis["raw_json"] = json.dumps({"crops": crops})  # nothing else is kept of a failed image, but this has to be
    analysis["duration_s"] = round(time.time() - started, 3)
    analysis["analyzed_at"] = time.time()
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
             away: remote.CloseUps | None) -> list[dict]:
    model, prompt = settings["vision_model"], image["positive_prompt"]
    say = tell or (lambda **_: None)
    say(kind="open", model=model)
    im = load_rgb(image["path"])
    seen = vision.detect(im)
    faces = likeness.find_faces(im)
    face_seen = bool(seen.faces)
    # The two detectors miss different faces; either one is reason enough for a close look.
    for face in faces or []:
        if not any(iou(face.box, f.box) > 0.2 or covered(face.box, f.box) > 0.6 for f in seen.faces):
            seen.faces.append(vision.Face(face.box, round(face.confidence, 4)))
    seen.faces.sort(key=lambda f: f.box[2] * f.box[3], reverse=True)
    analysis["sharpness"], analysis["aesthetic"] = sharpness(im), seen.aesthetic

    frames = [] if quick else choose_crops(seen, im)
    say(kind="plan", faces=[f.box for f in seen.faces], hands=[h.box for h in seen.hands],
        crops=[{"part": part, "box": frame} for part, frame in frames])

    if away:
        away.start([view for kind, frame in frames for view in close_up_views(kind, im, frame)], [f.box for f in seen.faces])
    say(kind="look", step=1)
    def look(view: Image.Image, heard) -> dict:
        return ollama.ask(model, prompts.SYSTEM, prompts.full(prompt, image["is_composite"]), jpeg(fit(view, _FULL_SIDE)), prompts.FULL_SCHEMA, heard)

    answer = look(im, _listener(tell, prompts.FULL_CATEGORIES, "vlm:full"))
    again = None
    if not quick and any(findings.needs_second_look(i) for i in findings.combine(answer, [], prompts.CATEGORIES, [f.box for f in seen.faces])[0]):
        say(kind="note", text="Looking again to make sure.")
        try:
            again = look(ImageOps.mirror(im), None)
        except ollama.BadReply:
            pass  # the first look stands
    subject = " ".join(str(answer.get("subject") or "").split())[:60] or None
    raw = {
        "subject": subject, "quick": bool(quick), "full": answer, "again": again, "crops": [], "vision": seen.as_dict(), "likeness": None,
    }

    for step, (kind, frame) in enumerate(frames, 2):
        say(kind="look", step=step)
        record = {"kind": kind, "box": [round(v, 5) for v in frame]}
        raw["crops"].append(record)
        try:
            _inspect_crop(model, prompt, im, kind, frame, record, tell, away, settings["hand_model"])
        except ollama.BadReply as e:
            record["error"] = str(e)  # the full-image pass still stands
            say(kind="note", text="No usable answer, so this close-up doesn’t count.")
            if away:
                away.skip(record)
    issues, dropped = findings.combine(answer, raw["crops"], prompts.CATEGORIES, [f.box for f in seen.faces], again)

    if analysis["sharpness"] is not None and analysis["sharpness"] < _BLURRY and not any(
        i["category"] == "blur" for i in issues
    ):
        issues.append(findings.make_issue("blur", 2, 0.6, "The whole image is soft or blurry.", "vision"))

    say(kind="look", step=len(frames) + 2)
    match = likeness.compare(conn, image, im, settings, faces, face_seen)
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


def close_up_views(kind: str, im: Image.Image, frame: Box) -> list[View]:
    """What the model is shown for one close-up. Every hand gets a second view: closer, and mirrored as well, because a
    slip rarely survives a different view and a broken hand does."""
    def view(name: str, im: Image.Image, cut: Box, spot: Box) -> View:
        part = crop(im, cut, CROP_SIDE)
        return View(kind, name, frame, spot, part, part.width / max(1.0, cut[2] * im.width))

    views = [view("wide", im, frame, frame)]
    if kind == "hand":
        closer = findings.closer_frame(frame)
        views.append(view("closer", ImageOps.mirror(im), findings.mirrored(closer), closer))
    return views


def _inspect_crop(model: str, prompt: str | None, im: Image.Image, kind: str, frame: Box, record: dict,
                  tell: Tell | None, away: remote.CloseUps | None = None, hand_model: str = judge.OFF) -> list[dict]:
    ask, schema, categories = {
        "face": (prompts.face, prompts.FACE_SCHEMA, prompts.FACE_CATEGORIES),
        "hand": (prompts.hand, prompts.HAND_SCHEMA, prompts.HAND_CATEGORIES),
        "mouth": (prompts.mouth, prompts.MOUTH_SCHEMA, prompts.MOUTH_CATEGORIES),
    }[kind]

    def look(view: View, heard) -> dict:
        def here() -> dict:
            return ollama.ask(model, prompts.SYSTEM, ask(prompt, view.factor), jpeg(view.part), schema, heard)

        return away.ask(view, record, heard, tell, here) if away else here()

    wide, *closer = close_up_views(kind, im, frame)
    record["answer"] = look(wide, _listener(tell, categories, f"vlm:{kind}", frame))
    record["enlarged"] = round(wide.factor, 2)
    if closer and (opinion := judge.look(hand_model, closer[0])):
        record["judge"] = opinion
        doubt = judge.doubt(opinion)
        if tell:
            tell(kind="note", text="The hand checker sees a problem." if doubt >= findings.BROKEN
                 else "The hand checker finds this hand fine." if doubt < findings.FINE else "The hand checker isn’t sure.")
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
    found = findings.close_up_issues(kind, record, categories)[0]
    if kind == "hand" and tell and "again" in record and "judge" not in record:
        alone = findings.close_up_issues(kind, {k: v for k, v in record.items() if k != "again"}, categories)[0]
        if findings.serious(found) or findings.serious(alone):
            both = any(i["severity"] >= 4 for i in found)
            tell(kind="note", text="Both views show a problem." if both else "Only a possible problem, so this asks for a look.")
    return found


def choose_crops(seen: vision.Detections, im: Image.Image) -> list[tuple[str, Box]]:
    """Up to 3 faces, 2 open mouths and 4 hands, none of them a bystander's. One place is kept for a wrist whose hand Vision could not find."""
    aspect = im.width / im.height
    people = People([f.box for f in seen.faces])
    faces = [
        frame for f in seen.faces
        if (frame := face_frame(f.box)) and not people.is_bystander_crop("face", frame) and min(f.box[2] * im.width, f.box[3] * im.height) >= _MIN_FACE_PX
    ][:_MAX_FACES]
    mouths = [
        _mouth_frame(f.mouth) for f in seen.faces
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
