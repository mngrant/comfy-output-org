"""Scan folders, read embedded workflows, and keep the library in step with the disk. Never changes an image file."""
from __future__ import annotations

import hashlib
import os
import shutil
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from sqlcipher3 import dbapi2 as sqlite3

from . import db, grouping, sealed, versions, workflow
from .common import EngineError, emit, is_dataless, library

IMAGE_EXTS = {"png", "jpg", "jpeg", "webp"}
IMAGE_COLUMNS = ("root_id path filename folder ext size_bytes width height mtime created_at sha256 status has_workflow is_composite "
                 "positive_prompt negative_prompt model_name model_family seed steps cfg sampler scheduler has_likeness_transfer "
                 "likeness_method workflow_sig indexed_at").split()


def sha256_file(path: str | Path) -> str:
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def _born(st: os.stat_result) -> float:
    """When the image was made. Copying a file resets its creation date but keeps the modified date, so take the earlier."""
    return min(getattr(st, "st_birthtime", 0) or st.st_mtime, st.st_mtime)


# Folders macOS shows as one file. Their insides belong to other apps.
PACKAGES = (".photoslibrary", ".photolibrary", ".aplibrary", ".migratedphotolibrary", ".lrdata", ".imovielibrary", ".fcpbundle", ".app", ".bundle")


def _walk(root: str):
    def fail(e: OSError):
        emit("warning", message=f"Could not open this folder: {e.strerror}", path=e.filename)

    for base, dirs, files in os.walk(root, onerror=fail):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and not d.lower().endswith(PACKAGES))
        for f in files:
            if not f.startswith(".") and f.rpartition(".")[2].lower() in IMAGE_EXTS:
                yield os.path.join(base, f)


def _within(path: str, folder: str) -> bool:
    return path == folder or path.startswith(folder.rstrip("/") + "/")


def ensure_root(conn, folder: str) -> tuple[int, str]:
    """Return (root id, folder to scan). Folders inside a known root reuse it; a parent absorbs known roots."""
    roots = conn.execute("SELECT id, path FROM roots").fetchall()
    for r in roots:
        if _within(folder, r["path"]):
            return r["id"], folder
    with db.transaction(conn):
        rid = conn.execute("INSERT INTO roots(path, added_at) VALUES (?,?)", (folder, time.time())).lastrowid
        for r in roots:
            if _within(r["path"], folder):
                conn.execute("UPDATE images SET root_id=? WHERE root_id=?", (rid, r["id"]))
                conn.execute("DELETE FROM roots WHERE id=?", (r["id"],))
    return rid, folder


def _read(path: str, include_cloud: bool) -> dict:
    """Everything about one file. Runs in worker threads, so no database access here."""
    st = os.stat(path)
    rec: dict = {"path": path, "filename": os.path.basename(path), "folder": os.path.dirname(path),
                 "ext": path.rpartition(".")[2].lower(), "size_bytes": st.st_size, "mtime": st.st_mtime, "created_at": _born(st)}
    if is_dataless(st) and not include_cloud:
        return {**rec, "status": "cloud_only"}
    rec.update(status="present", sha256=sha256_file(path))
    try:
        meta = workflow.read_embedded(Path(path))
        rec.update(width=meta["width"], height=meta["height"], has_workflow=int(bool(meta["prompt"] or meta["workflow"])))
        rec["parsed"] = workflow.parse(meta["prompt"], rec["filename"])
        rec["look"] = versions.of_file(path, meta["prompt"], read=True)  # while it is here: a copy from iCloud may not stay
    except Exception as e:  # a damaged file must not stop the scan
        rec["problem"] = f"Could not read this image's details: {type(e).__name__}"
        rec["parsed"] = workflow.parse(None, rec["filename"])
        rec["has_workflow"] = 0
    return rec


def _store(conn, rec: dict, root_id: int, existing_id: int | None) -> int:
    parsed, look = rec.pop("parsed", None), rec.pop("look", None)
    values = {**(parsed or {}), **rec, "root_id": root_id, "indexed_at": time.time()}
    cols = [c for c in IMAGE_COLUMNS if c in values]
    args = [values[c] for c in cols]
    if existing_id:
        conn.execute(f"UPDATE images SET {', '.join(c + '=?' for c in cols)} WHERE id=?", (*args, existing_id))
        iid = existing_id
    else:
        iid = conn.execute(f"INSERT INTO images({','.join(cols)}) VALUES ({','.join('?' * len(cols))})", args).lastrowid
    if look:
        versions.save(conn, iid, rec["mtime"], look)
    if parsed is not None:
        conn.execute("DELETE FROM image_models WHERE image_id=?", (iid,))
        conn.execute("DELETE FROM image_sources WHERE image_id=?", (iid,))
        conn.executemany("INSERT INTO image_models VALUES (?,?,?,?)", [(iid, m["kind"], m["name"], m["strength"]) for m in parsed["models"]])
        conn.executemany("INSERT INTO image_sources(image_id,node_id,node_title,role,filename,match_status) VALUES (?,?,?,?,?,'missing')",
                         [(iid, s["node_id"], s["node_title"], s["role"], s["filename"]) for s in parsed["sources"]])
    return iid


def index(conn, paths: list[str], source_dirs: list[str], include_cloud: bool, stopped) -> dict | None:
    folders = []
    for p in paths:
        real = os.path.realpath(os.path.expanduser(p))
        if not os.path.isdir(real):
            raise EngineError(f"This folder is not available: {p}. If it is on an external drive, connect it and try again.")
        try:
            os.scandir(real).close()
        except PermissionError as e:
            raise EngineError(f"macOS is blocking access to {p}. Allow it in System Settings > Privacy & Security > Files and Folders.") from e
        folders.append(real)
    for d in source_dirs:
        real = os.path.realpath(os.path.expanduser(d))
        if os.path.isdir(real):
            conn.execute("INSERT OR IGNORE INTO source_dirs(path) VALUES (?)", (real,))
        else:
            emit("warning", message="This source photo folder is not available", path=d)

    counts = dict.fromkeys(("added", "updated", "unchanged", "moved", "missing", "cloud_only"), 0)
    targets: dict[str, int] = {}
    for f in folders:
        rid, scan = ensure_root(conn, f)
        for path in _walk(scan):
            targets[path] = rid
    emit("start", command="index", total=len(targets))

    known = {r["path"]: r for r in conn.execute("SELECT id, path, mtime, size_bytes, status, sha256 FROM images")}
    todo = []
    for path in targets:
        old = known.get(path)
        if old and old["sha256"]:
            try:
                st = os.stat(path)
            except OSError:
                continue
            if (st.st_mtime, st.st_size) == (old["mtime"], old["size_bytes"]):
                status = "cloud_only" if is_dataless(st) else "present"
                if status != old["status"]:
                    conn.execute("UPDATE images SET status=? WHERE id=?", (status, old["id"]))
                counts["cloud_only" if status == "cloud_only" else "unchanged"] += 1
                continue
        todo.append(path)

    done = len(targets) - len(todo)
    with ThreadPoolExecutor(max_workers=8) as pool:
        for start in range(0, len(todo), 64):
            if stopped():
                emit("cancelled", done=done)
                return None
            batch = todo[start:start + 64]
            futures = [(p, pool.submit(_read, p, include_cloud)) for p in batch]
            results = []
            for p, fut in futures:
                try:
                    results.append(fut.result())
                except OSError as e:
                    emit("warning", message=f"Could not read this file: {e.strerror}", path=p)
            with db.transaction(conn):
                for rec in results:
                    if problem := rec.pop("problem", None):
                        emit("warning", message=problem, path=rec["path"])
                    old = known.get(rec["path"])
                    old_id = old["id"] if old else None
                    if not old_id and rec.get("sha256"):  # moved in Finder: keep grades and reviews
                        for r in conn.execute("SELECT id, path FROM images WHERE sha256=?", (rec["sha256"],)):
                            if r["path"] not in targets and not os.path.exists(r["path"]):
                                old_id = r["id"]
                                counts["moved"] += 1
                                break
                    if rec["status"] == "cloud_only":
                        counts["cloud_only"] += 1
                    elif old:
                        counts["updated"] += 1
                    elif not old_id:
                        counts["added"] += 1
                    path = rec["path"]
                    conn.execute("SAVEPOINT one_image")
                    try:
                        if old and old["sha256"] and rec.get("sha256") and old["sha256"] != rec["sha256"]:
                            conn.execute("DELETE FROM analyses WHERE image_id=?", (old_id,))  # new pixels, old grade is wrong
                            conn.execute("DELETE FROM issues WHERE image_id=?", (old_id,))
                        _store(conn, rec, targets[path], old_id)
                    except (sqlite3.DataError, sqlite3.IntegrityError, sqlite3.InterfaceError, OverflowError, ValueError) as e:
                        # One odd file must not stop the rest of the folder.
                        conn.execute("ROLLBACK TO one_image")
                        emit("warning", message=f"This image's details could not be saved: {type(e).__name__}", path=path)
                    conn.execute("RELEASE one_image")
            done += len(batch)
            emit("progress", done=done, total=len(targets), path=batch[-1])

    with db.transaction(conn):
        for r in conn.execute("SELECT id, path, status FROM images WHERE status IN ('present','cloud_only')").fetchall():
            if r["path"] not in targets and any(_within(r["path"], f) for f in folders) and not os.path.exists(r["path"]):
                conn.execute("UPDATE images SET status='missing' WHERE id=?", (r["id"],))
                counts["missing"] += 1
        for f in folders:
            conn.execute("UPDATE roots SET last_indexed_at=? WHERE path=?", (time.time(), f))
    resolve_sources(conn, db.settings(conn).get("keep_source_copies") == "1", stopped)
    regroup(conn)
    if found := versions.update(conn, stopped):
        counts["versions"] = found["sets"]
    return counts


def is_away(path: str) -> bool:
    """Whether only iCloud has the contents of this file."""
    try:
        return is_dataless(os.stat(path))
    except OSError:
        return False


def arrived(conn, ids: list[int], trouble=lambda e: None) -> list[int]:
    """Those of these images that were only in iCloud and are on this Mac now. Reads what is new about them, so they can be
    analyzed. Grouping has to look at the whole library, so that waits for the next `index`. An image is never held back by
    a problem with its details: `trouble` hears about that."""
    here = []
    for iid in ids:
        old = conn.execute("SELECT id, path, root_id, mtime, size_bytes, sha256 FROM images WHERE id=? AND status='cloud_only'", (iid,)).fetchone()
        try:
            if not old or is_dataless(st := os.stat(old["path"])):
                continue
            if not (old["sha256"] and (st.st_mtime, st.st_size) == (old["mtime"], old["size_bytes"])):
                rec = _read(old["path"], False)
                if rec["status"] != "present":
                    continue  # gone again
                rec.pop("problem", None)
                rec["status"] = "cloud_only"  # until its sources are known too
                with db.transaction(conn):
                    if old["sha256"] and old["sha256"] != rec["sha256"]:
                        conn.execute("DELETE FROM analyses WHERE image_id=?", (iid,))  # new pixels, old grade is wrong
                        conn.execute("DELETE FROM issues WHERE image_id=?", (iid,))
                    _store(conn, rec, old["root_id"], iid)
        except OSError:
            continue
        except sqlite3.OperationalError:
            raise  # the library is busy
        except Exception as e:  # noqa: BLE001 - its details are odd, but it can still be looked at
            trouble(e)
        here.append(iid)
    if here:
        from . import sheets  # it needs the looks, which come from versions.py
        try:
            for step in (lambda: versions.take_arrived(conn, here), lambda: sheets.recheck(conn, here), lambda: [sheets.link(conn, iid) for iid in here],
                         lambda: resolve_sources(conn, db.settings(conn).get("keep_source_copies") == "1", only=set(here))):
                try:
                    step()
                except Exception as e:  # noqa: BLE001 - an image without its versions or sources can still be graded
                    trouble(e)
        finally:
            with db.transaction(conn):
                conn.executemany("UPDATE images SET status='present' WHERE id=?", [(iid,) for iid in here])
    return here


def returned(conn, ids: list[int]) -> list[int]:
    """Those of these images whose copy on this Mac was removed again. The library then says so right away."""
    gone = []
    for iid in ids:
        r = conn.execute("SELECT path FROM images WHERE id=? AND status='present'", (iid,)).fetchone()
        try:
            if r and is_dataless(os.stat(r["path"])):
                gone.append(iid)
        except OSError:
            pass  # moved or deleted, which the next `index` finds out
    if gone:
        with db.transaction(conn):
            conn.executemany("UPDATE images SET status='cloud_only' WHERE id=?", [(iid,) for iid in gone])
    return gone


# ---------- source photos ----------

def _vault(path: str, sha: str) -> str:
    box = sealed.box()
    dst = library() / "sources" / (box.source_name(sha) if box else f"{sha}{Path(path).suffix.lower()}")
    if not dst.exists():
        dst.parent.mkdir(parents=True, exist_ok=True)
        if box:
            box.write(dst, Path(path).read_bytes())
            return str(dst)
        tmp = dst.with_suffix(dst.suffix + ".part")
        shutil.copyfile(path, tmp)
        os.replace(tmp, dst)
    return str(dst)


class _Fingerprints:
    """SHA-256 of source photos, remembered until the file changes."""

    def __init__(self, conn):
        self.conn = conn
        self.known = {r["path"]: (r["size_bytes"], r["mtime"], r["sha256"]) for r in conn.execute("SELECT * FROM source_files")}
        self.new: dict[str, tuple] = {}

    def seen(self, path: str, st: os.stat_result) -> str | None:
        old = self.known.get(path)
        return old[2] if old and old[:2] == (st.st_size, st.st_mtime) else None

    def of(self, path: str, st: os.stat_result) -> str:
        if sha := self.seen(path, st):
            return sha
        sha = sha256_file(path)
        self.known[path] = self.new[path] = (st.st_size, st.st_mtime, sha)
        if len(self.new) >= 200:
            self.save()
        return sha

    def save(self) -> None:
        if self.new:
            with db.transaction(self.conn):
                self.conn.executemany("INSERT OR REPLACE INTO source_files(path,size_bytes,mtime,sha256) VALUES (?,?,?,?)",
                                      [(p, *v) for p, v in self.new.items()])
            self.new = {}


def _find_by_content(conn, wanted: set[str], prints: _Fingerprints, stopped, quiet: bool = False) -> dict[str, str]:
    """fingerprint -> path. Reads each source photo on this Mac once, and downloads nothing."""
    found: dict[str, str] = {}
    if not wanted:
        return found
    unread = []
    for d in conn.execute("SELECT path FROM source_dirs").fetchall():
        for p in _walk(d["path"]):
            try:
                st = os.stat(p)
            except OSError:
                continue
            if is_dataless(st):
                continue
            if sha := prints.seen(p, st):
                if sha in wanted:
                    found.setdefault(sha, p)
            else:
                unread.append((p, st))
    told = time.monotonic()
    for n, (p, st) in enumerate(unread):
        if stopped() or len(found) == len(wanted):
            break
        if not quiet and time.monotonic() - told > 0.5:
            told = time.monotonic()
            emit("progress", done=n, total=len(unread), path=p)
        try:
            sha = prints.of(p, st)
        except OSError:
            continue
        if sha in wanted:
            found.setdefault(sha, p)
    for sha in wanted - found.keys():  # an earlier output used as a source, even if it was renamed
        for r in conn.execute("SELECT path FROM images WHERE sha256=? AND status='present'", (sha,)):
            if os.path.exists(r["path"]):
                found[sha] = r["path"]
    return found


def resolve_sources(conn, keep_copies: bool, stopped=lambda: False, only: set[int] | None = None) -> None:
    """Match workflow source filenames to files. A match must be certain; anything else is marked, not guessed. With `only`,
    just the sources of these images are looked for, without reporting progress."""
    pending = conn.execute("""SELECT s.id, s.image_id, s.filename, s.resolved_path, s.match_status, i.path AS image_path, i.created_at
                              FROM image_sources s JOIN images i ON i.id = s.image_id""").fetchall()
    pending = [r for r in pending if (only is None or r["image_id"] in only) and not (r["match_status"] == "found" and r["resolved_path"] and os.path.exists(r["resolved_path"]))]
    if not pending:
        return
    wanted = {grouping.bare_filename(r["filename"]).lower() for r in pending}
    in_dirs: dict[str, list[str]] = {}
    for d in conn.execute("SELECT path FROM source_dirs"):
        for p in _walk(d["path"]):
            if (n := os.path.basename(p).lower()) in wanted:
                in_dirs.setdefault(n, []).append(p)
    in_library: dict[str, list[str]] = {}
    for r in conn.execute("SELECT path, filename FROM images WHERE status IN ('present','cloud_only')"):
        if (n := r["filename"].lower()) in wanted:
            in_library.setdefault(n, []).append(r["path"])
    kept: dict[str, set[tuple[str, str]]] = {}
    for r in conn.execute("SELECT filename, resolved_path, sha256 FROM image_sources WHERE match_status='found' AND sha256 IS NOT NULL"):
        if r["resolved_path"] and os.path.exists(r["resolved_path"]):
            kept.setdefault(grouping.bare_filename(r["filename"]).lower(), set()).add((r["resolved_path"], r["sha256"]))
    prints = _Fingerprints(conn)
    by_content = _find_by_content(conn, {c for r in pending if (c := grouping.content_name(r["filename"]))}, prints, stopped, only is not None)

    def look(cands: list[str], generic: bool, made: float) -> tuple[str, str | None, str | None]:
        cloud, found = False, {}
        for p in cands:
            try:
                st = os.stat(p)
            except OSError:
                continue
            if is_dataless(st):
                cloud = True
                continue
            if generic and _born(st) > made + 60:
                return "ambiguous", None, None  # e.g. image.png was replaced after this output was made
            try:
                found[prints.of(p, st)] = p
            except OSError:
                continue
        if len(found) > 1 or (found and cloud):
            return "ambiguous", None, None
        if found:
            sha, p = next(iter(found.items()))
            return "found", p, sha
        return ("cloud_only" if cloud else "missing"), None, None

    matches = []
    try:
        for r in pending:
            name = grouping.bare_filename(r["filename"]).lower()
            sub = r["filename"].split(" [")[0].replace("\\", "/").lower()
            generic = grouping.is_generic(name)
            tiers = [in_dirs.get(name, []), [p for p in in_library.get(name, []) if p != r["image_path"]]]
            if r["filename"].rstrip().endswith("[output]"):
                tiers.reverse()
            status, path, sha = "missing", None, None
            if (content := grouping.content_name(name)) in by_content:
                status, path, sha, tiers = "found", by_content[content], content, []
            for tier in tiers:
                exact = [p for p in tier if "/" in sub and p.lower().endswith("/" + sub)]
                s, path, sha = look(exact or tier, generic, r["created_at"])
                if s != "missing":
                    status = s
                    break
            if status == "missing" and not generic and len({k[1] for k in kept.get(name, ())}) == 1:
                path, sha = next(iter(kept[name]))
                status = "found"
            if status == "found" and keep_copies and path and not _within(path, str(library() / "sources")):
                try:
                    path = _vault(path, sha)
                except OSError as e:
                    emit("warning", message=f"Could not keep a copy of this source photo: {e.strerror}", path=path)
            matches.append((status, path, sha, r["id"]))
    finally:
        prints.save()
    with db.transaction(conn):
        conn.executemany("UPDATE image_sources SET match_status=?, resolved_path=?, sha256=? WHERE id=?", matches)


def regroup(conn) -> None:
    rows = conn.execute("SELECT id, positive_prompt FROM images").fetchall()
    groups = grouping.cluster([(r["id"], r["positive_prompt"]) for r in rows if (r["positive_prompt"] or "").strip()])
    sources: dict[int, list[dict]] = {}
    names = {r["sha256"]: os.path.basename(r["path"]) for r in conn.execute("SELECT path, sha256 FROM source_files")}
    for s in conn.execute("SELECT image_id, role, filename, sha256 FROM image_sources"):
        # A name made of the file's contents says nothing, so use what the photo is really called.
        original = names.get(s["sha256"]) if grouping.content_name(s["filename"]) else None
        sources.setdefault(s["image_id"], []).append({**dict(s), "original": original})
    updates, spelling = [], {}
    for r in rows:
        gid, label = groups.get(r["id"], (None, None))
        src = sources.get(r["id"], [])
        subject = grouping.subject_from_sources(src) or grouping.named_subject(r["positive_prompt"] or "") or label
        if subject:
            subject = spelling.setdefault(subject.lower(), subject)
        updates.append((gid, label, *grouping.sources_key(src), subject, r["id"]))
    with db.transaction(conn):
        conn.executemany("UPDATE images SET prompt_group=?, prompt_label=?, source_key=?, source_label=?, subject=COALESCE(?, subject) WHERE id=?", updates)
