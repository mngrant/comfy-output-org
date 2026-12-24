"""Find comparison sheets: one run of a workflow often saves the finished picture and a second file that shows it beside the inputs.

Both files hold the same workflow and usually share the start of their name, so the workflow says that there is a sheet but not
which file it is. The pictures do: the finished one is a part of the sheet, with a hard edge where it ends. The small looks that
versions.py keeps are enough for that, so nothing is opened, downloaded or shown to an AI model.
"""
from __future__ import annotations

import json
import os
from pathlib import Path

import cv2
import numpy as np

from . import db, versions, workflow
from .common import is_dataless

_SIDE = versions._SIDE
# On sheets made from public samples, the finished picture reached 0.96 and 0.79 or more, unrelated ones at most 0.76 and 0.62.
_MATCH, _EDGES = 0.90, 0.72
# A crop is a part of its picture too, but seldom ends at a hard edge there. This tells most of them from sheets, not all: a sheet
# reached 1.12 or more, half of the crops at most 0.9 and one in twenty over 2. So `link` also looks at the whole run.
_SEAM, _SEAM_OF_A_COLUMN, _COLUMN = 1.5, 1.1, 0.9
_SMALLEST = 20  # squares of 64; below this too little is left to compare


def _light(look: bytes) -> np.ndarray:
    return np.frombuffer(look, np.uint8)[:_SIDE * _SIDE].reshape(_SIDE, _SIDE).astype(np.float32)


def _slopes(a: np.ndarray) -> np.ndarray:
    return np.concatenate([np.diff(a, axis=0).ravel(), np.diff(a, axis=1).ravel()])


def _seam(big: np.ndarray, x: int, y: int, w: int, h: int) -> float:
    """How much more brightness jumps at the weakest inner border of this part than elsewhere beside it. 0 without an inner border."""
    found = []
    for at, a, start, end in ((x, big, y, y + h), (x + w, big, y, y + h), (y, big.T, x, x + w), (y + h, big.T, x, x + w)):
        if 3 <= at <= _SIDE - 3:
            jumps = np.abs(np.diff(a[start + 1:end - 1], axis=1)).mean(0)
            found.append(float(jumps[max(0, at - 2):at + 1].max() / (np.median(jumps) + 1)))
    return min(found, default=0.0)


def panel(sheet: bytes, sheet_aspect: float, picture: bytes, aspect: float) -> tuple[float, float, float, float] | None:
    """Where a picture is shown inside a sheet, 0 to 1 from the top left. Both are looks from versions.py."""
    if not sheet or not picture:
        return None
    big, small = _light(sheet), _light(picture)
    best, where = 0.0, None
    for h in range(_SIDE, _SMALLEST - 1, -1):
        width = h * aspect / sheet_aspect
        for w in {int(width), int(width) + 1}:
            if not _SMALLEST // 2 <= w <= _SIDE or min(w, h) > _SIDE - 4:  # the whole sheet is no part of it
                continue
            part = cv2.resize(small, (w, h), interpolation=cv2.INTER_AREA)
            if part.std() < versions._FLAT:
                continue
            _, match, _, (x, y) = cv2.minMaxLoc(cv2.matchTemplate(big, part, cv2.TM_CCOEFF_NORMED))
            if match > best:
                best, where = match, (x, y, w, h)
    if not where or best < _MATCH:
        return None
    x, y, w, h = where
    a, b = _slopes(big[y:y + h, x:x + w]), _slopes(cv2.resize(small, (w, h), interpolation=cv2.INTER_AREA))
    if float(a @ b) < _EDGES * float(np.linalg.norm(a) * np.linalg.norm(b)):
        return None
    if _seam(big, *where) < (_SEAM_OF_A_COLUMN if max(w, h) >= _COLUMN * _SIDE else _SEAM):
        return None
    return x / _SIDE, y / _SIDE, w / _SIDE, h / _SIDE


def _same_run(r) -> tuple | None:
    if r["run"]:
        return (r["run"],)
    # A look that was taken from a preview knows no run, but the library may know how the image was made.
    return (r["workflow_sig"], r["seed"], r["positive_prompt"]) if r["workflow_sig"] and r["seed"] is not None else None


def link(conn, near: int | None = None) -> int:
    """Notes which images are sheets of which others, and returns how many are new. `near`: only the run of this image."""
    if near is None:  # an image that was read again starts over
        conn.execute("""DELETE FROM image_sheets WHERE image_id IN (SELECT id FROM images WHERE is_composite IS NOT 1 OR status='trashed')
                        OR shows IN (SELECT id FROM images WHERE status='trashed')""")
    only, args = "", ()
    if near is not None:
        only = """AND (l.run=(SELECT run FROM image_looks WHERE image_id=?) OR i.workflow_sig=(SELECT workflow_sig FROM images WHERE id=?))"""
        args = (near, near)
    runs: dict[tuple, list] = {}
    for r in conn.execute(f"""SELECT i.id, i.is_composite, i.width, i.height, i.workflow_sig, i.seed, i.positive_prompt, l.run, l.aspect, s.shows
                              FROM images i JOIN image_looks l ON l.image_id=i.id LEFT JOIN image_sheets s ON s.image_id=i.id
                              WHERE i.status IN ('present','cloud_only') AND l.method=? AND l.mtime=i.mtime AND length(l.look)>0 AND l.aspect>0
                              AND i.workflow_sig IS NOT NULL {only}""", (versions.METHOD, *args)):
        if key := _same_run(r):
            runs.setdefault(key, []).append(r)
    look = lambda r: conn.execute("SELECT look FROM image_looks WHERE image_id=?", (r["id"],)).fetchone()["look"]
    new = []
    for images in runs.values():
        # Where the workflow has no node that joins pictures, every image is a 0, and there is nothing to look for.
        if len(images) < 2 or not any(r["is_composite"] != 0 and r["shows"] is None for r in images):
            continue
        looks = {r["id"]: look(r) for r in images}
        shown, inside = {}, set()
        for s in images:
            if s["is_composite"] == 0 or s["shows"] is not None:
                continue
            parts = [(r, box) for r in images if r["id"] != s["id"] and r["is_composite"] != 1
                     and (box := panel(looks[s["id"]], s["aspect"], looks[r["id"]], r["aspect"]))]
            inside |= {r["id"] for r, _ in parts}
            if parts:  # a sheet may show an early and a final stage; the largest file is the final one
                shown[s["id"]] = max(parts, key=lambda p: ((p[0]["width"] or 0) * (p[0]["height"] or 0), p[0]["id"]))
        # A run may save a crop of the picture as well. What is itself shown in another file is the picture and not the sheet.
        new += [(s, r["id"], *box) for s, (r, box) in shown.items() if s not in inside]
    if new:
        with db.transaction(conn):
            conn.executemany("INSERT OR REPLACE INTO image_sheets(image_id, shows, x, y, w, h) VALUES (?,?,?,?,?,?)", new)
            conn.executemany("UPDATE images SET is_composite=1 WHERE id=?", [(n[0],) for n in new])
            conn.executemany("UPDATE images SET is_composite=0 WHERE id=?", [(n[1],) for n in new])
    return len(new)


_SHARED = ("engine_version", "model", "grade", "letter", "verdict", "summary", "likeness_score", "likeness_cosine", "likeness_verdict",
           "likeness_reason", "sharpness", "aesthetic", "analyzed_at")


def follow(conn, shows: int | None = None) -> list[int]:
    """Gives sheets the grade of the picture they show, with the issues marked at its place in the sheet. Returns the sheets that changed.
    What was sent to a rented GPU for the sheet itself stays on record."""
    changed = []
    rows = conn.execute(f"""SELECT s.*, i.filename, o.raw_json AS own, {', '.join('a.' + c for c in _SHARED)} FROM image_sheets s
                            JOIN images i ON i.id=s.shows JOIN analyses a ON a.image_id=s.shows LEFT JOIN analyses o ON o.image_id=s.image_id
                            WHERE a.grade IS NOT NULL {'AND s.shows=?' if shows is not None else ''}""", (shows,) if shows is not None else ()).fetchall()
    for r in rows:
        try:
            own = json.loads(r["own"] or "{}")
        except ValueError:
            own = {}
        grade = {"shows": r["shows"], **{c: r[c] for c in _SHARED if c != "summary"}}
        if own.get("follows") == grade:
            continue
        raw = {"follows": grade, **{k: own[k] for k in ("crops", "whole", "interrupted") if k in own}}
        values = {**{c: r[c] for c in _SHARED}, "summary": f"Comparison sheet. The grade is that of {r['filename']}. {r['summary'] or ''}".strip(),
                  "raw_json": json.dumps(raw, ensure_ascii=False), "duration_s": None, "error": None}
        with db.transaction(conn):
            conn.execute(f"INSERT OR REPLACE INTO analyses(image_id,{','.join(values)}) VALUES (?{',?' * len(values)})", (r["image_id"], *values.values()))
            conn.execute("DELETE FROM issues WHERE image_id=?", (r["image_id"],))
            conn.execute("""INSERT INTO issues(image_id,category,severity,confidence,description,detector,x,y,w,h)
                            SELECT ?,category,severity,confidence,description,detector,?+x*?,?+y*?,w*?,h*? FROM issues WHERE image_id=?""",
                         (r["image_id"], r["x"], r["w"], r["y"], r["h"], r["w"], r["h"], r["shows"]))
        changed.append(r["image_id"])
    return changed


def recheck(conn, ids: list[int] | None = None) -> int:
    """Reads the workflow of supposed sheets on this Mac again. Before rules 7, text joined for a file name and a repainted part
    that was put back also counted as joined pictures. Returns how many were none."""
    wrong = 0
    for r in conn.execute("""SELECT id, path, filename, has_likeness_transfer FROM images WHERE is_composite=1 AND status IN ('present','cloud_only')
                             AND id NOT IN (SELECT image_id FROM image_sheets)""").fetchall():
        if ids is not None and r["id"] not in ids:
            continue
        try:
            if is_dataless(os.stat(r["path"])):
                continue
            flag = workflow.parse(workflow.read_embedded(Path(r["path"]))["prompt"], r["filename"])["is_composite"]
        except Exception:  # noqa: BLE001 - one odd file must not stop the rest
            continue
        if flag == 1:
            continue
        with db.transaction(conn):
            conn.execute("UPDATE images SET is_composite=? WHERE id=?", (flag, r["id"]))
            if r["has_likeness_transfer"]:
                conn.execute("""UPDATE analyses SET likeness_reason='This was taken for a comparison sheet by mistake, so the face has not been compared yet. Choose Analyze Again'
                                WHERE image_id=? AND likeness_verdict='not_graded'""", (r["id"],))
        wrong += 1
    return wrong


def shown_by(conn, image_id: int) -> int | None:
    """The picture that this image is only a sheet of."""
    r = conn.execute("SELECT shows FROM image_sheets WHERE image_id=?", (image_id,)).fetchone()
    return r["shows"] if r else None
