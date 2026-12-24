"""Loading, cropping and measuring pixels. Everything downstream sees one upright RGB image."""
from __future__ import annotations

import io
import os
from pathlib import Path
from typing import NamedTuple

import cv2
import numpy as np
from PIL import Image, ImageOps

from ..common import IMAGE_FORMATS, is_dataless

CROP_SIDE = 896  # long side of every close-up
Box = tuple[float, float, float, float]  # x, y, w, h in 0..1, origin top-left


class View(NamedTuple):
    """One picture for the vision model: a close-up, for hands one of the two views of it, or the whole image."""
    kind: str
    name: str  # "wide" or "closer"; "whole" for the whole image; for a spot check what it is about
    frame: Box  # the close-up it belongs to
    spot: Box  # what it shows, on the image as it is, even when `part` is mirrored
    part: Image.Image
    factor: float  # how much it was enlarged
    sheet: int | None = 0  # whether it is several pictures side by side; None when that is not known
    mark: tuple[int, int, int, int] = (0, 0, 1000, 1000)  # for a spot check, the place in `part`


class ImageProblem(Exception):
    """This one image can't be used; the message is shown to the person."""


def load_rgb(path: str | Path, data: bytes | None = None) -> Image.Image:
    """Open an image upright (EXIF applied) as RGB. Never triggers an iCloud download. `data` is what an encrypted file holds."""
    try:
        st = os.stat(path)
    except FileNotFoundError:
        raise ImageProblem("The file is no longer at this location.") from None
    except OSError as e:
        raise ImageProblem(f"The file could not be opened: {e.strerror or e}.") from e
    if is_dataless(st):
        raise ImageProblem("The file is only in iCloud. Download it in Finder first.")
    try:
        with Image.open(path if data is None else io.BytesIO(data), formats=IMAGE_FORMATS) as im:
            im = ImageOps.exif_transpose(im)
            if im.has_transparency_data:
                im = im.convert("RGBA")
                flat = Image.new("RGBA", im.size, (255, 255, 255, 255))
                flat.alpha_composite(im)
                im = flat
            elif im.mode.startswith("I;16"):
                im = Image.fromarray((np.asarray(im) >> 8).astype(np.uint8))
            return im.convert("RGB")
    except (OSError, ValueError, SyntaxError, Image.DecompressionBombError) as e:
        raise ImageProblem("The file is damaged or is not an image this app can read.") from e


def fit(im: Image.Image, long_side: int) -> Image.Image:
    """Shrink so the long side is at most long_side. Never enlarges."""
    scale = long_side / max(im.size)
    if scale >= 1:
        return im
    size = (max(1, round(im.width * scale)), max(1, round(im.height * scale)))
    return im.resize(size, Image.Resampling.LANCZOS, reducing_gap=3.0)


def crop(im: Image.Image, box: Box, long_side: int) -> Image.Image:
    """Cut out a normalized box and bring its long side to long_side (at most 4x enlargement)."""
    x, y, w, h = box
    left, top = int(x * im.width), int(y * im.height)
    right = max(left + 1, min(im.width, round((x + w) * im.width)))
    bottom = max(top + 1, min(im.height, round((y + h) * im.height)))
    part = im.crop((left, top, right, bottom))
    scale = min(long_side / max(part.size), 4.0)
    size = (max(32, round(part.width * scale)), max(32, round(part.height * scale)))
    return part.resize(size, Image.Resampling.LANCZOS)


def crop_scale(box: Box, width: int | None, height: int | None) -> float:
    """How much `crop` enlarges a close-up for the vision model."""
    side = max(box[2] * (width or 0), box[3] * (height or 0))
    return min(CROP_SIDE / side, 4.0) if side else 1.0


def jpeg(im: Image.Image) -> bytes:
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=93, subsampling=0)
    return buf.getvalue()


def sharpness(im: Image.Image) -> float | None:
    """Detail in the sharpest parts of the picture, so a blurred backdrop doesn't count against it.

    95th percentile of per-tile Laplacian variance at a fixed size. None when the image is flat.
    """
    gray = cv2.cvtColor(np.asarray(fit(im, 1024)), cv2.COLOR_RGB2GRAY)
    if float(gray.std()) < 4:
        return None
    lap = cv2.Laplacian(gray, cv2.CV_32F)
    tiles = [
        float(tile.var())
        for row in np.array_split(lap, 12, axis=0)
        for tile in np.array_split(row, 12, axis=1)
        if tile.size
    ]
    return round(float(np.percentile(tiles, 95)), 2)


# ---- box geometry ----

def clamp_box(x: float, y: float, w: float, h: float) -> Box | None:
    x2, y2 = min(1.0, x + w), min(1.0, y + h)
    x, y = max(0.0, x), max(0.0, y)
    return (x, y, x2 - x, y2 - y) if x2 - x > 1e-4 and y2 - y > 1e-4 else None


def intersection(a: Box, b: Box) -> float:
    w = min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0])
    h = min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1])
    return w * h if w > 0 and h > 0 else 0.0


def iou(a: Box, b: Box) -> float:
    i = intersection(a, b)
    return i / (a[2] * a[3] + b[2] * b[3] - i) if i else 0.0


def covered(inner: Box, outer: Box) -> float:
    """Share of `inner` that lies inside `outer`."""
    return intersection(inner, outer) / (inner[2] * inner[3])


def from_crop(box: Box, frame: Box) -> Box | None:
    """Map a box measured inside a crop back to the full image."""
    return clamp_box(
        frame[0] + box[0] * frame[2], frame[1] + box[1] * frame[3], box[2] * frame[2], box[3] * frame[3]
    )
