"""Does a face have the same grain as the picture around it? Measured from the pixels, without a model.

A face that was swapped in or repaired on its own is often clean in a grainy picture, or the other way round, and the vision
model rarely notices. Color was tried in the same way: untouched photos differ as much between face and neck as altered ones.
"""
from __future__ import annotations

import cv2
import numpy as np
from PIL import Image

from .images import Box, fit

_SIDE = 1536
_MIN_FACE = 90  # pixels across; a smaller one has too few even spots to compare
_SPOT = 7
# Of 74 untouched sample photos, none had a face with less than 0.58 of the grain around it, or more than 4.3 in the face.
_TOO_CLEAN, _GRAINY_AROUND = 0.4, 1.5
_TOO_GRAINY, _GRAINY_FACE = 3.2, 5.5


def compare(im: Image.Image, face: Box) -> dict | None:
    """`face` and `around`: the grain in the evenest fifth of each, in steps of brightness out of 255. None when it can't be told."""
    small = fit(im, _SIDE)
    x, y, w, h = face[0] * small.width, face[1] * small.height, face[2] * small.width, face[3] * small.height
    if min(w, h) < _MIN_FACE:
        return None
    left, top = max(0, int(x - 1.5 * w)), max(0, int(y - h))
    part = small.crop((left, top, min(small.width, int(x + 2.5 * w)), min(small.height, int(y + 3.2 * h))))
    gray = cv2.cvtColor(np.asarray(part), cv2.COLOR_RGB2GRAY).astype(np.float32)
    rough = gray - cv2.GaussianBlur(gray, (0, 0), 1.0)
    rows, columns = gray.shape[0] // _SPOT, gray.shape[1] // _SPOT

    def spots(a: np.ndarray) -> np.ndarray:
        return a[:rows * _SPOT, :columns * _SPOT].reshape(rows, _SPOT, columns, _SPOT).swapaxes(1, 2).reshape(rows, columns, -1)

    grain, light = spots(rough).std(axis=2), spots(gray).mean(axis=2)
    across = ((np.arange(columns) + 0.5) * _SPOT + left - x) / w - 0.5
    down = ((np.arange(rows) + 0.5) * _SPOT + top - y)[:, None] / h - 0.46
    usable = (light > 38) & (light < 238)  # clipped black and white have no grain left
    inside = grain[usable & ((across / 0.42) ** 2 + (down / 0.5) ** 2 < 1)]
    outside = grain[usable & ((across / 0.75) ** 2 + (down / 0.85) ** 2 > 1)]
    if inside.size < 20 or outside.size < 40:
        return None
    return {"face": round(float(np.percentile(inside, 20)), 2), "around": round(float(np.percentile(outside, 20)), 2)}


def differs(measured: dict | None) -> str | None:
    """What is wrong in plain words, or None when the two fit."""
    if not measured:
        return None
    face, around = measured["face"], measured["around"]
    if around >= _GRAINY_AROUND and face <= _TOO_CLEAN * around:
        return "The face is much smoother than the grain in the rest of the picture."
    if face >= _GRAINY_FACE and face >= _TOO_GRAINY * around:
        return "The face is much grainier than the rest of the picture."
    return None
