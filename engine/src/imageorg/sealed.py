"""An encrypted library. SQLCipher encrypts the database, AES-256-GCM every other file. See "Encrypted library" in docs/CONTRACT.md.

The app keeps the key in the Keychain and hands it over on standard input. It is never an argument, a variable or a file.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import uuid
from pathlib import Path

from .common import EngineError, forget_keys, keys, library

INFO = "encryption.json"  # says that a library is encrypted, and with which key. Not secret
ENDING = ".sealed"
MAGIC = b"COOSEAL1"


class Damaged(OSError):
    """Not what was saved: cut off, changed, or sealed with another key."""


class Box:
    """Everything one library key opens. The Swift side is Data/LibrarySeal.swift; both must agree to the byte."""

    def __init__(self, key: bytes):
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        from cryptography.hazmat.primitives.kdf.hkdf import HKDF

        def part(use: str) -> bytes:
            return HKDF(hashes.SHA256(), 32, None, use.encode()).derive(key)

        self.database = f"x'{part('database').hex()}'"  # SQLCipher's way of writing a key that isn't a password
        self._files, self._previews = AESGCM(part("files")), AESGCM(part("preview names"))
        self._sources, self._check = part("source names"), part("check")

    def check(self, key_id: str) -> str:
        return hmac.digest(self._check, key_id.encode(), "sha256").hex()

    def source_name(self, sha: str) -> str:
        """The same photo always gets the same name, which says nothing without the key."""
        return hmac.digest(self._sources, sha.encode(), "sha256").hex()[:40] + ENDING

    def preview_name(self, stem: str) -> str:
        """The app reads a preview's image and date back from its name."""
        nonce = os.urandom(12)
        return (nonce + self._previews.encrypt(nonce, stem.encode(), None)).hex() + ENDING

    def preview_stem(self, name: str) -> str | None:
        """The other way round. None for a file that isn't one of this library's previews."""
        from cryptography.exceptions import InvalidTag
        try:
            data = bytes.fromhex(name.removesuffix(ENDING))
            return self._previews.decrypt(data[:12], data[12:], None).decode() if name.endswith(ENDING) else None
        except (InvalidTag, ValueError):
            return None

    def seal(self, data: bytes, name: str) -> bytes:
        nonce = os.urandom(12)
        return MAGIC + nonce + self._files.encrypt(nonce, data, name.encode())

    def read(self, path: Path) -> bytes:
        from cryptography.exceptions import InvalidTag
        data = path.read_bytes()
        try:
            if not data.startswith(MAGIC):
                raise InvalidTag
            return self._files.decrypt(data[8:20], data[20:], path.name.encode())
        except (InvalidTag, ValueError) as e:
            raise Damaged("it is damaged") from e

    def write(self, path: Path, data: bytes) -> None:
        """Whole or not at all, and never readable on the way."""
        part = path.with_name(f"{uuid.uuid4().hex}.part")
        try:
            with open(os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
                f.write(self.seal(data, path.name))
                f.flush()
                os.fsync(f.fileno())
            os.replace(part, path)
        except OSError:
            part.unlink(missing_ok=True)
            raise


_open: dict[str, Box] = {}


def box(folder: Path | None = None, key: str = "library_key") -> Box | None:
    """What opens the library in `folder`, or None when it isn't encrypted."""
    folder = folder or library()
    try:
        info = json.loads((folder / INFO).read_text(encoding="utf-8"))
        key_id, check = info["key_id"], info["check"]
        if info["version"] != 1 or not isinstance(key_id, str) or not isinstance(check, str):
            raise ValueError
    except FileNotFoundError:
        return None
    except (OSError, ValueError, KeyError, TypeError) as e:
        raise EngineError(f"The file {INFO} in the library's folder can't be read. Restore it from a backup.") from e
    if check in _open:
        return _open[check]
    text = keys().get(key, "")
    if not text:
        raise EngineError("This library is encrypted, so only Comfy Output Org can open it. Use the app instead.")
    try:
        found = Box(bytes.fromhex(text))
    except ValueError:
        found = None
    if not found or not hmac.compare_digest(found.check(key_id), check):
        raise EngineError("This isn't the key of this library.")
    _open[check] = found
    return found


def forget() -> None:
    forget_keys()
    _open.clear()


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()
