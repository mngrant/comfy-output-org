"""Does the generated face match its source photo? YuNet finds faces, AuraFace compares them.

Face embeddings exist only in memory while the engine runs. They are never written or logged.
"""
from __future__ import annotations

import hashlib
import sqlite3
from collections import OrderedDict
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

from .. import sealed
from ..common import EngineError
from .facemodels import DETECTOR, EMBEDDER, models_dir, ready, verify
from .images import Box, ImageProblem, clamp_box, covered, iou, load_rgb

PASTED = 0.92  # two different renders of one person don't get this close; a pasted photo does
_MIN_FACE_PX = 32
_SCORE_MIN = 0.6
_UNCLEAR = 0.8  # below this YuNet's landmarks wander, and even a true match can score low
# Standard five-point ArcFace positions in a 112x112 face: eyes, nose, mouth corners.
_TEMPLATE = np.array(
    [[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366], [41.5493, 92.3655], [70.7299, 92.2041]]
)


@dataclass
class Result:
    verdict: str = "not_graded"
    reason: str | None = None
    score: float | None = None
    cosine: float | None = None
    source_id: int | None = None
    source_name: str | None = None
    box: Box | None = None
    details: dict = field(default_factory=dict)


@dataclass
class _Face:
    box: Box
    side_px: float
    points: np.ndarray  # 5x2, pixels in the original image
    confidence: float


# ---- models ----

class _Models:
    def __init__(self) -> None:
        for model in (DETECTOR, EMBEDDER):
            if verify(model) != "ok":
                raise EngineError(f"{model.label} is not installed. Run setup to download it.")
        self.detector = cv2.FaceDetectorYN.create(
            str(models_dir() / DETECTOR.name), "", (320, 320), _SCORE_MIN, 0.3, 200
        )
        self.session, self.provider = _open_embedder(models_dir() / EMBEDDER.name)
        self.input = self.session.get_inputs()[0].name

    def faces(self, im: Image.Image) -> list[_Face]:
        """Largest first. One size misses faces another finds, so pool several and keep the surest of each."""
        found = [f for side in (640, 1024, 320) for f in self._faces_at(im, side)]
        if not found and max(im.size) > 1024:
            found = self._faces_at(im, 2048)  # small faces in a large picture
        kept: list[_Face] = []
        for face in sorted(found, key=lambda f: f.confidence, reverse=True):
            if not any(iou(face.box, k.box) > 0.3 or covered(face.box, k.box) > 0.7 or covered(k.box, face.box) > 0.7
                       for k in kept):
                kept.append(face)
        return sorted(kept, key=lambda f: f.box[2] * f.box[3], reverse=True)

    def _faces_at(self, im: Image.Image, long_side: int) -> list[_Face]:
        scale = min(1.0, long_side / max(im.size))
        size = (max(1, round(im.width * scale)), max(1, round(im.height * scale)))
        small = cv2.resize(np.asarray(im), size, interpolation=cv2.INTER_AREA)
        self.detector.setInputSize(size)
        _, rows = self.detector.detect(cv2.cvtColor(small, cv2.COLOR_RGB2BGR))
        to_full = np.array([im.width / size[0], im.height / size[1]])
        faces = []
        for row in rows if rows is not None else []:
            box = clamp_box(row[0] / size[0], row[1] / size[1], row[2] / size[0], row[3] / size[1])
            if box:
                side = float(min(row[2] * to_full[0], row[3] * to_full[1]))
                faces.append(_Face(tuple(map(float, box)), side, row[4:14].reshape(5, 2) * to_full, float(row[14])))
        return faces

    def embed(self, im: Image.Image, face: _Face) -> np.ndarray:
        pixels = align(np.asarray(im), face.points).astype(np.float32)
        blob = ((pixels - 127.5) / 127.5).transpose(2, 0, 1)[None]
        # Adding the mirror image evens out small landmark errors.
        vector = sum(
            self.session.run(None, {self.input: np.ascontiguousarray(b)})[0][0] for b in (blob, blob[..., ::-1])
        )
        return vector / np.linalg.norm(vector)


def _open_embedder(path: Path):
    """Neural Engine when it agrees with the CPU, otherwise the CPU."""
    import onnxruntime as ort

    ort.set_default_logger_severity(3)
    ort.disable_telemetry_events()
    cpu = ort.InferenceSession(str(path), providers=["CPUExecutionProvider"])
    name = cpu.get_inputs()[0].name
    cache = path.parent / "coreml"
    try:
        cache.mkdir(exist_ok=True)
        options = {
            "ModelFormat": "NeuralNetwork", "MLComputeUnits": "CPUAndNeuralEngine", "ModelCacheDirectory": str(cache),
        }
        fast = ort.InferenceSession(
            str(path), providers=[("CoreMLExecutionProvider", options), "CPUExecutionProvider"]
        )
        ramp = np.linspace(-1, 1, 112, dtype=np.float32)
        probe = np.stack([np.outer(ramp, ramp), np.tile(ramp, (112, 1)), np.tile(ramp[:, None], (1, 112))])[None]
        a, b = (s.run(None, {name: probe})[0][0] for s in (cpu, fast))
        if float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b))) > 0.999:
            return fast, "CoreML"
    except Exception:  # noqa: BLE001 - onnxruntime raises many types; the CPU always works
        pass
    return cpu, "CPU"


_models: _Models | None = None


def models() -> _Models:
    global _models
    if _models is None:
        _models = _Models()
    return _models


def align(pixels: np.ndarray, points: np.ndarray) -> np.ndarray:
    """Rotate, scale and shift the face so its five points land on the template."""
    matrix = similarity(points, _TEMPLATE)
    scale = float(np.hypot(matrix[0, 0], matrix[1, 0]))
    if scale < 0.5:  # shrink first, or a large face would alias
        factor = scale * 2
        height, width = pixels.shape[:2]
        size = (max(1, round(width * factor)), max(1, round(height * factor)))
        pixels = cv2.resize(pixels, size, interpolation=cv2.INTER_AREA)
        matrix = similarity(points * [size[0] / width, size[1] / height], _TEMPLATE)
    return cv2.warpAffine(pixels, matrix, (112, 112), flags=cv2.INTER_LINEAR)


def similarity(src: np.ndarray, dst: np.ndarray) -> np.ndarray:
    """Least-squares rotation + uniform scale + shift (Umeyama), as a 2x3 matrix."""
    src_mean, dst_mean = src.mean(0), dst.mean(0)
    a, b = src - src_mean, dst - dst_mean
    u, s, vt = np.linalg.svd(b.T @ a / len(src))
    sign = np.array([1.0, np.sign(np.linalg.det(u) * np.linalg.det(vt)) or 1.0])
    rotation = u @ np.diag(sign) @ vt
    scale = float((s * sign).sum() / a.var(0).sum())
    return np.hstack([scale * rotation, (dst_mean - scale * rotation @ src_mean)[:, None]])


# ---- source photos ----

_sources: OrderedDict[tuple, tuple[np.ndarray, int] | None] = OrderedDict()


def _source_embedding(row: sqlite3.Row) -> tuple[np.ndarray, int] | None:
    """Embedding of the largest face and the number of faces; None when there is no usable face."""
    path = Path(row["resolved_path"])
    im_stat = path.stat()
    key = (str(path), im_stat.st_mtime_ns, im_stat.st_size)
    if key not in _sources:
        data = None
        if path.suffix == sealed.ENDING:
            data = sealed.box(path.parent.parent).read(path)
        im = load_rgb(path, data)  # refuses iCloud-only files, so it comes before hashing
        if row["sha256"]:
            with path.open("rb") as f:
                if (sealed.digest(data) if data is not None else hashlib.file_digest(f, "sha256").hexdigest()) != row["sha256"]:
                    raise ImageProblem("it has changed since it was indexed")
        faces = [f for f in models().faces(im) if f.side_px >= _MIN_FACE_PX]
        _sources[key] = (models().embed(im, faces[0]), len(faces)) if faces else None
        while len(_sources) > 64:
            _sources.popitem(last=False)
    _sources.move_to_end(key)
    return _sources[key]


def _name(row: sqlite3.Row) -> str:
    return row["filename"].replace("\\", "/").rsplit("/", 1)[-1]


def _not_found(rows: list[sqlite3.Row]) -> str:
    row = rows[0]
    return {
        "missing": f"Source photo not found: {_name(row)}",
        "ambiguous": f"More than one photo is named {_name(row)}, so the right one is not certain",
        "cloud_only": f"Source photo is only in iCloud: {_name(row)}",
    }.get(row["match_status"], f"Source photo not found: {_name(row)}")


# ---- comparison ----

def to_score(cosine: float, pass_at: float, fail_at: float) -> float:
    """0..100 with the fail threshold at 50 and the pass threshold at 80."""
    fail_at = max(0.01, fail_at)
    pass_at = max(fail_at + 0.01, pass_at)
    top = max(PASTED, pass_at + 0.01)
    return round(float(np.interp(cosine, [0, fail_at, pass_at, top], [0, 50, 80, 100])), 1)


def find_faces(im: Image.Image) -> list[_Face] | None:
    """Faces in the output, or None when the face models are not installed."""
    return models().faces(im) if ready() else None


def compare(conn: sqlite3.Connection, image: sqlite3.Row, im: Image.Image, settings: dict,
            all_faces: list[_Face] | None = None, face_seen: bool = False) -> Result:
    """`face_seen`: another detector found a face, so an empty `all_faces` doesn't prove there is none."""
    rows = conn.execute("SELECT * FROM image_sources WHERE image_id = ? ORDER BY id", (image["id"],)).fetchall()
    transfer = bool(image["has_likeness_transfer"])
    wanted = [r for r in rows if r["role"] == "face"]
    guessed = not wanted and transfer
    if guessed:
        wanted = [r for r in rows if r["role"] in ("reference", "unknown")]
    if not wanted:
        return Result(reason=(
            "The workflow transfers a likeness, but no source photo could be identified" if transfer
            else "No face source photo in this workflow"
        ))
    if image["is_composite"] == 1:
        return Result(reason="Comparison sheet, not a single output")
    found = [r for r in wanted if r["match_status"] == "found" and r["resolved_path"]]
    if not found:
        return Result(reason=_not_found(wanted))

    usable: list[tuple[sqlite3.Row, np.ndarray, int]] = []
    problems = []
    for row in found:
        try:
            entry = _source_embedding(row)
        except FileNotFoundError:
            problems.append(f"Source photo not found: {_name(row)}")
        except (ImageProblem, OSError) as e:
            problems.append(f"Source photo {_name(row)} could not be used: {e}")
        else:
            if entry:
                usable.append((row, *entry))
            else:
                problems.append(f"No face found in source photo {_name(row)}")
    if not usable:
        return Result(reason=problems[0])

    pass_at, fail_at = float(settings["likeness_pass_cosine"]), float(settings["likeness_fail_cosine"])
    if guessed and any(float(usable[0][1] @ other[1]) < pass_at for other in usable[1:]):
        return Result(reason="Several source photos show different people, and the workflow does not say which one is the face")

    if all_faces is None:
        all_faces = models().faces(im)
    faces = [f for f in all_faces if f.side_px >= _MIN_FACE_PX]
    if not faces:
        if all_faces:
            return Result(reason="The face in this image is too small to compare")
        if face_seen:
            return Result(reason="The face in this image is too unclear to compare")
        row = usable[0][0]
        if transfer:
            return Result("fail", f"No face found in this image to compare with {_name(row)}", 0.0,
                          source_id=row["id"], source_name=_name(row))
        return Result(reason="No face found in this image")

    # Ten is plenty: faces are sorted by size and the subject is never the eleventh largest.
    embedded = [(f, models().embed(im, f)) for f in faces[:10]]
    cosine, face, (row, _, source_faces) = max(
        ((float(vector @ source[1]), f, source) for f, vector in embedded for source in usable), key=lambda t: t[0]
    )
    details = {"faces_in_output": len(faces), "faces_in_source": source_faces, "sources_compared": len(usable)}
    if cosine > PASTED and len(faces) > 1:
        return Result(
            reason="The source photo itself seems to be part of this image, so the generated face cannot be graded",
            details=details,
        )

    verdict = "pass" if cosine >= pass_at else "fail" if cosine < fail_at else "review"
    text = {"pass": "Matches", "review": "Partly matches", "fail": "Does not match"}[verdict]
    notes = [f"{text} source photo {_name(row)}"]
    if guessed:
        notes.append("the workflow does not label the face source, so this is the most likely photo")
    if source_faces > 1:
        notes.append(f"the source shows {source_faces} faces; the largest was used")
    if face.confidence < _UNCLEAR:
        notes.append("the face is turned, covered or stylized, so the result is less certain")
    return Result(
        verdict, "; ".join(notes), to_score(cosine, pass_at, fail_at), round(cosine, 4),
        row["id"], _name(row), face.box, details,
    )
