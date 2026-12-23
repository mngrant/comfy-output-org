"""Apple Vision: faces, hands, body pose and aesthetics, all on device.

Used to decide where to look closer. A missing hand here is a reason to send a crop to the vision
model, never a defect on its own.
"""
from __future__ import annotations

import math
from dataclasses import asdict, dataclass, field

import objc
import Quartz
import Vision
from PIL import Image

from .images import Box, clamp_box, fit

_MAX_SIDE = 2048
_JOINT_MIN = 0.3
_WRIST_MIN = 0.5
_OPEN_MOUTH = 0.035  # gap between the lips, as a share of the face height; closed lips measure up to about 0.03


@dataclass
class Face:
    box: Box
    confidence: float
    quality: float | None = None
    landmarks_confidence: float | None = None
    roll: float | None = None
    yaw: float | None = None
    mouth: Box | None = None  # the lips, only when they are open enough to show teeth


@dataclass
class Hand:
    box: Box
    confidence: float
    joints: int  # of 21, those seen with usable confidence
    side: str  # 'left', 'right', 'unknown'


@dataclass
class Wrist:
    """A confidently seen wrist with no detected hand near it."""
    side: str
    confidence: float
    crop: Box


@dataclass
class Detections:
    faces: list[Face] = field(default_factory=list)
    hands: list[Hand] = field(default_factory=list)
    bodies: int = 0
    lone_wrists: list[Wrist] = field(default_factory=list)
    aesthetic: float | None = None
    is_utility: bool | None = None
    problems: list[str] = field(default_factory=list)

    def as_dict(self) -> dict:
        return asdict(self)


def _pixel_buffer(im: Image.Image):
    """Vision leaks its own converted copy of every CGImage it is given, but not of a pixel buffer."""
    status, buffer = Quartz.CVPixelBufferCreate(None, im.width, im.height, Quartz.kCVPixelFormatType_32BGRA, None, None)
    if status:
        raise MemoryError(f"CVPixelBufferCreate failed ({status})")
    Quartz.CVPixelBufferLockBaseAddress(buffer, 0)
    try:
        stride = Quartz.CVPixelBufferGetBytesPerRow(buffer)
        pixels = Quartz.CVPixelBufferGetBaseAddress(buffer).as_buffer(stride * im.height)
        pixels[:] = im.convert("RGBA").tobytes("raw", "BGRA", stride)
    finally:
        Quartz.CVPixelBufferUnlockBaseAddress(buffer, 0)
    return buffer


def _top_left(rect) -> Box | None:
    return clamp_box(rect.origin.x, 1 - rect.origin.y - rect.size.height, rect.size.width, rect.size.height)


def _number(value) -> float | None:
    return None if value is None else round(float(value), 4)


def _run(handler, requests: list, problems: list[str], what: str) -> bool:
    ok, error = handler.performRequests_error_(requests, None)
    if not ok:
        problems.append(f"{what}: {error.localizedDescription() if error else 'failed'}")
    return bool(ok)


def detect(im: Image.Image) -> Detections:
    small = fit(im, _MAX_SIDE)
    # Every Objective-C object made here dies with the pool; only plain Python values leave.
    with objc.autorelease_pool():
        return _detect(small)


def _detect(im: Image.Image) -> Detections:
    out = Detections()
    # options must be None: a bridged Python dict raises NSInvalidArgumentException on macOS 27.
    handler = Vision.VNImageRequestHandler.alloc().initWithCVPixelBuffer_options_(_pixel_buffer(im), None)
    aspect = im.width / im.height

    # Rectangles first: on its own, the landmarks request uses an older detector that misses faces.
    faces = Vision.VNDetectFaceRectanglesRequest.alloc().init()
    if _run(handler, [faces], out.problems, "faces"):
        found = list(faces.results() or [])
        for name, kind in (("landmarks", "VNDetectFaceLandmarksRequest"), ("quality", "VNDetectFaceCaptureQualityRequest")):
            if found:
                request = getattr(Vision, kind).alloc().init()
                request.setInputFaceObservations_(found)
                if _run(handler, [request], out.problems, f"face {name}"):
                    found = list(request.results() or found)
        for obs in found:
            box = _top_left(obs.boundingBox())
            if box:
                points = obs.landmarks()
                out.faces.append(Face(
                    box, _number(obs.confidence()), _number(obs.faceCaptureQuality()),
                    _number(points.confidence()) if points else None, _number(obs.roll()), _number(obs.yaw()),
                    _open_mouth(points, box) if points else None,
                ))
        out.faces.sort(key=lambda f: f.box[2] * f.box[3], reverse=True)

    hands = Vision.VNDetectHumanHandPoseRequest.alloc().init()
    hands.setMaximumHandCount_(8)
    if _run(handler, [hands], out.problems, "hands"):
        out.hands = [h for obs in hands.results() or [] if (h := _hand(obs))]
        out.hands.sort(key=lambda h: h.box[2] * h.box[3], reverse=True)

    body = Vision.VNDetectHumanBodyPoseRequest.alloc().init()
    if _run(handler, [body], out.problems, "body pose"):
        poses = list(body.results() or [])
        out.bodies = len(poses)
        for obs in poses:
            out.lone_wrists += _lone_wrists(obs, out.hands, aspect)

    looks = Vision.VNCalculateImageAestheticsScoresRequest.alloc().init()
    if _run(handler, [looks], out.problems, "aesthetics"):
        for obs in list(looks.results() or [])[:1]:
            out.aesthetic = _number(obs.overallScore())
            out.is_utility = bool(obs.isUtility())
    return out


def _open_mouth(landmarks, face: Box) -> Box | None:
    inner, outer = landmarks.innerLips(), landmarks.outerLips()
    if not inner or not outer:
        return None

    def edges(region) -> tuple[float, float, float, float]:
        raw = region.normalizedPoints()  # within the face box, origin bottom left
        xs, ys = zip(*((float(raw[n].x), float(raw[n].y)) for n in range(region.pointCount())))
        return min(xs), min(ys), max(xs), max(ys)

    if edges(inner)[3] - edges(inner)[1] < _OPEN_MOUTH:
        return None
    x1, y1, x2, y2 = edges(outer)
    x, y, w, h = face
    return clamp_box(x + x1 * w, y + (1 - y2) * h, (x2 - x1) * w, (y2 - y1) * h)


def _points(obs, group) -> dict[str, tuple[float, float, float]]:
    """Joint name -> x, y (top-left origin), confidence."""
    points, _ = obs.recognizedPointsForJointsGroupName_error_(group, None)
    return {
        str(name): (float(p.location().x), 1 - float(p.location().y), float(p.confidence()))
        for name, p in (points or {}).items()
    }


def _hand(obs) -> Hand | None:
    seen = [p for p in _points(obs, Vision.VNHumanHandPoseObservationJointsGroupNameAll).values() if p[2] >= _JOINT_MIN]
    if len(seen) < 4:
        return None
    xs, ys = [p[0] for p in seen], [p[1] for p in seen]
    box = clamp_box(min(xs), min(ys), max(xs) - min(xs), max(ys) - min(ys))
    side = {-1: "left", 1: "right"}.get(int(obs.chirality()), "unknown")
    return Hand(box, _number(obs.confidence()), len(seen), side) if box else None


def _lone_wrists(obs, hands: list[Hand], aspect: float) -> list[Wrist]:
    pts = _points(obs, Vision.VNHumanBodyPoseObservationJointsGroupNameAll)
    wrists = []
    for side in ("Left", "Right"):
        wrist = pts.get(str(getattr(Vision, f"VNHumanBodyPoseObservationJointName{side}Wrist")))
        elbow = pts.get(str(getattr(Vision, f"VNHumanBodyPoseObservationJointName{side}Elbow")))
        if not wrist or wrist[2] < _WRIST_MIN or not (0.02 < wrist[0] < 0.98 and 0.02 < wrist[1] < 0.98):
            continue
        x, y, conf = wrist
        # Work in units of image height so distances are not distorted by the aspect ratio.
        reach, dx, dy = 0.12, 0.0, 0.0
        if elbow and elbow[2] >= _JOINT_MIN:
            dx, dy = (x - elbow[0]) * aspect, y - elbow[1]
            reach = min(0.35, max(0.05, math.hypot(dx, dy)))
        # A hand is roughly 3/4 of a forearm long and continues in the same direction.
        half = reach * 0.75
        cx, cy = x + dx * 0.35 / aspect, y + dy * 0.35
        crop = clamp_box(cx - half / aspect, cy - half, 2 * half / aspect, 2 * half)
        if crop and not any(_near(h.box, x, y, reach * 0.4, aspect) for h in hands):
            wrists.append(Wrist(side.lower(), round(conf, 4), crop))
    return wrists


def _near(box: Box, x: float, y: float, distance: float, aspect: float) -> bool:
    gap_x = max(box[0] - x, 0, x - box[0] - box[2]) * aspect
    gap_y = max(box[1] - y, 0, y - box[1] - box[3])
    return math.hypot(gap_x, gap_y) <= distance


def self_test() -> str | None:
    """None when Vision works, otherwise what went wrong."""
    im = Image.effect_noise((256, 256), 40).convert("RGB")
    try:
        problems = detect(im).problems
    except Exception as e:  # noqa: BLE001 - any bridge failure means "not working"
        return str(e)
    return "; ".join(problems) or None
