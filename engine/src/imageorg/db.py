"""Database access. The engine creates and migrates the schema; the app only reads it and writes reviews/settings."""
from __future__ import annotations

import os
import re
from pathlib import Path

from sqlcipher3 import dbapi2 as sqlite3

from . import sealed
from .common import DEFAULTS, EngineError, library, moved_to

SCHEMA_VERSION = 1
CIPHER = 4  # SQLCipher's file format, so a later version keeps reading it


def default_path() -> Path:
    return library() / "library.sqlite"


def _never_replace_an_absent_library(p: Path) -> None:
    """SQLite and mkdir would happily start an empty library where the moved one should be."""
    folder = moved_to()
    if folder and os.path.realpath(p.parent) == os.path.realpath(folder):
        library()


def open_file(p: Path, box: sealed.Box | None) -> sqlite3.Connection:
    conn = sqlite3.connect(p, timeout=5.0, isolation_level=None)  # explicit transactions only
    conn.row_factory = sqlite3.Row
    if box:  # before anything else, or SQLCipher takes the file for a damaged one
        conn.execute(f'PRAGMA key="{box.database}"')
        conn.execute(f"PRAGMA cipher_compatibility={CIPHER}")
    try:
        conn.execute("SELECT count(*) FROM sqlite_master").fetchone()
    except sqlite3.DatabaseError as e:
        conn.close()
        if "not a database" in str(e):
            raise EngineError("The library file can't be read. It is damaged or was encrypted with another key.") from e
        raise
    return conn


def connect(path: str | Path | None = None) -> sqlite3.Connection:
    p = Path(path) if path else default_path()
    _never_replace_an_absent_library(p)
    p.parent.mkdir(parents=True, exist_ok=True)
    conn = open_file(p, sealed.box(p.parent))
    conn.execute("PRAGMA busy_timeout=5000")
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA temp_store=MEMORY")  # sorting must not spill prompts into a temporary file
    version = conn.execute("PRAGMA user_version").fetchone()[0]
    if version > SCHEMA_VERSION:
        raise EngineError("This library was made by a newer version of Comfy Output Org. Update the app to open it.")
    # Tables added since version 1 only need creating, and everything in the script is "IF NOT EXISTS".
    schema = Path(__file__).with_name("schema.sql").read_text()
    there = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if not version or not set(re.findall(r"^CREATE TABLE IF NOT EXISTS (\w+)", schema, re.M)) <= there:
        conn.executescript(schema)
        if not version:  # sidecars are plain text beside the images, so new libraries start without them
            conn.execute("INSERT OR IGNORE INTO settings(key, value) VALUES ('sidecar_location', 'off')")
        conn.execute(f"PRAGMA user_version={SCHEMA_VERSION}")
    return conn


class transaction:
    def __init__(self, conn: sqlite3.Connection):
        self.conn = conn

    def __enter__(self):
        self.conn.execute("BEGIN IMMEDIATE")
        return self.conn

    def __exit__(self, exc_type, *_):
        self.conn.execute("ROLLBACK" if exc_type else "COMMIT")
        return False


def settings(conn: sqlite3.Connection) -> dict[str, str]:
    out = dict(DEFAULTS)
    out.update({r["key"]: r["value"] for r in conn.execute("SELECT key, value FROM settings")})
    return out


def read_ids(conn: sqlite3.Connection, ids_file: str | None) -> list[int]:
    """Ids from a file (one per line), or every image when no file is given."""
    if ids_file is None:
        return [r[0] for r in conn.execute("SELECT id FROM images ORDER BY created_at DESC")]
    try:
        lines = Path(ids_file).read_text().split()
        return list(dict.fromkeys(int(x) for x in lines))
    except (OSError, ValueError) as e:
        raise EngineError(f"Could not read the list of images: {e}") from e
