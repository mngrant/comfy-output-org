"""Shared helpers: paths, JSON Lines output, settings defaults."""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

SF_DATALESS = 0x40000000  # macOS: contents live only in iCloud; reading would download them

DEFAULTS: dict[str, str] = {
    "vision_model": "qwen3.8:27b-mxfp8",
    "hand_model": "clef-2:35b-a3b-nvfp4",  # a second opinion on hands, used when it is installed; "off" to do without
    "pass_at": "80",
    "fail_below": "55",
    "likeness_pass_cosine": "0.50",
    "likeness_fail_cosine": "0.32",
    "sidecar_location": "beside",
    "keep_source_copies": "1",
    # Close-ups on a rented GPU, see analysis/remote.py. Off until someone turns it on.
    "remote_enabled": "0",
    "remote_faces": "0",
    "remote_max_price": "1.20",      # USD per hour
    "remote_spend_limit": "1.00",    # USD per run
    "remote_idle_minutes": "5",
    "remote_max_minutes": "60",
    "remote_min_images": "20",       # fewer than this are done before a pod has started
    "remote_model": "Qwen/Qwen3.8-27B-FP8",
    "remote_model_revision": "c3a462cc3d38cf351f3b26cbd763469eeb74ef81",
    "remote_gpus": "NVIDIA L40,NVIDIA L40S,NVIDIA RTX 6000 Ada Generation,NVIDIA RTX A6000,NVIDIA A40",
    "remote_volume": "",
    "remote_data_center": "",
}


class EngineError(Exception):
    """A failure with a message written for the person using the app."""


def home() -> Path:
    override = os.environ.get("IMAGEORG_HOME")
    return Path(override) if override else Path.home() / "Library/Application Support/ImageOrg"


LOCKED = "The library is encrypted and locked. Open Comfy Output Org to unlock it, then try again."


def encrypted() -> bool:
    """True when `library.json`, which only the app writes, says the library is in an encrypted disk image."""
    try:
        d = json.loads((home() / "library.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return False
    except (OSError, ValueError) as e:
        raise EngineError("The file that says where the library is can't be read. Open Comfy Output Org to choose the library again.") from e
    if not isinstance(d, dict) or not isinstance(d.get("version"), int) or not isinstance(d.get("container"), str):
        raise EngineError("The file that says where the library is is damaged. Open Comfy Output Org to choose the library again.")
    if d["version"] > 1:
        raise EngineError("This library was set up by a newer version of Comfy Output Org. Update the app to open it.")
    return True


def mount_point() -> Path:
    """Where the app opens the encrypted library. The folder above it is private to the user."""
    return home() / "Unlocked" / "Library"


def library() -> Path:
    """The folder with library.sqlite and sources/."""
    if not encrypted():
        return home()
    if not os.path.ismount(mount_point()):
        raise EngineError(LOCKED)
    return mount_point()


def emit(event: str, **fields) -> None:
    sys.stdout.write(json.dumps({"event": event, **fields}, ensure_ascii=False) + "\n")
    sys.stdout.flush()


# The only decoders image files may reach. Pillow can otherwise pass a file that is really PostScript to another program.
IMAGE_FORMATS = ("PNG", "JPEG", "WEBP")  # JPEG includes the multi-picture files some phones make


def is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)
