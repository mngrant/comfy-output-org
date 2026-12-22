"""Planned moves, Trash, and undo. Nothing here overwrites a file or deletes one permanently."""
from __future__ import annotations

import ctypes
import errno
import json
import os
import re
import shutil
import tempfile
import time
from datetime import datetime
from pathlib import Path

from . import db, grouping, indexer, sidecar
from .common import EngineError, emit, is_dataless
from .indexer import _within, sha256_file
from .workflow import clean_model_name

TOKENS = ("subject", "model", "family", "date", "month", "source", "prompt", "lora", "grade", "verdict", "decision", "workflow")
_libc = ctypes.CDLL(None, use_errno=True)
RENAME_EXCL = 0x4
AHEAD = 8  # iCloud downloads started before they are needed
_PATIENCE = 180.0
_PAUSE = 0.2


def move_no_overwrite(src: str, dst: str) -> None:
    """Rename that fails if the destination exists; copies and verifies when crossing volumes."""
    if _libc.renamex_np(os.fsencode(src), os.fsencode(dst), RENAME_EXCL) == 0:
        return
    code = ctypes.get_errno()
    if code not in (errno.EXDEV, errno.ENOTSUP):
        raise OSError(code, os.strerror(code), src)
    if os.path.lexists(dst):
        raise FileExistsError(errno.EEXIST, "A file with this name already exists", dst)
    if code == errno.ENOTSUP and os.stat(src).st_dev == os.stat(os.path.dirname(dst)).st_dev:
        os.rename(src, dst)
        return
    fd, tmp = tempfile.mkstemp(prefix=".imageorg-", suffix=".part", dir=os.path.dirname(dst))
    os.close(fd)
    try:
        shutil.copy2(src, tmp)
        if sha256_file(tmp) != sha256_file(src):
            raise OSError(errno.EIO, "The copy did not match the original", src)
        os.rename(tmp, dst)
        os.unlink(src)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


# ---------- files that are only in iCloud ----------

class _Stopped(Exception):
    pass


class _Stalled(OSError):
    pass


def _cloud_area(path: str) -> str | None:
    """The iCloud folder a path belongs to. Moves inside one need no download."""
    if m := re.match(r".*?/Library/Mobile Documents/[^/]+", path):
        return m[0]
    home = os.path.expanduser("~")
    return next((d for d in (f"{home}/Desktop", f"{home}/Documents") if _within(path, d)), None)


def _must_arrive(src: str, dst: str) -> bool:
    """A placeholder moved out of iCloud would lose its contents, so those come first."""
    area = _cloud_area(src)
    return is_dataless(os.stat(src)) and (area is None or area != _cloud_area(dst))


def _start_download(path: str) -> str | None:
    """Ask iCloud for the contents. Returns what is wrong, if anything."""
    from Foundation import NSURL, NSFileManager

    ok, err = NSFileManager.defaultManager().startDownloadingUbiquitousItemAtURL_error_(NSURL.fileURLWithPath_(path), None)
    return None if ok else str(err.localizedDescription()) if err else "iCloud did not accept the download"


def _download_problem(path: str) -> str | None:
    from Foundation import NSURL, NSURLUbiquitousItemDownloadingErrorKey

    ok, value, _ = NSURL.fileURLWithPath_(path).getResourceValue_forKey_error_(None, NSURLUbiquitousItemDownloadingErrorKey, None)
    return str(value.localizedDescription()) if ok and value else None


def _bring_down(src: str, dst: str, stopped=lambda: False) -> None:
    """Wait until everything in `src` is on this Mac, if the move needs that."""
    if _must_arrive(src, dst):
        _download(src, stopped)


def _download(src: str, stopped=lambda: False) -> None:
    if not is_dataless(os.stat(src)):
        return
    if problem := _start_download(src):
        raise OSError(errno.EIO, f"iCloud could not download it: {problem}", src)
    began = time.monotonic()
    while is_dataless(os.stat(src)):
        if stopped():
            raise _Stopped
        if problem := _download_problem(src):
            raise OSError(errno.EIO, f"iCloud could not download it: {problem}", src)
        if time.monotonic() - began > _PATIENCE:
            raise _Stalled(errno.ETIMEDOUT, "iCloud stopped responding. Check your connection, then try again.", src)
        time.sleep(_PAUSE)


def trash_file(path: str) -> str:
    """Move to the macOS Trash and return the new path."""
    from Foundation import NSURL, NSFileManager

    ok, url, err = NSFileManager.defaultManager().trashItemAtURL_resultingItemURL_error_(NSURL.fileURLWithPath_(path), None, None)
    if not ok:
        raise OSError(errno.EPERM, str(err.localizedDescription()) if err else "macOS could not move this to the Trash", path)
    return str(url.path()) if url else ""


# ---------- plan ----------

def _safe(value: str) -> str:
    v = re.sub(r"[\x00-\x1f/\\:*?\"<>|]+", " ", value)
    v = re.sub(r"\s+", " ", v).strip(" .")
    return v.encode()[:120].decode("utf-8", "ignore").strip(" .") or "Unnamed"


def _values(conn, r) -> dict[str, str]:
    made = datetime.fromtimestamp(r["created_at"])
    loras = [clean_model_name(m["name"]) for m in conn.execute("SELECT name FROM image_models WHERE image_id=? AND kind='lora' ORDER BY rowid", (r["id"],))]
    return {
        "subject": r["subject_override"] or r["subject"] or "Unknown subject", "model": r["model_name"] or "Unknown model",
        "family": r["model_family"] or "Unknown family", "date": f"{made:%Y-%m-%d}", "month": f"{made:%Y-%m}",
        "source": r["source_label"] or "No source image", "prompt": r["prompt_label"] or "Unknown prompt",
        "lora": " + ".join(loras[:3]) or "No LoRA", "grade": f"Grade {r['letter']}" if r["letter"] else "Not graded",
        "verdict": {"pass": "Pass", "review": "Needs a look", "fail": "Fail"}.get(r["verdict"], "Not graded"),
        "decision": {"keep": "Keep", "reject": "Reject"}.get(r["decision"], "Not reviewed"), "workflow": r["workflow_sig"] or "Unknown workflow",
    }


def check_template(template: str) -> list[str]:
    parts = [p.strip() for p in template.strip().strip("/").split("/") if p.strip()]
    if not parts:
        raise EngineError("Choose at least one folder level.")
    for t in re.findall(r"\{([^}]*)\}", template):
        if t not in TOKENS:
            raise EngineError(f"“{t}” is not a folder option. Use: {', '.join(TOKENS)}.")
    if any(p in (".", "..") or p.startswith(".") for p in parts):
        raise EngineError("Folder names cannot start with a period.")
    return parts


def _content_key(r) -> str | None:
    """A fingerprint of the contents: the one worked out here, or the one Comfy Cloud put in the name."""
    if r["sha256"]:
        return r["sha256"]
    stem, ext = os.path.splitext(r["filename"])
    return grouping.content_name(re.sub(r"( copy)?( \d+| ?\(\d+\))?$", "", stem) + ext)


def _caption(path: str) -> str:
    return os.path.splitext(path)[0] + ".txt"


def find_copies(conn, dest: str, ids: list[int]) -> list[dict]:
    """Extra copies among the chosen images. One of each stays: a copy that is already in the destination, or else
    the one with the most work in it (kept, reviewed, captioned, graded), then the oldest."""
    chosen, groups = set(ids), {}
    sources = [r["path"] for r in conn.execute("SELECT path FROM source_dirs")]
    for r in conn.execute("""SELECT i.id, i.path, i.filename, i.sha256, i.status, i.created_at, i.size_bytes, a.grade, v.image_id AS reviewed, v.decision
                             FROM images i LEFT JOIN analyses a ON a.image_id=i.id LEFT JOIN reviews v ON v.image_id=i.id
                             WHERE i.status IN ('present','cloud_only')"""):
        if (r["id"] in chosen or _within(r["path"], dest)) and not any(_within(r["path"], s) for s in sources) and (key := _content_key(r)):
            groups.setdefault((key, r["size_bytes"]), []).append(r)

    def rank(r) -> tuple:
        return (r["id"] in chosen, {"keep": 0, "reject": 2}.get(r["decision"], 1), r["reviewed"] is None, not os.path.exists(_caption(r["path"])),
                r["grade"] is None, not _within(r["path"], dest), r["status"] != "present", r["created_at"], r["id"])

    out = []
    for group in groups.values():
        if len(group) > 1:
            best, *rest = sorted(group, key=rank)
            out += [{"image_id": r["id"], "path": r["path"], "keep_id": best["id"], "keep": best["path"]} for r in rest if r["id"] in chosen]
    return out


def plan(conn, template: str, dest: str, ids: list[int], dedupe: bool = False) -> dict:
    parts = check_template(template)
    dest = os.path.realpath(os.path.expanduser(dest))
    if not os.path.isdir(dest):
        raise EngineError(f"The destination folder does not exist: {dest}")
    moves, unchanged, conflicts = [], 0, 0
    duplicates = find_copies(conn, dest, ids) if dedupe else []
    extra = {d["image_id"] for d in duplicates}
    taken: set[str] = set()
    listing: dict[str, set[str]] = {}
    for iid in ids:
        if iid in extra:
            continue
        r = conn.execute("""SELECT i.*, a.letter, a.verdict, v.decision, v.subject_override FROM images i
                            LEFT JOIN analyses a ON a.image_id=i.id LEFT JOIN reviews v ON v.image_id=i.id
                            WHERE i.id=? AND i.status IN ('present','cloud_only')""", (iid,)).fetchone()
        if not r:
            continue
        vals = _values(conn, r)
        folder = os.path.join(dest, *(_safe(re.sub(r"\{(\w+)\}", lambda m: vals[m[1]], p)) for p in parts))
        if os.path.normcase(r["folder"]).casefold() == folder.casefold():
            unchanged += 1
            taken.add(r["path"].casefold())
            continue
        if folder not in listing:
            listing[folder] = {n.casefold() for n in os.listdir(folder)} if os.path.isdir(folder) else set()
        stem, ext = os.path.splitext(r["filename"])
        name, n = r["filename"], 1
        while name.casefold() in listing[folder] or os.path.join(folder, name).casefold() in taken:
            n += 1
            name = f"{stem} ({n}){ext}"
        dst = os.path.join(folder, name)
        taken.add(dst.casefold())
        conflicts += n > 1
        moves.append({"image_id": iid, "src": r["path"], "dst": dst, "renamed": n > 1})
    return {"version": 1, "template": template, "dest": dest, "moves": moves, "duplicates": duplicates,
            "unchanged": unchanged, "conflicts": conflicts}


# ---------- apply / trash / undo ----------

def _companions(src: str, dst: str | None) -> list[tuple[str, str | None]]:
    """Sidecar and same-name .txt caption travel with the image."""
    out = []
    for loc in ("beside", "hidden"):
        s = sidecar.path_for(src, loc)
        if s.exists():
            out.append((str(s), str(sidecar.path_for(dst, loc)) if dst else None))
    txt = _caption(src)
    if os.path.exists(txt):
        out.append((txt, _caption(dst) if dst else None))
    return out


def _run_op(conn, batch: int, image_id: int | None, src: str, dst: str | None, action) -> tuple[str | None, str | None]:
    """Record the intent first so an interrupted run can still be undone."""
    op = conn.execute("INSERT INTO file_ops(batch_id,image_id,src,dst,state) VALUES (?,?,?,?,'pending')", (batch, image_id, src, dst)).lastrowid
    try:
        final = action()
        conn.execute("UPDATE file_ops SET state='done', dst=? WHERE id=?", (final, op))
        return final, None
    except OSError as e:
        msg = e.strerror or str(e)
        conn.execute("UPDATE file_ops SET state='failed', error=? WHERE id=?", (msg, op))
        return None, msg


def _set_path(conn, image_id: int, old: str, new: str, status: str = "present") -> None:
    if status == "present" and is_dataless(os.stat(new)):
        status = "cloud_only"
    roots = [r for r in conn.execute("SELECT id, path FROM roots") if _within(new, r["path"])]
    root = max(roots, key=lambda r: len(r["path"]))["id"] if roots else None
    conn.execute("UPDATE images SET path=?, filename=?, folder=?, status=?, root_id=COALESCE(?, root_id) WHERE id=?",
                 (new, os.path.basename(new), os.path.dirname(new), status, root, image_id))
    conn.execute("UPDATE image_sources SET resolved_path=? WHERE resolved_path=?", (new, old))


def _add_root(conn, template: str | None, dest: str) -> None:
    """Keep the moved images in the library. Fixed names at the start of the layout narrow it down, so choosing
    Pictures with the layout "Work/{date}" adds Pictures/Work and not every picture on this Mac."""
    folder = dest
    for part in check_template(template) if template else []:
        if "{" in part:
            break
        folder = os.path.join(folder, _safe(part))
    roots = [r["path"] for r in conn.execute("SELECT path FROM roots")]
    if not any(_within(folder, r) or _within(r, folder) for r in roots):
        conn.execute("INSERT INTO roots(path, added_at) VALUES (?,?)", (folder, time.time()))


def _not_a_copy(path: str, keep: str, stopped) -> str | None:
    """Why `path` must stay, or None when `keep` holds exactly the same contents."""
    if not os.path.exists(keep):
        return "the other copy is gone"
    if os.path.samefile(path, keep):
        return "both names lead to the same file"
    if os.path.exists(_caption(path)) and not os.path.exists(_caption(keep)):
        return "only this copy has a caption file"
    _download(path, stopped)
    _download(keep, stopped)
    return None if sha256_file(path) == sha256_file(keep) else "the two files are different"


def _trash_copies(conn, batch: int, duplicates: list[dict], done: int, total: int, stopped) -> tuple[int, int, bool]:
    """(trashed, failed, finished). Runs after the moves, so the copy that stays is already in its place."""
    trashed = failed = 0
    for n, d in enumerate(duplicates, 1):
        path = d["path"]
        rows = {r["id"]: r for r in conn.execute("SELECT id, path, status FROM images WHERE id IN (?,?)", (d["image_id"], d["keep_id"]))}
        extra, keep = rows.get(d["image_id"]), rows.get(d["keep_id"])
        try:
            if stopped():
                raise _Stopped
            if d["image_id"] == d["keep_id"] or not extra or not keep or extra["path"] != path or "trashed" in (extra["status"], keep["status"]):
                why = "it changed after the preview"
            else:
                why = _not_a_copy(path, keep["path"], stopped)
        except _Stopped:
            return trashed, failed, False
        except OSError as e:
            why = e.strerror or str(e)
        if not why:
            companions = _companions(path, None)
            _, why = _run_op(conn, batch, extra["id"], path, None, lambda: trash_file(path))
        if why:
            failed += 1
            emit("warning", message=f"This copy was left where it is: {why}", path=path)
        else:
            trashed += 1
            for s, _ in companions:
                _run_op(conn, batch, None, s, None, lambda s=s: trash_file(s))
            conn.execute("UPDATE images SET status='trashed' WHERE id=?", (extra["id"],))
            conn.execute("UPDATE image_sources SET resolved_path=? WHERE resolved_path=?", (keep["path"], path))
        emit("progress", done=done + n, total=total, path=path, image_id=d["image_id"])
    return trashed, failed, True


def apply(conn, plan_file: str, stopped) -> dict | None:
    try:
        p = json.loads(Path(plan_file).read_text())
        moves, dest, duplicates = p["moves"], p["dest"], p.get("duplicates") or []
    except (OSError, ValueError, KeyError, TypeError) as e:
        raise EngineError("The move plan could not be read. Preview the layout again.") from e
    total = len(moves) + len(duplicates)
    emit("start", command="apply", total=total)
    if not total:
        return {"batch_id": None, "moved": 0, "duplicates": 0, "failed": 0}
    batch = conn.execute("INSERT INTO file_batches(kind,template,dest,created_at) VALUES ('organize',?,?,?)", (p.get("template"), dest, time.time())).lastrowid
    moved = failed = asked = 0
    unread = []

    def finish() -> None:
        """Files that were only in iCloud can be read now, so fill in their workflow details."""
        for iid, path in unread:
            try:
                rec = indexer._read(path, False)
            except OSError:
                continue
            rec.pop("problem", None)
            root = conn.execute("SELECT root_id FROM images WHERE id=?", (iid,)).fetchone()[0]
            with db.transaction(conn):
                indexer._store(conn, rec, root, iid)
        if unread:
            indexer.resolve_sources(conn, db.settings(conn).get("keep_source_copies") == "1", stopped)
            indexer.regroup(conn)

    for n, m in enumerate(moves, 1):
        if stopped():
            finish()
            emit("cancelled", done=n - 1)
            return None
        asked = max(asked, n)
        while asked < min(len(moves), n + AHEAD):
            later = moves[asked]
            asked += 1
            try:
                if _must_arrive(later["src"], later["dst"]):
                    _start_download(later["src"])
            except OSError:
                pass  # reported when its turn comes
        row = conn.execute("SELECT path FROM images WHERE id=?", (m["image_id"],)).fetchone()
        src, dst = m["src"], m["dst"]
        if not row or row["path"] != src or not _within(os.path.normpath(dst), dest):
            failed += 1
            emit("warning", message="Skipped: this image changed after the preview", path=src)
            continue

        try:
            _bring_down(src, dst, stopped)
        except _Stopped:
            finish()
            emit("cancelled", done=n - 1)
            return None
        except _Stalled as e:
            failed += total - n + 1
            duplicates = []
            emit("warning", message=e.strerror, path=src)
            break
        except OSError as e:
            failed += 1
            emit("warning", message=f"Could not move this image: {e.strerror}", path=src)
            continue

        def go(s=src, d=dst):
            os.makedirs(os.path.dirname(d), exist_ok=True)
            move_no_overwrite(s, d)
            return d

        final, err = _run_op(conn, batch, m["image_id"], src, dst, go)
        if err:
            failed += 1
            emit("warning", message=f"Could not move this image: {err}", path=src)
        else:
            moved += 1
            for s, d in _companions(src, dst):
                try:
                    _bring_down(s, d, stopped)
                except (_Stopped, OSError):
                    emit("warning", message="This file is still in iCloud, so it was left where it was", path=s)
                    continue
                _run_op(conn, batch, None, s, d, lambda s=s, d=d: go(s, d))
            if moved == 1:
                _add_root(conn, p.get("template"), dest)
            _set_path(conn, m["image_id"], src, final)
            known = conn.execute("SELECT status, sha256 FROM images WHERE id=?", (m["image_id"],)).fetchone()
            if known["status"] == "present" and not known["sha256"]:
                unread.append((m["image_id"], final))
        emit("progress", done=n, total=total, path=dst, image_id=m["image_id"])
    trashed, kept, finished = _trash_copies(conn, batch, duplicates, len(moves), total, stopped)
    finish()
    if not finished:
        emit("cancelled", done=len(moves) + trashed + kept)
        return None
    return {"batch_id": batch, "moved": moved, "duplicates": trashed, "failed": failed + kept}


def trash(conn, ids: list[int], stopped) -> dict | None:
    emit("start", command="trash", total=len(ids))
    batch = conn.execute("INSERT INTO file_batches(kind,created_at) VALUES ('trash',?)", (time.time(),)).lastrowid
    done = failed = 0
    for n, iid in enumerate(ids, 1):
        if stopped():
            emit("cancelled", done=n - 1)
            return None
        row = conn.execute("SELECT path, status FROM images WHERE id=?", (iid,)).fetchone()
        if not row or row["status"] == "trashed":
            continue
        src = row["path"]
        extras = _companions(src, None)
        final, err = _run_op(conn, batch, iid, src, None, lambda: trash_file(src))
        if err:
            failed += 1
            emit("warning", message=f"Could not move this to the Trash: {err}", path=src)
        else:
            done += 1
            for s, _ in extras:
                _run_op(conn, batch, None, s, None, lambda s=s: trash_file(s))
            conn.execute("UPDATE images SET status='trashed' WHERE id=?", (iid,))
        emit("progress", done=n, total=len(ids), path=src, image_id=iid)
    return {"batch_id": batch, "trashed": done, "failed": failed}


def undo(conn, batch_id: int | None) -> dict:
    b = conn.execute("SELECT * FROM file_batches WHERE id=?", (batch_id,)).fetchone() if batch_id else \
        conn.execute("SELECT * FROM file_batches WHERE undone_at IS NULL ORDER BY id DESC LIMIT 1").fetchone()
    if not b:
        raise EngineError("There is nothing to undo.")
    ops = conn.execute("SELECT * FROM file_ops WHERE batch_id=? AND state IN ('done','pending') ORDER BY id DESC", (b["id"],)).fetchall()
    emit("start", command="undo", total=len(ops))
    restored = failed = 0
    for n, op in enumerate(ops, 1):
        src, dst = op["src"], op["dst"]
        if op["state"] == "pending" and (os.path.exists(src) or not dst or not os.path.exists(dst)):
            conn.execute("UPDATE file_ops SET state='undone' WHERE id=?", (op["id"],))  # never happened
            continue
        try:
            _bring_down(dst, src)
            os.makedirs(os.path.dirname(src), exist_ok=True)
            move_no_overwrite(dst, src)
        except OSError as e:
            failed += 1
            hint = " Open the Trash in Finder, select it, and choose Put Back." if "/.Trash" in (dst or "") else ""
            conn.execute("UPDATE file_ops SET error=? WHERE id=?", (e.strerror, op["id"]))
            emit("warning", message=f"Could not put this back: {e.strerror}.{hint}", path=src)
            continue
        conn.execute("UPDATE file_ops SET state='undone', error=NULL WHERE id=?", (op["id"],))
        if op["image_id"]:
            restored += 1
            _set_path(conn, op["image_id"], dst, src)
        emit("progress", done=n, total=len(ops), path=src)
    if not failed:
        conn.execute("UPDATE file_batches SET undone_at=? WHERE id=?", (time.time(), b["id"]))
    return {"batch_id": b["id"], "restored": restored, "failed": failed}
