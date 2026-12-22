"""Face model files: where they live, checksum verification, download."""
from __future__ import annotations

import hashlib
import json
import os
import tempfile
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from ..common import EngineError, home


@dataclass(frozen=True)
class ModelFile:
    name: str
    label: str
    url: str
    sha256: str


DETECTOR = ModelFile(
    "face_detection_yunet_2023mar.onnx",
    "Face detector (YuNet)",
    "https://huggingface.co/opencv/face_detection_yunet/resolve/"
    "3cc26e7f1014a5ee5d74a42acee58bafc9d0a310/face_detection_yunet_2023mar.onnx",
    "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4",
)
EMBEDDER = ModelFile(
    "glintr100.onnx",
    "Face comparison (AuraFace)",
    "https://huggingface.co/fal/AuraFace-v1/resolve/"
    "af6d057c9b0ec4071d4c49c80e3539258798b609/glintr100.onnx",
    "a7933ea5330113b01c9b60351d8f4c33003f145d8470ac5f0e52ee2effe25c60",
)
MODELS = (DETECTOR, EMBEDDER)

_STAMP = ".verified.json"
_CHUNK = 1 << 20


def models_dir() -> Path:
    return home() / "models"


def _sha256(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def _read_stamps(folder: Path) -> dict:
    try:
        data = json.loads((folder / _STAMP).read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _write_stamps(folder: Path, stamps: dict) -> None:
    try:
        tmp = folder / f"{_STAMP}.{os.getpid()}"
        tmp.write_text(json.dumps(stamps))
        os.replace(tmp, folder / _STAMP)
    except OSError:
        pass  # only a cache; the next run hashes again


def verify(model: ModelFile) -> str:
    """'ok', 'missing' or 'corrupt'. Hashes once per file version, then trusts size + mtime."""
    path = models_dir() / model.name
    try:
        st = path.stat()
    except OSError:
        return "missing"
    key = [model.sha256, st.st_size, st.st_mtime_ns]
    stamps = _read_stamps(path.parent)
    if stamps.get(model.name) == key:
        return "ok"
    if _sha256(path) != model.sha256:
        return "corrupt"
    stamps[model.name] = key
    _write_stamps(path.parent, stamps)
    return "ok"


def ready() -> bool:
    return all(verify(m) == "ok" for m in MODELS)


def setup_models(emit: Callable[..., None]) -> Path:
    """Download any missing or damaged face model. Progress is in bytes, per file."""
    folder = models_dir()
    folder.mkdir(parents=True, exist_ok=True)
    for model in MODELS:
        if verify(model) != "ok":
            _download(model, folder / model.name, emit)
            if verify(model) != "ok":
                raise EngineError(f"{model.label} could not be saved correctly. Run setup again.")
    return folder


def _download(model: ModelFile, dest: Path, emit: Callable[..., None]) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{model.name}.", suffix=".part", dir=dest.parent)
    tmp = Path(tmp_name)
    try:
        digest = hashlib.sha256()
        with os.fdopen(fd, "wb") as out, urllib.request.urlopen(model.url, timeout=60) as resp:
            total = int(resp.headers.get("Content-Length") or 0) or None
            done, reported = 0, 0
            emit("progress", done=0, total=total, path=str(dest))
            while chunk := resp.read(_CHUNK):
                out.write(chunk)
                digest.update(chunk)
                done += len(chunk)
                if done - reported >= 8 * _CHUNK or done == total:
                    reported = done
                    emit("progress", done=done, total=total, path=str(dest))
            out.flush()
            os.fsync(out.fileno())
        if digest.hexdigest() != model.sha256:
            raise EngineError(
                f"{model.label} downloaded, but its checksum is wrong, so it was discarded. Run setup again."
            )
        os.chmod(tmp, 0o644)
        os.replace(tmp, dest)
    except OSError as e:
        raise EngineError(
            f"Could not download {model.label}: {e}. Check the internet connection and free disk space, "
            "then run setup again."
        ) from e
    finally:
        tmp.unlink(missing_ok=True)
