"""Recipes: what it takes to try an image again, kept in the library after the image itself is gone.

Everything is in the database, the preview too. So an encrypted library covers recipes without any work here, and they
move along with it. Nothing refers to the file, and deleting an image or its folder only cuts the link to it.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import re
import time
import zlib
from pathlib import Path

from . import db, organize, workflow
from .common import IMAGE_FORMATS, emit, is_dataless

PREVIEW_SIDE = 640
_SEED = re.compile(r"(?:^|_)seed(?:_num)?$", re.I)
FACTS = ("positive_prompt", "negative_prompt", "model_name", "model_family", "seed", "steps", "cfg", "sampler", "scheduler")


# ---------- what the file holds ----------

def embedded_texts(path: Path) -> dict[str, str]:
    """"prompt" and "workflow" exactly as ComfyUI wrote them. Only text that is JSON counts."""
    texts: dict[str, str] = {}
    if path.suffix.lower() == ".png":
        try:
            texts = workflow._png_text(path)[2]
        except ValueError:
            pass  # wrong extension
    if not texts:
        from PIL import Image

        with Image.open(path, formats=IMAGE_FORMATS) as im:
            texts = {k: v for k, v in im.info.items() if k in ("prompt", "workflow") and isinstance(v, str)} or workflow._exif_text(im)
    return {k: v for k, v in texts.items() if k in ("prompt", "workflow") and workflow._loads(v)}


def pack(text: str | None) -> bytes | None:
    if not text:
        return None
    c = zlib.compressobj(9, zlib.DEFLATED, -15)  # raw, as Foundation reads it
    return c.compress(text.encode("utf-8", "surrogatepass")) + c.flush()


def unpack(data: bytes | None) -> str | None:
    return zlib.decompressobj(-15).decompress(data, 4 * workflow.MAX_TEXT).decode("utf-8", "surrogatepass") if data else None


def _preview(path: Path) -> bytes | None:
    """Only pixels, never the prompt or workflow of the original."""
    from .analysis.images import ImageProblem, fit, load_rgb

    try:
        im = fit(load_rgb(path), PREVIEW_SIDE)
    except ImageProblem:
        return None
    im.info.clear()
    out = io.BytesIO()
    im.save(out, "JPEG", quality=82, optimize=True)
    return out.getvalue()


# ---------- which recipe an image belongs to ----------

def fingerprint(texts: dict[str, str], image) -> str:
    """Equal for runs of one workflow that differ only in the seed, in titles, or in what the file is called."""
    prompt = workflow._loads(texts.get("prompt"))
    if not prompt:
        if text := texts.get("workflow"):
            return "editor:" + hashlib.sha256(text.encode("utf-8", "surrogatepass")).hexdigest()
        return f"image:{image['sha256'] or image['path']}"
    if len(prompt) > workflow.MAX_NODES:  # no real workflow, so it only matches itself
        return "run:" + hashlib.sha256(texts["prompt"].encode("utf-8", "surrogatepass")).hexdigest()
    nodes = {k: {"class_type": n.get("class_type"), "inputs": dict(n["inputs"])} for k, n in prompt.items()
             if isinstance(n, dict) and isinstance(n.get("inputs"), dict)}
    givers: set[str] = set()  # nodes that hold a seed for others. Collected first, so each is gone through once
    for node in nodes.values():
        inputs = node["inputs"]
        inputs.pop("filename_prefix", None)
        for key, value in inputs.items():
            if not _SEED.search(key):
                continue
            if isinstance(value, list) and value and isinstance(value[0], (str, int)) and str(value[0]) in nodes:
                givers.add(str(value[0]))
            else:
                inputs[key] = None
    for giver in givers:
        nodes[giver]["inputs"] = {k: None if isinstance(v, (int, float)) and not isinstance(v, bool) else v for k, v in nodes[giver]["inputs"].items()}
    return "run:" + hashlib.sha256(json.dumps(nodes, sort_keys=True).encode("utf-8", "surrogatepass")).hexdigest()


# ---------- saving ----------

def _facts(conn, image, texts: dict[str, str]) -> dict:
    """The file's own workflow when it can be read, and otherwise what the library knows."""
    iid = image["id"]
    facts = {k: image[k] for k in FACTS}
    models = [dict(m) for m in conn.execute("SELECT kind, name, strength FROM image_models WHERE image_id=? ORDER BY rowid", (iid,))]
    sources = [dict(s) for s in conn.execute("SELECT role, filename FROM image_sources WHERE image_id=? ORDER BY id", (iid,))]
    if texts.get("prompt") and not image["sha256"]:  # only in iCloud until now, so it was never read
        try:
            parsed = workflow.parse(workflow._loads(texts["prompt"]), image["filename"])
        except ValueError:
            parsed = None  # too tangled to read, but it can still be kept
        if parsed:
            facts = {k: parsed[k] for k in FACTS}
            models, sources = parsed["models"], [{"role": s["role"], "filename": s["filename"]} for s in parsed["sources"]]
    graded = conn.execute("SELECT grade, letter, summary FROM analyses WHERE image_id=? AND grade IS NOT NULL", (iid,)).fetchone()
    review = conn.execute("SELECT subject_override FROM reviews WHERE image_id=?", (iid,)).fetchone()
    issues = [dict(r) for r in conn.execute("SELECT category, severity, description FROM issues WHERE image_id=? ORDER BY severity DESC, confidence DESC, id", (iid,))]
    return {
        "filename": image["filename"], "made_at": image["created_at"], "subject": review and review["subject_override"] or image["subject"],
        "width": image["width"], "height": image["height"], **facts,
        **{k: graded[k] if graded else None for k in ("grade", "letter", "summary")},
        "details": json.dumps({"models": models, "sources": sources, "issues": issues if graded else []}, ensure_ascii=False)}


def _linked(conn, image):
    """The recipe this image was saved to before."""
    return conn.execute("""SELECT r.*, l.is_shown FROM recipe_images l JOIN recipes r ON r.id=l.recipe_id
                           WHERE l.image_id=? OR l.sha256=? ORDER BY l.id DESC""", (image["id"], image["sha256"])).fetchone()


def _has_workflow(recipe) -> bool:
    return bool(recipe and (recipe["prompt_data"] or recipe["workflow_data"]))


def _keep(conn, image, texts: dict[str, str], mark: str, preview: bytes | None, picked: bool) -> tuple[int, bool, bool]:
    """(recipe, whether it is new, whether it shows this image)."""
    now, facts = time.time(), _facts(conn, image, texts)
    before = _linked(conn, image)
    recipe = conn.execute("SELECT * FROM recipes WHERE fingerprint=?", (mark,)).fetchone()
    known_little = before is not None and before["fingerprint"].startswith("image:")
    if not recipe and before and not texts:
        recipe = before  # it holds more than can be read now
    elif not recipe and known_little:
        recipe = before  # saved without its workflow, which is here now
        conn.execute("UPDATE recipes SET fingerprint=? WHERE id=?", (mark, recipe["id"]))
    elif recipe and known_little and before["id"] != recipe["id"]:  # the same, but its workflow already has a recipe
        conn.execute("UPDATE recipes SET note=? WHERE id=?", ("\n".join(n for n in (recipe["note"], before["note"]) if n) or None, recipe["id"]))
        conn.execute("DELETE FROM recipes WHERE id=?", (before["id"],))
    if recipe:
        rid = recipe["id"]
        same = before is not None and before["id"] == rid and bool(before["is_shown"])
    else:
        notes = conn.execute("SELECT notes FROM reviews WHERE image_id=?", (image["id"],)).fetchone()
        row = {"fingerprint": mark, "created_at": now, "updated_at": now, "note": notes and notes["notes"], **facts}
        rid = conn.execute(f"INSERT INTO recipes({','.join(row)}) VALUES ({','.join('?' * len(row))})", tuple(row.values())).lastrowid
        same = False
    shows = picked or same or not recipe or bool(texts) and not _has_workflow(recipe)
    if shows:
        new = {**facts, "updated_at": now}
        if texts:
            new.update(prompt_data=pack(texts.get("prompt")), workflow_data=pack(texts.get("workflow")))
        elif same:
            new = {k: v for k, v in new.items() if v is not None}
        if preview or not same:
            new["preview"] = preview
        if picked:
            new["state"] = "try"
        conn.execute(f"UPDATE recipes SET {', '.join(k + '=?' for k in new)} WHERE id=?", (*new.values(), rid))
        conn.execute("UPDATE recipe_images SET is_shown=0 WHERE recipe_id=?", (rid,))
    link = {"recipe_id": rid, "image_id": image["id"], "is_shown": int(shows), "sha256": image["sha256"], "filename": image["filename"], "added_at": now,
            **{k: facts[k] for k in ("seed", "width", "height", "grade", "letter")}}
    conn.execute("DELETE FROM recipe_images WHERE image_id=? OR sha256=?", (image["id"], image["sha256"]))
    conn.execute(f"INSERT INTO recipe_images({','.join(link)}) VALUES ({','.join('?' * len(link))})", tuple(link.values()))
    return rid, not recipe, shows


def save(conn, ids: list[int], stopped, picked: bool = False, include_cloud: bool = False, without_file: bool = False) -> dict | None:
    """Files are only read. Of several images with one workflow, the best graded is the one its recipe shows.

    An image whose workflow is only in iCloud is left out, unless the person said what to do with it."""
    emit("start", command="save-recipes", total=len(ids))
    rows = [r for i in ids if (r := conn.execute("SELECT i.*, a.grade AS mark FROM images i LEFT JOIN analyses a ON a.image_id=i.id WHERE i.id=?", (i,)).fetchone())]
    # A recipe shows the first image it was made from, but the last one the person picked. Either way the best goes there.
    rows.sort(key=lambda r: -1 if r["mark"] is None else r["mark"], reverse=not picked)
    saved = new = no_workflow = 0
    left, failed, no_preview, kept, offline = [], [], [], set(), False
    for n, image in enumerate(rows, 1):
        if stopped():
            emit("cancelled", done=n - 1)
            return None
        path, texts, preview = Path(image["path"]), {}, None
        try:
            if is_dataless(os.stat(path)) and not without_file and not _has_workflow(_linked(conn, image)):
                if not include_cloud or offline:
                    left.append(image["id"])
                    continue
                organize._download(str(path), stopped)
            if not is_dataless(os.stat(path)):  # reading would download it
                texts, preview = embedded_texts(path), _preview(path)
        except organize._Stopped:
            emit("cancelled", done=n - 1)
            return None
        except organize._Stalled as e:
            offline = True  # the others would wait just as long
            left.append(image["id"])
            emit("warning", message=f"No recipe was saved: {e.strerror}", path=str(path))
            continue
        except FileNotFoundError:
            pass  # gone already, so what the library knows is all there is
        except Exception as e:  # noqa: BLE001 - one odd file must not stop the rest
            failed.append(image["id"])
            emit("warning", message=f"No recipe was saved: {getattr(e, 'strerror', None) or 'the file is damaged'}", path=str(path))
            continue
        mark = fingerprint(texts, image)  # before the library is locked
        with db.transaction(conn):
            rid, is_new, shows = _keep(conn, image, texts, mark, preview, picked)
            has = _has_workflow(conn.execute("SELECT prompt_data, workflow_data FROM recipes WHERE id=?", (rid,)).fetchone())
        kept.add(rid)
        saved, new, no_workflow = saved + 1, new + is_new, no_workflow + (not has)
        if shows and not preview:
            no_preview.append(image["id"])
        emit("progress", done=n, total=len(rows), path=str(path), image_id=image["id"])
    return {"saved": saved, "recipes": len(kept), "new": new, "no_workflow": no_workflow, "left": left, "failed": failed, "no_preview": no_preview}
