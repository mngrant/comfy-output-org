"""Who the picture is about. Small faces beside a much larger one are bystanders, and nobody rejects a picture over those."""
from __future__ import annotations

import math
import re

from .images import Box, clamp_box, covered, iou

_BYSTANDER = 0.5  # of the size of the largest face
_SURE = 0.8
_IN_WORDS = re.compile(
    r"\b(?:bystander|passer-?by|passers-?by|onlooker|pedestrian)s?\b"
    r"|\bbackground (?:person|people|figure|man|men|woman|women|face|character)s?\b"
    r"|\b(?:person|people|figure|man|men|woman|women|face)s? (?:\w+ )?in the (?:\w+ )?background\b", re.I)


def face_frame(box: Box) -> Box | None:
    """Face plus hair, ears and the neck, where head-swap seams show."""
    x, y, w, h = box
    return clamp_box(x - 0.45 * w, y - 0.5 * h, 1.9 * w, 2.2 * h)


def unsure_faces(faces: list[dict]) -> list[Box]:
    """Of the faces as `vision.Detections` saves them, those that only YuNet found, and without much confidence. Many are a
    back, a knee or an animal. They get a close look, but must not decide whom the picture is about."""
    return [tuple(f["box"]) for f in faces if f.get("landmarks_confidence") is None and (f.get("confidence") or 0) < _SURE]


def _size(box: Box) -> float:
    return math.sqrt(box[2] * box[3])


class People:
    def __init__(self, faces: list[Box], unsure: list[Box] = ()):
        self.main = max([f for f in faces if f not in unsure] or faces, key=_size, default=None)
        self.bystanders = [f for f in faces if _size(f) < _BYSTANDER * _size(self.main)]

    def _near_bystander(self, box: Box) -> bool:
        """Inside the space a bystander's body and arms take up."""
        return any(covered(box, (x - 3 * w, y - h, 7 * w, 10 * h)) > 0.6 for x, y, w, h in self.bystanders)

    def is_bystander_crop(self, kind: str, frame: Box) -> bool:
        if kind == "hand":
            # Hands are about as big as faces, so a hand of the main person never gets a close-up this small.
            return bool(self.main) and frame[3] < 0.6 * self.main[3] and self._near_bystander(frame)
        return any(kind == "face" and (own := face_frame(f)) and iou(own, frame) > 0.9 for f in self.bystanders)

    def is_about_bystander(self, description: str, box: Box | None) -> bool:
        if _IN_WORDS.search(description):
            return True
        return bool(box and self.main) and _size(box) < 0.6 * _size(self.main) and self._near_bystander(box)
