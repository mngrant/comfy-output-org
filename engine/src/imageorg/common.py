"""Shared helpers: paths, JSON Lines output, settings defaults."""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

SF_DATALESS = 0x40000000  # macOS: contents live only in iCloud; reading would download them

DEFAULTS: dict[str, str] = {
    "vision_model": "qwen3.8:27b-mxfp8",
    "pass_at": "80",
    "fail_below": "55",
    "likeness_pass_cosine": "0.50",
    "likeness_fail_cosine": "0.32",
    "sidecar_location": "beside",
    "keep_source_copies": "1",
}


class EngineError(Exception):
    """A failure with a message written for the person using the app."""


def home() -> Path:
    override = os.environ.get("IMAGEORG_HOME")
    return Path(override) if override else Path.home() / "Library/Application Support/ImageOrg"


def emit(event: str, **fields) -> None:
    sys.stdout.write(json.dumps({"event": event, **fields}, ensure_ascii=False) + "\n")
    sys.stdout.flush()


# The only decoders image files may reach. Pillow can otherwise pass a file that is really PostScript to another program.
IMAGE_FORMATS = ("PNG", "JPEG", "WEBP")  # JPEG includes the multi-picture files some phones make


def is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)
