"""Find versions of one picture: copies, other sizes, upscaled or refined results, and the same run made on another computer.

The pictures decide. How they were made only says how much two of them may differ, so images from one workflow that show
different things are never put together. No AI model is used, file names are not looked at, and nothing is downloaded.
"""
from __future__ import annotations

import contextlib
import os
import re
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

from . import db, grouping, sealed, workflow
from .common import IMAGE_FORMATS, emit, is_dataless, library

METHOD = 1  # raise this when a look has to be taken again
_SIDE, _TINTS = 64, 16  # what is kept of a picture: its brightness in 64 x 64 squares and its colors in 16 x 16
_FLAT = 3.0  # below this contrast there is nothing to compare, such as in an all black image
PREVIEWS = "previews.noindex"  # made by the app, see PreviewStore.swift

# Two pictures are compared by brightness and by edges, each from 0 (unrelated) to 1. On public samples, different
# pictures reached 0.53 for edges, inpainted variations of one photo 0.90, and copies in other sizes and colors stayed above 0.97.
_SAME_RUN = {"edges": 0.75, "light": 0.85, "rest": 0.92}
_RELATED = {"edges": 0.92, "light": 0.80, "rest": 0.95}
_UNRELATED = {"edges": 0.93, "light": 0.95, "rest": 2.0}
_WITHIN_SET = {"edges": 0.70, "light": 0.80, "rest": 0.90}  # any two in a set, so that a chain of small steps can't join different pictures
_REPAINTED = 0.06  # the part of a picture that may be redone completely, such as a face: `rest` is the edges without it
_TINT = 16.0
_ASPECT = 0.05  # models round sizes, so the shape may change a little
_WORTH_A_LOOK = 0.5
_LARGE = 40_000_000  # pixels. Several threads read images, but only one of them such a large one, which takes hundreds of megabytes
_one_large = threading.Lock()


# ---------- one picture ----------

def look(im: Image.Image) -> bytes:
    """A few thousand bytes that stay nearly the same when a picture is resized, saved again, sharpened or recolored a little.
    Empty when it is too plain to compare."""
    small = im.convert("RGB").resize((2 * _SIDE, 2 * _SIDE), Image.Resampling.BOX, reducing_gap=2.0)
    lab = cv2.cvtColor(np.asarray(small), cv2.COLOR_RGB2LAB)
    light = cv2.resize(lab[..., 0], (_SIDE, _SIDE), interpolation=cv2.INTER_AREA)
    tint = cv2.resize(lab[..., 1:], (_TINTS, _TINTS), interpolation=cv2.INTER_AREA)
    return b"" if light.std() < _FLAT else light.tobytes() + tint.tobytes()


def of_file(path: str, prompt: dict | None = None, read: bool = False) -> dict:
    """What is kept of an image on this Mac. `read` says that `prompt`, its workflow, was read already."""
    from .analysis.images import load_rgb

    if not read:
        try:
            prompt = workflow.read_embedded(Path(path))["prompt"]
        except Exception:  # noqa: BLE001 - a damaged file is still an image without a workflow
            prompt = None
    found = {"origin": "file", "run": workflow.run_key(prompt), "aspect": None, "look": b""}
    try:
        with Image.open(path, formats=IMAGE_FORMATS) as header:
            large = header.width * header.height > _LARGE
        with _one_large if large else contextlib.nullcontext():
            im = load_rgb(path)
            return {**found, "aspect": im.width / im.height, "look": look(im)}
    except Exception:  # noqa: BLE001 - whatever is wrong with one file, it is noted as not comparable and never holds up the rest
        return found


def save(conn, image_id: int, mtime: float, found: dict) -> None:
    conn.execute("INSERT OR REPLACE INTO image_looks(image_id, method, mtime, origin, run, aspect, look) VALUES (?,?,?,?,?,?,?)",
                 (image_id, METHOD, mtime, found["origin"], found["run"], found["aspect"], found["look"]))


def _reader():
    """What reads the app's previews, which are HEIC files. Looked up here, because pyobjc can't do that in several threads at once."""
    import objc
    import Quartz
    from Foundation import NSData

    create, thumbnail = Quartz.CGImageSourceCreateWithData, Quartz.CGImageSourceCreateThumbnailAtIndex
    context, space, draw = Quartz.CGBitmapContextCreate, Quartz.CGColorSpaceCreateWithName(Quartz.kCGColorSpaceSRGB), Quartz.CGContextDrawImage
    width, height, rect, alpha = Quartz.CGImageGetWidth, Quartz.CGImageGetHeight, Quartz.CGRectMake, Quartz.kCGImageAlphaNoneSkipLast
    how = {Quartz.kCGImageSourceCreateThumbnailFromImageAlways: True, Quartz.kCGImageSourceThumbnailMaxPixelSize: 512}

    def read(data: bytes) -> Image.Image | None:
        with objc.autorelease_pool():
            source = create(NSData.dataWithBytes_length_(data, len(data)), None)
            image = thumbnail(source, 0, how) if source else None
            if not image:
                return None
            w, h = width(image), height(image)
            pixels = bytearray(4 * w * h)
            draw(context(pixels, w, h, 8, 4 * w, space, alpha), rect(0, 0, w, h), image)
            return Image.frombuffer("RGBA", (w, h), bytes(pixels), "raw", "RGBA", 0, 1).convert("RGB")

    return read


def _previews() -> dict[int, tuple[int, Path]]:
    """image id -> (which version of the image, file), for the small copies that the app saved in the library."""
    found: dict[int, tuple[int, Path]] = {}
    try:
        box = sealed.box()
        names = os.listdir(library() / PREVIEWS)
    except OSError:
        return found
    for name in names:
        stem = box.preview_stem(name) if box else name.removesuffix(".heic") if name.endswith(".heic") else None
        if stem and (m := re.fullmatch(r"(\d+)-(\d+)c?", stem)):
            found[int(m[1])] = int(m[2]), library() / PREVIEWS / name
    return found


# ---------- all of them ----------

def _missing(conn) -> list:
    return conn.execute("""SELECT i.id, i.path, i.mtime, i.status FROM images i LEFT JOIN image_looks l ON l.image_id=i.id AND l.method=? AND l.mtime=i.mtime
                           WHERE i.status IN ('present','cloud_only') AND (l.image_id IS NULL OR (l.origin='preview' AND i.status='present'))""", (METHOD,)).fetchall()


def take_missing(conn, stopped=lambda: False) -> bool:
    """Looks at every image that has no look yet. False when it was stopped."""
    rows = _missing(conn)
    previews = _previews() if any(r["status"] == "cloud_only" for r in rows) else {}
    near = lambda r: r["id"] in previews and abs(previews[r["id"]][0] - r["mtime"] * 1000) <= 1
    rows = [r for r in rows if r["status"] == "present" or near(r)]
    if not rows:
        return True
    read, box = _reader() if any(r["status"] == "cloud_only" for r in rows) else None, sealed.box() if previews else None

    def one(r) -> dict | None:
        try:
            if r["status"] == "present":
                st = os.stat(r["path"])
                return None if is_dataless(st) or st.st_mtime != r["mtime"] else of_file(r["path"])
            file = previews[r["id"]][1]
            im = read(box.read(file) if box else file.read_bytes())
            return im and {"origin": "preview", "run": None, "aspect": im.width / im.height, "look": look(im)}
        except Exception:  # noqa: BLE001 - one odd file must not stop the rest
            return None

    emit("progress", done=0, total=len(rows))
    with ThreadPoolExecutor(max_workers=6) as pool:
        for start in range(0, len(rows), 48):
            if stopped():
                return False
            batch = rows[start:start + 48]
            looks = list(pool.map(one, batch))
            with db.transaction(conn):
                for r, found in zip(batch, looks):
                    # It may have left the library meanwhile.
                    if found and conn.execute("SELECT 1 FROM images WHERE id=?", (r["id"],)).fetchone():
                        save(conn, r["id"], r["mtime"], found)
            emit("progress", done=start + len(batch), total=len(rows), path=batch[-1]["path"])
    return True


def take_arrived(conn, ids: list[int]) -> None:
    """For images whose copies from iCloud are on this Mac for a short time."""
    for iid in ids:
        r = conn.execute("""SELECT i.path, i.mtime FROM images i LEFT JOIN image_looks l ON l.image_id=i.id AND l.method=? AND l.mtime=i.mtime AND l.origin='file'
                            WHERE i.id=? AND l.image_id IS NULL""", (METHOD, iid)).fetchone()
        if r:
            found = of_file(r["path"])
            with db.transaction(conn):
                save(conn, iid, r["mtime"], found)


def _unit(a: np.ndarray) -> np.ndarray:
    a = a.reshape(len(a), -1).astype(np.float32)
    a = a - a.mean(1, keepdims=True)
    return a / (np.linalg.norm(a, axis=1, keepdims=True) + 1e-6)


def _edges(light: np.ndarray) -> np.ndarray:
    """(n, 2, side, side): how brightness changes sideways and downwards. What a picture shows is in these, not in its brightness."""
    side = light.shape[-1]
    out = np.zeros((len(light), 2, side, side), np.float32)
    out[:, 0, :, 1:-1] = light[:, :, 2:] - light[:, :, :-2]
    out[:, 1, 1:-1, :] = light[:, 2:, :] - light[:, :-2, :]
    out[:, 0] += np.roll(out[:, 0], 1, 1) + np.roll(out[:, 0], -1, 1)  # a little smoothing, as in a Sobel filter
    out[:, 1] += np.roll(out[:, 1], 1, 2) + np.roll(out[:, 1], -1, 2)
    return out


class Pictures:
    """The looks of many images, ready to be compared."""

    def __init__(self, looks: list[bytes], aspects: list[float]):
        raw = np.frombuffer(b"".join(looks), np.uint8).reshape(len(looks), -1)
        light = raw[:, :_SIDE * _SIDE].reshape(-1, _SIDE, _SIDE)
        self.light, self.tint = light, raw[:, _SIDE * _SIDE:].reshape(-1, _TINTS * _TINTS, 2)
        self.shape = np.log(np.asarray(aspects, np.float32))
        half = light.reshape(-1, _SIDE // 2, 2, _SIDE // 2, 2).mean((2, 4), dtype=np.float32)
        self.coarse = _unit(_edges(half))

    def candidates(self) -> list[tuple[int, int]]:
        """All pairs that are worth a real comparison. One multiplication of large tables, so thousands of images take a second."""
        found, step = [], 1024
        for start in range(0, len(self.coarse), step):
            near = self.coarse[start:start + step] @ self.coarse[start:].T >= _WORTH_A_LOOK
            near &= np.abs(self.shape[start:start + step, None] - self.shape[None, start:]) <= _ASPECT
            a, b = np.nonzero(near)
            found += [(int(x) + start, int(y) + start) for x, y in zip(a, b) if x < y]
        return found

    def compare(self, pairs: list[tuple[int, int]]) -> list[dict[str, float]]:
        out = []
        for start in range(0, len(pairs), 512):
            a, b = np.array(pairs[start:start + 512]).T
            la, lb = (_unit(self.light[x]).reshape(-1, _SIDE, _SIDE) for x in (a, b))
            ea, eb = _edges(la), _edges(lb)
            blocks = lambda v: v.sum(1).reshape(-1, 8, 8, 8, 8).sum((2, 4)).reshape(-1, 64)
            both, one, other, gap = (blocks(v) for v in (ea * eb, ea * ea, eb * eb, (ea - eb) ** 2))
            keep = np.argsort(gap, axis=1)[:, :round(64 * (1 - _REPAINTED))]
            alike = lambda pick: pick(both).sum(1) / (np.sqrt(pick(one).sum(1) * pick(other).sum(1)) + 1e-9)
            tint = np.linalg.norm(self.tint[a].astype(np.float32) - self.tint[b], axis=-1).mean(1)
            shape = np.abs(self.shape[a] - self.shape[b])
            edges, rest = alike(lambda v: v), alike(lambda v: np.take_along_axis(v, keep, 1))
            out += [{"light": float(x), "edges": float(y), "rest": float(z), "tint": float(t), "shape": float(s)}
                    for x, y, z, t, s in zip((la * lb).sum((1, 2)), edges, rest, tint, shape)]
        return out


def matches(d: dict[str, float], limit: dict[str, float]) -> bool:
    if d["tint"] > _TINT or d["shape"] > _ASPECT:
        return False
    return d["edges"] >= limit["edges"] and d["light"] >= limit["light"] or d["rest"] >= limit["rest"] and d["light"] >= min(limit["light"], 0.8)


def allowance(a: dict, b: dict) -> dict[str, float]:
    """How much two images may differ and still be versions of one picture, from how they were made."""
    same_prompt = None if not (a["prompt"] and b["prompt"]) else a["prompt"] == b["prompt"]
    same_sources = None if None in (a["sources"], b["sources"]) else a["sources"] == b["sources"]
    if a["run"] and a["run"] == b["run"] or same_prompt and same_sources and a["seed"] is not None and a["seed"] == b["seed"]:
        return _SAME_RUN
    if a["sha"] and a["sha"] in b["made_from"] or b["sha"] and b["sha"] in a["made_from"]:
        return _RELATED  # one was loaded to make the other
    return _UNRELATED if same_prompt is False or same_sources is False else _RELATED


def join(count: int, pairs: list[tuple[int, int]], how: list[dict[str, float]], allowed, compare) -> list[list[int]]:
    """Sets of two or more. The closest pairs come first, and two sets become one only when all their images resemble each other."""
    good = sorted(((d["edges"] + d["light"] + d["rest"], p) for p, d in zip(pairs, how) if matches(d, allowed(*p))), key=lambda g: (-g[0], g[1]))
    known = {p: matches(d, _WITHIN_SET) for p, d in zip(pairs, how)}
    where = list(range(count))
    members = {n: [n] for n in where}
    for _, (a, b) in good:
        x, y = sorted((where[a], where[b]), key=lambda s: (-len(members[s]), s))
        if x == y:
            continue
        cross = [(min(i, j), max(i, j)) for i in members[x] for j in members[y]]
        if unknown := [p for p in cross if p not in known]:
            known.update({p: matches(d, _WITHIN_SET) for p, d in zip(unknown, compare(unknown))})
        if all(known[p] for p in cross):
            for n in members[y]:
                where[n] = x
            members[x] += members.pop(y)
    return [sorted(m) for m in members.values() if len(m) > 1]


def find(conn) -> dict:
    """Works out the sets from the looks that were taken."""
    conn.execute("DELETE FROM image_looks WHERE image_id IN (SELECT id FROM images WHERE status='trashed')")  # a look is a tiny picture
    rows = conn.execute("""SELECT i.id, i.sha256, i.positive_prompt, i.seed, l.run, l.aspect, l.look FROM images i JOIN image_looks l ON l.image_id=i.id
                           WHERE i.status IN ('present','cloud_only') AND l.method=? AND l.mtime=i.mtime AND length(l.look)>0 AND l.aspect>0 ORDER BY i.id""", (METHOD,)).fetchall()
    sources: dict[int, list] = {}
    for s in conn.execute("SELECT image_id, filename, sha256 FROM image_sources"):
        # Comfy Cloud calls a photo by its contents, so the same photo can be recognized under both names.
        sources.setdefault(s["image_id"], []).append(s["sha256"] or grouping.content_name(s["filename"]))
    facts = []
    for r in rows:
        used = sources.get(r["id"], [])
        facts.append({"sha": r["sha256"], "prompt": " ".join((r["positive_prompt"] or "").split()), "seed": r["seed"], "run": r["run"],
                      "sources": None if None in used else frozenset(used), "made_from": frozenset(x for x in used if x)})
    sets: list[list[int]] = []
    if len(rows) > 1:
        pictures = Pictures([r["look"] for r in rows], [r["aspect"] for r in rows])
        pairs = pictures.candidates()
        sets = join(len(rows), pairs, pictures.compare(pairs), lambda a, b: allowance(facts[a], facts[b]), pictures.compare)
    new = {rows[n]["id"]: rows[m[0]]["id"] for m in sets for n in m}
    if new != {r["image_id"]: r["set_id"] for r in conn.execute("SELECT image_id, set_id FROM image_versions")}:
        with db.transaction(conn):
            conn.execute("DELETE FROM image_versions")
            conn.executemany("INSERT INTO image_versions(image_id, set_id) SELECT id, ? FROM images WHERE id=?", [(s, i) for i, s in new.items()])
    away = conn.execute("""SELECT COUNT(*) FROM images i LEFT JOIN image_looks l ON l.image_id=i.id AND l.method=? AND l.mtime=i.mtime
                           WHERE i.status='cloud_only' AND l.image_id IS NULL""", (METHOD,)).fetchone()[0]
    return {"sets": len(sets), "images": len(new), "not_compared": away}


def update(conn, stopped=lambda: False) -> dict | None:
    """None when it was stopped. What it had looked at is kept."""
    if not take_missing(conn, stopped):
        return None
    from . import sheets  # it works with the looks from here
    sheets.link(conn)
    sheets.follow(conn)
    return find(conn)
