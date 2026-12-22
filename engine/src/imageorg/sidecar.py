"""Small JSON file per image so grades and decisions survive outside the app."""
from __future__ import annotations

import errno
import json
import os
import tempfile
from pathlib import Path

SUFFIX = ".imageorg.json"
_UMASK = os.umask(0o077)
os.umask(_UMASK)
_MODE = 0o666 & ~_UMASK  # what a normally created file would get


def path_for(image: str | Path, location: str) -> Path | None:
    p = Path(image)
    if location == "beside":
        return p.with_name(p.name + SUFFIX)
    if location == "hidden":
        return p.parent / ".imageorg" / (p.name + SUFFIX)
    return None


def build(conn, image_id: int) -> dict | None:
    i = conn.execute("SELECT * FROM images WHERE id=?", (image_id,)).fetchone()
    if not i:
        return None
    a = conn.execute("SELECT * FROM analyses WHERE image_id=?", (image_id,)).fetchone()
    r = conn.execute("SELECT * FROM reviews WHERE image_id=?", (image_id,)).fetchone()
    analysis = None
    if a:
        analysis = {k: a[k] for k in a.keys() if k not in ("image_id", "raw_json", "likeness_source_id")}
        analysis["issues"] = [{k: x[k] for k in x.keys() if k not in ("id", "image_id")}
                              for x in conn.execute("SELECT * FROM issues WHERE image_id=? ORDER BY severity DESC", (image_id,))]
    return {
        "schema": 1,
        "image": {k: i[k] for k in ("filename", "sha256", "width", "height")},
        "generation": {
            "model": i["model_name"], "family": i["model_family"],
            "loras": [dict(m) for m in conn.execute("SELECT name, strength FROM image_models WHERE image_id=? AND kind='lora'", (image_id,))],
            **{k: i[k] for k in ("seed", "steps", "cfg", "sampler", "scheduler", "positive_prompt", "negative_prompt")}},
        "sources": [dict(s) for s in conn.execute("SELECT filename, role, match_status FROM image_sources WHERE image_id=?", (image_id,))],
        "grouping": {"subject": (r["subject_override"] if r else None) or i["subject"], "source": i["source_label"],
                     "prompt_group": i["prompt_group"], "prompt_label": i["prompt_label"], "workflow_sig": i["workflow_sig"]},
        "analysis": analysis,
        "review": {k: r[k] for k in ("decision", "rating", "notes")} if r else None,
    }


def write(conn, image_id: int, location: str) -> bool:
    row = conn.execute("SELECT path, status FROM images WHERE id=?", (image_id,)).fetchone()
    if not row or row["status"] not in ("present", "cloud_only") or not os.path.exists(row["path"]):
        return False
    dst = path_for(row["path"], location)
    if dst is None:
        return False
    text = json.dumps(build(conn, image_id), ensure_ascii=False, indent=2)
    if location == "hidden" and dst.parent.is_symlink():
        raise OSError(errno.ELOOP, "The .imageorg folder is a link to another place")
    dst.parent.mkdir(exist_ok=True)
    # A new, unguessable name, so a link planted in a shared folder is never written through.
    fd, tmp = tempfile.mkstemp(prefix=".imageorg-", suffix=".part", dir=dst.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            os.fchmod(f.fileno(), _MODE)  # on the open file, never by path
        os.replace(tmp, dst)
    except BaseException:
        os.unlink(tmp)
        raise
    return True
