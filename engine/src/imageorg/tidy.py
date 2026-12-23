"""Move sidecars to the Trash once the library holds the same content. Anything else stays where it is and is reported."""
from __future__ import annotations

import json
import os
import stat

from . import sidecar
from .common import emit, is_dataless
from .indexer import PACKAGES
from .organize import _download, _Stalled, _Stopped, trash_file

HIDDEN = ".imageorg"
LARGEST = 20_000_000
PARTS = {"schema", "image", "generation", "sources", "grouping", "analysis", "review"}


def _is_unfinished(path: str) -> bool:
    """A sidecar left half-written by a crash. Images being moved to another disk have similar names."""
    try:
        if is_dataless(os.lstat(path)):
            return False
        with open(path, "rb") as f:
            return f.read(64).lstrip().startswith(b'{\n  "schema"')
    except OSError:
        return False


def _find(conn, stopped) -> list[str]:
    """Every sidecar in the library's folders, and any beside an image outside them. Reads nothing in iCloud."""
    found = set()
    for r in conn.execute("SELECT path FROM roots").fetchall():
        for base, dirs, files in os.walk(r["path"]):
            if stopped():
                raise _Stopped
            dirs[:] = [d for d in dirs if d == HIDDEN or not d.startswith(".") and not d.lower().endswith(PACKAGES)]
            for f in files:
                path = os.path.join(base, f)
                if f.endswith(sidecar.SUFFIX) or f.startswith(".imageorg-") and f.endswith(".part") and _is_unfinished(path):
                    found.add(path)
    for r in conn.execute("SELECT path FROM images"):
        found.update(str(p) for place in ("beside", "hidden") if os.path.lexists(p := sidecar.path_for(r["path"], place)))
    return sorted(found)


def _same_list(a, b) -> bool:
    def key(rows):
        return sorted(json.dumps(x, sort_keys=True) for x in rows)
    return key(a) == key(b)


def _covered(theirs, ours) -> bool:
    """The library has every value the sidecar has. It may have more, such as columns added since."""
    if theirs is None:
        return True
    return isinstance(ours, dict) and isinstance(theirs, dict) and all(k in ours and ours[k] == v for k, v in theirs.items())


def _difference(side: dict, ours: dict) -> str | None:
    """What the sidecar says that the library doesn't. Groups and labels are left out: they are worked out again at every refresh."""
    if set(side) - PARTS:
        return "it holds details this version doesn’t know"
    image = dict(side.get("image") or {})
    if image.get("sha256") and image["sha256"] == ours["image"]["sha256"]:
        image.pop("filename", None)  # Organize renamed it; the library keeps the earlier path for Undo
    if not _covered(image, ours["image"]):
        return "it describes a different image or version of it"
    made, known = dict(side.get("generation") or {}), dict(ours["generation"])
    if not _same_list(made.pop("loras", []), known.pop("loras")) or not _covered(made, known):
        return "its prompt or settings differ from the library"
    if not _same_list([{k: s.get(k) for k in ("filename", "role")} for s in side.get("sources") or []],
                      [{k: s[k] for k in ("filename", "role")} for s in ours["sources"]]):
        return "its source photos differ from the library"
    if side.get("analysis"):
        graded, now = dict(side["analysis"]), dict(ours["analysis"] or {})
        if not _same_list(graded.pop("issues", []), now.pop("issues", [])) or not _covered(graded, now):
            return "its grade or issues differ from the library"
    if side.get("review"):
        for part in ("notes", "rating", "decision"):
            if part in side["review"] and not _covered({part: side["review"][part]}, ours["review"]):
                return f"its {part} differ{'' if part == 'notes' else 's'} from the library"
        if not _covered(side["review"], ours["review"]):
            return "its decision, rating or notes differ from the library"
        # Without a review the subject was automatic, and those change as folders are added.
        if (side.get("grouping") or {}).get("subject") != ours["grouping"]["subject"]:
            return "its subject differs from the library"
    return None


def _why_keep(conn, path: str, stopped) -> str | None:
    """Why this file must stay, or None when it can go."""
    folder, name = os.path.split(path)
    if os.path.islink(path) or os.path.islink(folder) and os.path.basename(folder) == HIDDEN:
        return "it is a link to another place"
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode) or st.st_size > LARGEST:
        return "it isn’t a sidecar from this app"
    if is_dataless(st):
        _download(path, stopped)
    try:
        with open(path, encoding="utf-8") as f:
            side = json.load(f)
        if not isinstance(side, dict) or side.get("schema") != 1 or not isinstance(side["image"]["filename"], str):
            raise ValueError
    except (ValueError, KeyError, TypeError):
        return "it isn’t a complete sidecar from this app"
    image = name.removesuffix(sidecar.SUFFIX) if name.endswith(sidecar.SUFFIX) else side["image"]["filename"]
    where = os.path.dirname(folder) if os.path.basename(folder) == HIDDEN else folder
    row = conn.execute("SELECT id FROM images WHERE path=?", (os.path.join(where, image),)).fetchone()
    if not row:
        return "its image isn’t in the library"
    try:
        return _difference(side, json.loads(json.dumps(sidecar.build(conn, row["id"]))))
    except (AttributeError, TypeError):
        return "it isn’t a complete sidecar from this app"


def count(conn, stopped) -> dict | None:
    try:
        return {"found": len(_find(conn, stopped))}
    except _Stopped:
        emit("cancelled", done=0)
        return None


def trash_sidecars(conn, stopped) -> dict | None:
    trashed = kept = 0
    offline = False
    try:
        files = _find(conn, stopped)
        emit("start", command="trash-sidecars", total=len(files))
        for n, path in enumerate(files, 1):
            if stopped():
                raise _Stopped
            try:
                if offline and is_dataless(os.lstat(path)):
                    why = "it is only in iCloud, which isn’t responding"
                else:
                    why = _why_keep(conn, path, stopped)
                if not why:
                    trash_file(path)
            except _Stalled:
                offline, why = True, "it is only in iCloud, which isn’t responding"
            except OSError as e:
                why = e.strerror or str(e)
            if why:
                kept += 1
                emit("warning", message=f"Kept: {why}", path=path)
            else:
                trashed += 1
                folder = os.path.dirname(path)
                if os.path.basename(folder) == HIDDEN:
                    try:
                        os.rmdir(folder)  # only works when nothing is left in it
                    except OSError:
                        pass
            emit("progress", done=n, total=len(files), path=path)
    except _Stopped:
        emit("cancelled", done=trashed)
        return None
    return {"found": trashed + kept, "trashed": trashed, "kept": kept}
