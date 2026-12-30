"""Shared helpers: paths, JSON Lines output, settings defaults."""
from __future__ import annotations

import json
import os
import select
import sys
import time
from pathlib import Path

SF_DATALESS = 0x40000000  # macOS: contents live only in iCloud; reading would download them

DEFAULTS: dict[str, str] = {
    "vision_model": "qwen3.8:27b-mxfp8",
    "hand_model": "clef-2:35b-a3b-nvfp4",  # a second opinion on hands, used when it is installed; "off" to do without
    "scene_check": "1",  # ask separately whether the whole scene looks artificial; "0" saves that time
    "pass_at": "80",
    "fail_below": "55",
    "likeness_pass_cosine": "0.50",
    "likeness_fail_cosine": "0.32",
    "sidecar_location": "beside",
    "keep_source_copies": "1",
    # Close-ups on a rented GPU, see analysis/remote.py. Off until someone turns it on.
    "remote_enabled": "0",
    "remote_faces": "0",
    "remote_whole": "0",              # whole images too, and with them everything else
    "remote_only": "0",              # with whole images: the models on this Mac stay off, and what only they can do waits
    "remote_keep_minutes": "15",     # how long an unused pod waits for the next run, also while the app is closed
    "remote_max_price": "1.20",      # USD per hour
    "remote_spend_limit": "1.00",    # USD per pod
    "remote_idle_minutes": "5",
    "remote_max_minutes": "60",
    "remote_min_images": "20",       # fewer than this are done before a pod has started
    "remote_model": "Qwen/Qwen3.8-27B-FP8",
    "remote_model_revision": "c3a462cc3d38cf351f3b26cbd763469eeb74ef81",
    "remote_gpus": "NVIDIA L40,NVIDIA L40S,NVIDIA RTX 6000 Ada Generation,NVIDIA RTX A6000,NVIDIA A40",
    "remote_image": "",               # the server software; empty for the one in pod/template.json
    "remote_volume": "",
    "remote_data_center": "",
}


class EngineError(Exception):
    """A failure with a message written for the person using the app."""


def home() -> Path:
    override = os.environ.get("IMAGEORG_HOME")
    return Path(override) if override else Path.home() / "Library/Application Support/ImageOrg"


AWAY = "The library is on a drive or in a disk image that isn't open. Open it, then try again."


def _record() -> dict | None:
    """`library.json`, which only the app writes. It says which folder the library was moved to."""
    try:
        d = json.loads((home() / "library.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        raise EngineError("The file that says where the library is can't be read. Open Comfy Output Org to choose the library again.") from e
    if isinstance(d, dict) and isinstance(d.get("version"), int):
        if d["version"] > 3:
            raise EngineError("This library was moved by a newer version of Comfy Output Org. Update the app to open it.")
        if d["version"] in (2, 3) and all(isinstance(d.get(k), str) and d[k] for k in ("id", "folder")):
            return d
    raise EngineError("The file that says where the library is is damaged or from an older version. Open Comfy Output Org to choose the library again.")


def moved_to() -> Path | None:
    """The folder the library was moved to, whether or not it can be reached. None for the usual place."""
    return Path(r["folder"]) if (r := _record()) else None


def is_away() -> bool:
    """True when the library was moved to a folder that isn't there now. Another library in that place doesn't count."""
    if not (r := _record()):
        return False
    folder = Path(r["folder"])
    try:
        return (folder / "library-id").read_text(encoding="utf-8").strip() != r["id"] or not (folder / "library.sqlite").exists()
    except (OSError, ValueError):
        return True


def library() -> Path:
    """The folder with library.sqlite and sources/."""
    if is_away():
        raise EngineError(AWAY)
    return moved_to() or home()


_keys: dict[str, str] | None = None


def keys(wait: float = 10) -> dict[str, str]:
    """One JSON line on standard input, read once: {"library_key": …, "api_key": …, "pod_key": …, "request": …}. Keys and prompts never
    travel as arguments, files or variables."""
    global _keys
    if _keys is None:
        _keys = {} if sys.stdin is None or sys.stdin.isatty() else _read_keys(wait)
    return _keys


def forget_keys() -> None:
    global _keys
    _keys = None


def _read_keys(wait: float) -> dict[str, str]:
    line, end, source = b"", time.monotonic() + wait, sys.stdin.fileno()
    while not line.endswith(b"\n") and len(line) < 200_000:
        if not select.select([source], [], [], max(0.0, end - time.monotonic()))[0]:
            break
        byte = os.read(source, 1)
        if not byte:
            break
        line += byte
    try:
        found = json.loads(line)
        return {k: v for k, v in found.items() if isinstance(v, str) and v}
    except (ValueError, AttributeError):
        return {}


def emit(event: str, **fields) -> None:
    sys.stdout.write(json.dumps({"event": event, **fields}, ensure_ascii=False) + "\n")
    sys.stdout.flush()


# The only decoders image files may reach. Pillow can otherwise pass a file that is really PostScript to another program.
IMAGE_FORMATS = ("PNG", "JPEG", "WEBP")  # JPEG includes the multi-picture files some phones make


def is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)
