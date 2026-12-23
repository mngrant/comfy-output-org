"""Copy the library to another folder and prove that the copy is complete. The original is only read.

With `encryption.json` in the new folder the copy is encrypted. That is also how a library is encrypted in the first place.

The app decides when to switch to the copy; see "Moving the library" in docs/CONTRACT.md.
"""
from __future__ import annotations

import errno
import hashlib
import os
import shutil
from pathlib import Path

from sqlcipher3 import dbapi2 as sqlite3

from . import db, sealed
from .common import EngineError, emit, keys, library
from .indexer import sha256_file

NOT_THE_SAME = "The copy doesn't match the library, so it won't be used. The library is unchanged. Try again, and check the drive if this keeps happening."


PREVIEWS = "previews.noindex"  # made and looked after by the app; the engine only takes them along


class _Stopped(Exception):
    pass


def _photos(folder: Path) -> list[str]:
    """Names of the finished source photo copies, or previews."""
    if not folder.is_dir():
        return []
    return sorted(e.name for e in os.scandir(folder) if e.is_file(follow_symlinks=False) and not e.name.endswith(".part") and not e.name.startswith("."))


class _Files:
    """Source photo copies and previews on their way from one library to the other: under which name, and what they hold."""

    def __init__(self, to: Path):
        self.ours, self.theirs = sealed.box(), None
        if (to / sealed.INFO).exists():
            self.theirs = sealed.box(to, "new_library_key" if "new_library_key" in keys() else "library_key")
        if self.ours and not self.theirs:
            raise EngineError("An encrypted library can't be copied without encryption.")
        self.converts = bool(self.theirs and not self.ours)

    def names(self) -> dict[str, str]:
        """Every source photo copy and what it is called in the new library."""
        return {n: self.theirs.source_name(n.split(".")[0]) if self.converts else n for n in _photos(library() / "sources")}

    def preview(self, name: str) -> str:
        return self.theirs.preview_name(name.removesuffix(".heic")) if self.converts else name

    def copy(self, src: Path, dst: Path) -> None:
        if self.converts:
            self.theirs.write(dst, src.read_bytes())
        else:
            shutil.copyfile(src, dst)

    def match(self, src: Path, dst: Path) -> bool:
        """What the copy holds once it is opened, against the original."""
        if self.converts:
            return sha256_file(src) == sealed.digest(self.theirs.read(dst))
        return sha256_file(src) == sha256_file(dst) and (not self.theirs or bool(self.theirs.read(dst)))


def _path_in(photos: dict[str, str], opens_at: Path, path: str | None) -> str | None:
    """Saved copies are stored with their full path, so that has to follow the library."""
    if path and os.path.basename(path) in photos and os.path.basename(os.path.dirname(path)) == "sources":
        return str(opens_at / "sources" / photos[os.path.basename(path)])
    return path


def _point_to(conn, photos: dict[str, str], opens_at: Path) -> None:
    rows = conn.execute("SELECT id, resolved_path FROM image_sources WHERE resolved_path IS NOT NULL").fetchall()
    conn.executemany("UPDATE image_sources SET resolved_path=? WHERE id=?",
                     [(new, i) for i, old in rows if (new := _path_in(photos, opens_at, old)) != old])


def settle(conn) -> None:
    """The library's folder may have had another path when it was last open."""
    here = library()
    if photos := _photos(here / "sources"):
        _point_to(conn, {n: n for n in photos}, here)


def copy(conn, to: Path, opens_at: Path, stopped=lambda: False) -> dict | None:
    """Copy into `to`, then compare. The app keeps others from saving meanwhile; without it, a change shows up as a difference."""
    files = _Files(to)
    file, photos = to / "library.sqlite", files.names()
    previews = [n for n in _photos(library() / PREVIEWS) if n.endswith(sealed.ENDING if files.ours else ".heic")]
    if file.exists() or (to / "sources").exists():
        raise EngineError("There is already a library in that place. Choose another.")
    total = len(photos) + len(previews) + 1
    emit("start", command="copy-library", total=total)

    def step(*_):
        if stopped():
            raise _Stopped

    try:
        step()
        if files.theirs:
            _export(conn, file, files.theirs)
        out = db.open_file(file, files.theirs)
        try:
            if not files.theirs:
                conn.backup(out, pages=1000, progress=step)
            with db.transaction(out):
                _point_to(out, photos, opens_at)
            out.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        finally:
            out.close()
        emit("progress", done=1, total=total)
        (to / "sources").mkdir()
        for n, (name, new) in enumerate(photos.items(), 2):
            step()
            dst = to / "sources" / new
            files.copy(library() / "sources" / name, dst)
            with open(dst, "rb") as f:
                os.fsync(f.fileno())
            emit("progress", done=n, total=total)
        if previews:
            (to / PREVIEWS).mkdir(mode=0o700)
        for n, name in enumerate(previews, len(photos) + 2):
            step()
            # The app can make these again, so one that can't be read is left behind instead of stopping the move.
            try:
                data = (library() / PREVIEWS / name).read_bytes()
            except OSError:
                continue
            if files.converts:
                files.theirs.write(to / PREVIEWS / files.preview(name), data)
            else:
                (to / PREVIEWS / name).write_bytes(data)
            if n % 50 == 0 or n == total:
                emit("progress", done=n, total=total)
        return _compare(conn, to, opens_at, step, files)
    except _Stopped:
        emit("cancelled", done=0)
        return None
    except sealed.Damaged as e:
        raise EngineError(NOT_THE_SAME) from e
    except OSError as e:
        if e.errno in (errno.ENOSPC, errno.EDQUOT):
            raise EngineError("There isn't enough space for the copy. The library is unchanged. Free some space or choose another drive.") from e
        raise EngineError(f"The library couldn't be copied: {e.strerror}. The library is unchanged.") from e
    except sqlite3.Error as e:
        busy = "locked" in str(e)
        raise EngineError("Something else is using the library. Wait for it to finish, then try again." if busy else
                          "The library couldn't be copied. It is unchanged. Check that both drives are connected and have space, then try again.") from e


def check(conn, to: Path, opens_at: Path, stopped=lambda: False) -> dict | None:
    """Compare again, after the app has closed and reopened the copy: this reads what is really on the drive."""
    def step():
        if stopped():
            raise _Stopped

    try:
        return _compare(conn, to, opens_at, step, _Files(to))
    except _Stopped:
        emit("cancelled", done=0)
        return None
    except (OSError, sqlite3.Error) as e:
        raise EngineError(NOT_THE_SAME) from e


def _export(conn, file: Path, box: sealed.Box) -> None:
    """SQLite's own backup can't change the encryption. This copies every table and index, row by row."""
    conn.execute(f"PRAGMA cipher_default_compatibility={db.CIPHER}")
    conn.execute("ATTACH DATABASE ? AS copy KEY ?", (str(file), box.database))
    try:
        conn.execute("SELECT sqlcipher_export('copy')")
        conn.execute(f"PRAGMA copy.user_version={conn.execute('PRAGMA main.user_version').fetchone()[0]}")
    finally:
        conn.execute("DETACH DATABASE copy")


def _compare(conn, to: Path, opens_at: Path, step, files: _Files) -> dict:
    here, there, photos = library() / "sources", to / "sources", files.names()
    if not (to / "library.sqlite").exists():
        raise EngineError(NOT_THE_SAME)
    copied = db.open_file(to / "library.sqlite", files.theirs)
    try:
        if [r[0] for r in copied.execute("PRAGMA integrity_check")] != ["ok"]:
            raise EngineError(NOT_THE_SAME)
        shape = "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"
        if [tuple(r) for r in conn.execute(shape)] != [tuple(r) for r in copied.execute(shape)] or \
                conn.execute("PRAGMA user_version").fetchone()[0] != copied.execute("PRAGMA user_version").fetchone()[0]:
            raise EngineError(NOT_THE_SAME)
        counts = {}
        for (table,) in conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").fetchall():
            step()
            ours, theirs = _contents(conn, table, photos, opens_at), _contents(copied, table, {n: n for n in photos.values()}, opens_at)
            if ours != theirs:
                raise EngineError(NOT_THE_SAME)
            counts[table] = ours[0]
    finally:
        copied.close()
    if sorted(set(photos.values())) != _photos(there):
        raise EngineError(NOT_THE_SAME)
    for name, new in photos.items():
        step()
        if not files.match(here / name, there / new):
            raise EngineError(NOT_THE_SAME)
    return {"images": counts["images"], "reviews": counts["reviews"], "source_photos": len(photos), "rows": sum(counts.values())}


def _contents(conn, table: str, photos: dict[str, str], opens_at: Path) -> tuple[int, str]:
    """(rows, fingerprint of every value). The path of a source photo copy counts as where it will be."""
    n, digest = 0, hashlib.sha256()
    for row in conn.execute(f'SELECT * FROM "{table}" ORDER BY rowid'):
        values = dict(zip(row.keys(), row))
        if table == "image_sources":
            values["resolved_path"] = _path_in(photos, opens_at, values["resolved_path"])
        digest.update(repr(values).encode("utf-8", "surrogatepass"))
        n += 1
    return n, digest.hexdigest()
