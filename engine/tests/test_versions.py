"""Versions of one picture. All pictures are made up here."""
import copy
import io
import json
import os
import re

import cv2
import numpy as np
import pytest
from conftest import swap_graph
from PIL import Image, ImageFilter, PngImagePlugin

from imageorg import cli, db, indexer, sealed, versions, workflow

never = lambda: False


def picture(number: int, size=(480, 640)) -> Image.Image:
    """Soft shapes and lines, different for every number."""
    rng = np.random.default_rng(number)
    small = rng.uniform(0, 255, (9, 7, 3)).astype(np.float32)
    im = np.clip(cv2.resize(small, size, interpolation=cv2.INTER_CUBIC), 0, 255).astype(np.uint8).copy()
    for _ in range(9):
        a, b = (tuple(int(v) for v in rng.uniform((0, 0), size)) for _ in range(2))
        cv2.line(im, a, b, tuple(int(v) for v in rng.uniform(0, 255, 3)), int(rng.integers(6, 30)), cv2.LINE_AA)
    return Image.fromarray(im)


def save(folder, name, im, graph=None):
    folder.mkdir(parents=True, exist_ok=True)
    info = PngImagePlugin.PngInfo()
    if graph:
        info.add_text("prompt", json.dumps(graph))
    im.save(folder / name, pnginfo=info)


def scan(conn, folder):
    return indexer.index(conn, [str(folder)], [], False, never)


def sets(conn) -> list[set[str]]:
    found = {}
    for r in conn.execute("SELECT i.filename, v.set_id FROM image_versions v JOIN images i ON i.id=v.image_id"):
        found.setdefault(r["set_id"], set()).add(r["filename"])
    return sorted(found.values(), key=sorted)


def patched(im, share, number=99):
    """Another picture over part of this one, as if that part had been painted anew."""
    w, h = (int(v * share**0.5) for v in im.size)
    out = im.copy()
    out.paste(picture(number, (w, h)), (im.width // 3, im.height // 5))
    return out


def test_sizes_formats_and_small_changes_belong_together(conn, tmp_path):
    im, out = picture(1), tmp_path / "out"
    save(out, "a.png", im)
    save(out, "b.png", im.resize((240, 320)))
    save(out, "c.png", im.resize((1440, 1920), Image.Resampling.BICUBIC).filter(ImageFilter.UnsharpMask(2, 150)))
    im.convert("RGB").point(lambda v: min(255, int(v * 1.08))).save(out / "d.jpg", quality=50)
    save(out, "e.png", patched(im, 0.03))
    save(out, "other.png", picture(2))
    assert scan(conn, out)["versions"] == 1
    assert sets(conn) == [{"a.png", "b.png", "c.png", "d.jpg", "e.png"}]


def test_one_workflow_with_different_pictures_stays_apart(conn, tmp_path):
    out = tmp_path / "out"
    for n in range(4):  # a batch: one run, one seed
        save(out, f"batch_{n}.png", picture(10 + n), swap_graph())
        save(out, f"seed_{n}.png", picture(20 + n), swap_graph(seed=100 + n))
    save(out, "mirrored.png", picture(10).transpose(Image.Transpose.FLIP_LEFT_RIGHT), swap_graph())
    save(out, "cut.png", picture(10).crop((60, 80, 420, 560)), swap_graph())
    scan(conn, out)
    assert sets(conn) == []


def test_a_name_never_decides(conn, tmp_path):
    out = tmp_path / "out"
    save(out, "portrait.png", picture(1))
    save(out, "portrait_upscale.png", picture(2))
    scan(conn, out)
    assert sets(conn) == []


def loosely_alike():
    """Like the first and second pass of one run: the same scene, with many details moved."""
    im = np.asarray(picture(3)).copy()
    h, w = im.shape[:2]
    rng = np.random.default_rng(5)
    dx, dy = (cv2.resize(rng.normal(0, 7, (6, 6)).astype(np.float32), (w, h), interpolation=cv2.INTER_CUBIC) for _ in "xy")
    x, y = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(h, dtype=np.float32))
    return picture(3), Image.fromarray(cv2.remap(im, x + dx, y + dy, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REFLECT))


@pytest.mark.parametrize("other, together", [({}, True), ({"seed": 8, "prompt": "Something else entirely"}, False)])
def test_one_run_may_differ_more(conn, tmp_path, other, together):
    first, second = loosely_alike()
    out = tmp_path / "out"
    save(out, "small.png", first.resize((360, 480)), swap_graph())
    save(out, "large.png", second, swap_graph(**other))
    scan(conn, out)
    assert bool(sets(conn)) == together


def test_the_same_run_is_recognized_on_another_computer():
    here = swap_graph()
    there = {str(int(k) + 500): v for k, v in copy.deepcopy(here).items()}
    for node in there.values():
        node["inputs"] = {k: [str(int(v[0]) + 500), v[1]] if isinstance(v, list) else v for k, v in node["inputs"].items()}
    there["501"]["inputs"]["unet_name"] = "qwen\\edit\\Qwen-Image-Edit-2511-Q8_0.gguf"
    there["513"]["inputs"]["filename_prefix"] = "/workspace/output/cloud"
    del there["515"], there["514"]  # it saved no comparison sheet
    del here["15"], here["14"]
    key = workflow.run_key(here)
    assert key and key == workflow.run_key(there)
    for change in ({"seed": 8}, {"prompt": "Another prompt"}, {"face": "someone_else.png"}):
        other = swap_graph(**change)
        del other["15"], other["14"]
        assert workflow.run_key(other) != key
    assert workflow.run_key(None) is None and workflow.run_key({"1": {"class_type": "SaveImage", "inputs": {}}}) is None


def test_photos_known_by_name_and_by_contents_are_the_same():
    a = {"run": None, "prompt": "p", "seed": 1, "sha": "x", "sources": frozenset({"s"}), "made_from": frozenset({"s"})}
    assert versions.allowance(a, {**a, "sha": "y"}) is versions._SAME_RUN
    assert versions.allowance(a, {**a, "seed": 2}) is versions._RELATED
    assert versions.allowance(a, {**a, "seed": 2, "sources": frozenset({"t"})}) is versions._UNRELATED
    assert versions.allowance(a, {**a, "prompt": "q", "sources": frozenset({"x"}), "made_from": frozenset({"x"})}) is versions._RELATED  # made from it


def test_small_steps_never_join_different_pictures():
    """1 resembles 0 and 2, but 0 and 2 don't resemble each other."""
    near, far = {"edges": 0.99, "light": 0.99, "rest": 0.99, "tint": 0, "shape": 0}, {"edges": 0.2, "light": 0.5, "rest": 0.3, "tint": 0, "shape": 0}
    closest = {**near, "edges": 1.0}
    asked = []

    def compare(pairs):
        asked.extend(pairs)
        return [far] * len(pairs)

    assert versions.join(3, [(0, 1), (1, 2)], [closest, near], lambda a, b: versions._RELATED, compare) == [[0, 1]]
    assert asked == [(0, 2)]


def test_plain_and_damaged_images_are_left_out(conn, tmp_path):
    out = tmp_path / "out"
    for n in range(3):
        save(out, f"black_{n}.png", Image.new("RGB", (64, 64 + n)))
    (out / "broken.png").write_bytes(b"no image")
    assert scan(conn, out)["versions"] == 0
    assert conn.execute("SELECT COUNT(*) FROM image_looks WHERE length(look)=0").fetchone()[0] == 4
    assert versions._missing(conn) == []  # they aren't read again each time


def test_changes_are_noticed_and_nothing_is_read_twice(conn, tmp_path, monkeypatch, events):
    out = tmp_path / "out"
    save(out, "a.png", picture(1))
    save(out, "b.png", picture(1).resize((240, 320)))
    scan(conn, out)
    assert len(sets(conn)) == 1
    monkeypatch.setattr(versions, "of_file", lambda *a, **k: pytest.fail("read again"))
    assert versions.update(conn) == {"sets": 1, "images": 2, "not_compared": 0}
    monkeypatch.undo()
    save(out, "b.png", picture(2))
    os.utime(out / "b.png", (2_000_000_000, 2_000_000_000))
    scan(conn, out)
    assert sets(conn) == []
    save(out, "c.png", picture(2))
    scan(conn, out)
    (out / "c.png").unlink()
    assert len(sets(conn)) == 1
    scan(conn, out)
    assert sets(conn) == []  # what is gone is no version
    conn.execute("UPDATE images SET status='trashed' WHERE filename='c.png'")
    versions.update(conn)
    assert conn.execute("SELECT COUNT(*) FROM image_looks").fetchone()[0] == 2  # and nothing of it stays


def test_a_library_from_before_is_filled_in_and_can_be_stopped(tmp_path, events, monkeypatch):
    out, file = tmp_path / "out", tmp_path / "l.sqlite"
    save(out, "a.png", picture(1), swap_graph())
    save(out, "b.png", picture(1).resize((240, 320)), swap_graph())
    conn = db.connect(file)
    scan(conn, out)
    conn.executescript("DROP TABLE image_looks; DROP TABLE image_versions;")
    conn.close()
    monkeypatch.setattr(cli, "stopped", lambda: True)
    assert cli.main(["--db", str(file), "versions"]) == 0
    assert events()[-1]["event"] == "cancelled"
    monkeypatch.undo()
    assert cli.main(["--db", str(file), "versions"]) == 0
    seen = events()
    assert seen[-1] == {"event": "result", "sets": 1, "images": 2, "not_compared": 0}
    assert [e["done"] for e in seen if e["event"] == "progress"] == [0, 2]
    assert db.connect(file).execute("SELECT COUNT(run) FROM image_looks").fetchone()[0] == 2


def heic(im: Image.Image) -> bytes:
    """As the app saves its previews."""
    import Quartz
    from Foundation import NSData, NSMutableData

    png = io.BytesIO()
    im.save(png, "PNG")
    source = Quartz.CGImageSourceCreateWithData(NSData.dataWithBytes_length_(png.getvalue(), len(png.getvalue())), None)
    data = NSMutableData.data()
    out = Quartz.CGImageDestinationCreateWithData(data, "public.heic", 1, None)
    Quartz.CGImageDestinationAddImage(out, Quartz.CGImageSourceCreateImageAtIndex(source, 0, None), {Quartz.kCGImageDestinationLossyCompressionQuality: 0.6})
    assert Quartz.CGImageDestinationFinalize(out)
    return bytes(data)


@pytest.mark.parametrize("encrypted", [False, True])
def test_images_in_icloud_are_compared_by_their_saved_previews(tmp_path, monkeypatch, encrypted):
    home, out = tmp_path / "home", tmp_path / "out"
    monkeypatch.setattr(versions, "library", lambda: home)
    conn = db.connect(tmp_path / "l.sqlite")
    save(out, "a.png", picture(1))
    scan(conn, out)
    box = sealed.Box(bytes(range(32))) if encrypted else None
    monkeypatch.setattr(sealed, "box", lambda *a: box)
    (home / versions.PREVIEWS).mkdir(parents=True)
    (home / versions.PREVIEWS / "something else").write_bytes(b"x")
    for iid, stamp, number in ((50, 1_700_000_000.123, 1), (51, 1_700_000_000.5, 1), (52, 1_700_000_001.0, 1)):
        conn.execute("""INSERT INTO images(id, root_id, path, filename, folder, ext, mtime, created_at, status, indexed_at)
                        VALUES (?, 1, ?, ?, '/cloud', 'png', ?, 1, 'cloud_only', 1)""", (iid, f"/cloud/{iid}.png", f"{iid}.png", stamp))
        if iid == 52:
            continue  # it has no preview
        stem = f"{iid}-{round(stamp * 1000) + (5 if iid == 51 else 0)}" + "c" * (iid == 50)  # 51 is of an earlier version of the image
        name = box.preview_name(stem) if box else f"{stem}.heic"
        data = heic(picture(number))
        (home / versions.PREVIEWS / name).write_bytes(box.seal(data, name) if box else data)
    monkeypatch.setattr(versions, "of_file", lambda *a, **k: pytest.fail("it would be downloaded"))
    assert versions.update(conn) == {"sets": 1, "images": 2, "not_compared": 2}
    assert sets(conn) == [{"a.png", "50.png"}]


def test_a_copy_from_icloud_is_looked_at_while_it_is_here(conn, tmp_path, monkeypatch):
    out = tmp_path / "out"
    save(out, "a.png", picture(1), swap_graph())
    scan(conn, out)
    away = [True]
    conn.execute("DELETE FROM image_looks")
    conn.execute("UPDATE images SET status='cloud_only'")
    monkeypatch.setattr(versions, "is_dataless", lambda st: away[0])
    assert versions.update(conn)["not_compared"] == 1
    assert indexer.arrived(conn, [1]) == [1]
    look = conn.execute("SELECT origin, run FROM image_looks").fetchone()
    assert look["origin"] == "file" and re.fullmatch(r"[0-9a-f]{32}", look["run"])


def test_a_file_that_left_again_is_never_opened(conn, tmp_path, monkeypatch):
    out = tmp_path / "out"
    save(out, "a.png", picture(1))
    scan(conn, out)
    conn.execute("DELETE FROM image_looks")
    monkeypatch.setattr(versions, "is_dataless", lambda st: True)
    monkeypatch.setattr(versions, "of_file", lambda *a, **k: pytest.fail("it would be downloaded"))
    versions.update(conn)
    assert conn.execute("SELECT COUNT(*) FROM image_looks").fetchone()[0] == 0


def test_a_damaged_file_or_an_endless_workflow_is_only_skipped(tmp_path, monkeypatch):
    import struct
    import time
    import zlib

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    good = io.BytesIO()
    picture(1, (64, 64)).save(good, "PNG")
    raw = good.getvalue()
    odd = tmp_path / "odd.png"
    odd.write_bytes(raw[:33] + chunk(b"eXIf", b"II*\0") + raw[33:])
    assert set(versions.of_file(str(odd))) == {"origin", "run", "aspect", "look"}
    monkeypatch.setattr(versions, "look", lambda im: 1 / 0)
    assert versions.of_file(str(odd))["look"] == b""

    huge = tmp_path / "huge.png"
    huge.write_bytes(raw[:8] + chunk(b"IHDR", struct.pack(">IIBBBBB", 2**32 - 1, 2**32 - 1, 8, 2, 0, 0, 0)) + raw[33:])
    assert workflow._png_text(huge)[:2] == (None, None)

    monkeypatch.setattr(workflow, "MAX_SECONDS", 0.2)
    slow = {str(n): {"class_type": "L", "inputs": {f"m{i}": "x" + "_fp8" * 250 + ".safetensors" for i in range(900)}} for n in range(200)}
    started = time.monotonic()
    assert workflow.run_key(slow) is None and time.monotonic() - started < 5
