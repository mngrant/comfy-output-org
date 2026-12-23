import json
import os
import shutil
import signal
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

import pytest
from conftest import make_png, swap_graph

from imageorg import calibrate, cli, common, db, indexer, organize, sidecar
from imageorg.common import EngineError

never = lambda: False


def scan(conn, *paths, sources=()):
    return indexer.index(conn, [str(p) for p in paths], [str(s) for s in sources], False, never)


def images(conn):
    return {r["filename"]: r for r in conn.execute("SELECT * FROM images")}


def test_index_is_recursive_and_incremental(conn, tmp_path):
    out = tmp_path / "out"
    make_png(out / "a/b/swap_1.png", swap_graph())
    make_png(out / "plain.png")
    (out / "broken.png").write_bytes(b"not an image")
    make_png(out / ".hidden/x.png")
    assert scan(conn, out)["added"] == 3
    assert scan(conn, out)["unchanged"] == 3
    im = images(conn)
    assert im["swap_1.png"]["has_workflow"] == 1 and im["broken.png"]["has_workflow"] == 0


def test_finder_move_keeps_review(conn, tmp_path):
    p = make_png(tmp_path / "out/swap_1.png", swap_graph())
    scan(conn, tmp_path / "out")
    iid = images(conn)["swap_1.png"]["id"]
    conn.execute("INSERT INTO reviews(image_id,decision,reviewed_at) VALUES (?,?,0)", (iid, "keep"))
    (tmp_path / "out/new").mkdir()
    p.rename(tmp_path / "out/new/renamed.png")
    c = scan(conn, tmp_path / "out")
    assert (c["moved"], c["added"], c["missing"]) == (1, 0, 0)
    assert images(conn)["renamed.png"]["id"] == iid
    assert conn.execute("SELECT decision FROM reviews WHERE image_id=?", (iid,)).fetchone()[0] == "keep"


def test_changed_pixels_drop_old_grade(conn, tmp_path):
    p = make_png(tmp_path / "out/a.png")
    scan(conn, tmp_path / "out")
    iid = images(conn)["a.png"]["id"]
    conn.execute("INSERT INTO analyses(image_id,engine_version,analyzed_at,grade) VALUES (?,'x',0,90)", (iid,))
    make_png(p, color=(1, 2, 3))
    os.utime(p, (1, 1))
    assert scan(conn, tmp_path / "out")["updated"] == 1
    assert not conn.execute("SELECT 1 FROM analyses").fetchone()


def test_missing_and_unavailable_root(conn, tmp_path):
    p = make_png(tmp_path / "out/a.png")
    scan(conn, tmp_path / "out")
    p.unlink()
    assert scan(conn, tmp_path / "out")["missing"] == 1
    with pytest.raises(EngineError):
        scan(conn, tmp_path / "unplugged")


def test_nested_roots_share_one_library(conn, tmp_path):
    make_png(tmp_path / "out/x/a.png")
    scan(conn, tmp_path / "out/x")
    scan(conn, tmp_path / "out")
    scan(conn, tmp_path / "out/x")
    assert len(images(conn)) == 1
    assert [r["path"] for r in conn.execute("SELECT path FROM roots")] == [os.path.realpath(tmp_path / "out")]


def test_cloud_only_files_are_never_opened(conn, tmp_path, monkeypatch):
    make_png(tmp_path / "out/a.png")
    monkeypatch.setattr(indexer, "is_dataless", lambda st: True)
    monkeypatch.setattr(indexer, "sha256_file", lambda p: pytest.fail("read a cloud-only file"))
    monkeypatch.setattr(indexer.workflow, "read_embedded", lambda p: pytest.fail("read a cloud-only file"))
    assert scan(conn, tmp_path / "out")["cloud_only"] == 1
    assert images(conn)["a.png"]["status"] == "cloud_only"


def src(conn, role="face"):
    return conn.execute("SELECT * FROM image_sources WHERE role=?", (role,)).fetchone()


def test_source_found_copied_and_survives_deletion(conn, tmp_path):
    make_png(tmp_path / "out/swap_1.png", swap_graph())
    face = make_png(tmp_path / "people/jane_doe_face.png", color=(9, 9, 9))
    scan(conn, tmp_path / "out")
    assert src(conn)["match_status"] == "missing"
    scan(conn, tmp_path / "out", sources=[tmp_path / "people"])
    s = src(conn)
    assert s["match_status"] == "found" and str(common.home() / "sources") in s["resolved_path"]
    face.unlink()
    make_png(tmp_path / "out/swap_2.png", swap_graph(seed=8))
    scan(conn, tmp_path / "out")
    assert {r[0] for r in conn.execute("SELECT match_status FROM image_sources WHERE role='face'")} == {"found"}
    assert images(conn)["swap_1.png"]["subject"] == "Jane Doe"


def test_source_named_by_its_contents_is_found_under_its_real_name(conn, tmp_path, monkeypatch):
    """Comfy Cloud calls every file by its SHA-256."""
    face = make_png(tmp_path / "people/jane_doe_face.png", color=(9, 9, 9))
    make_png(tmp_path / "people/other.png", color=(1, 2, 3))
    sha = indexer.sha256_file(face)
    make_png(tmp_path / "out/a.png", swap_graph(face=f"{sha}.jpg"))
    scan(conn, tmp_path / "out")
    assert src(conn)["match_status"] == "missing"
    scan(conn, tmp_path / "out", sources=[tmp_path / "people"])
    s = src(conn)
    assert (s["match_status"], s["sha256"]) == ("found", sha) and str(common.home() / "sources") in s["resolved_path"]
    assert conn.execute("SELECT path FROM source_files WHERE sha256=?", (sha,)).fetchone()[0] == os.path.realpath(face)
    row = images(conn)["a.png"]
    assert row["subject"] == "Jane Doe" and row["source_label"].startswith("Jane Doe")

    read = []
    real = indexer.sha256_file
    monkeypatch.setattr(indexer, "sha256_file", lambda p: read.append(os.path.basename(p)) or real(p))
    make_png(tmp_path / "out/b.png", swap_graph(face=f"{'0' * 64}.jpg"))
    make_png(tmp_path / "people/new.png", color=(4, 5, 6))
    scan(conn, tmp_path / "out")
    assert "new.png" in read and "jane_doe_face.png" not in read
    read.clear()
    scan(conn, tmp_path / "out")
    assert read == []                                    # nothing is read twice, even while one is still missing
    assert images(conn)["b.png"]["source_label"].startswith("0" * 24)


def test_library_from_before_source_files_is_completed(tmp_path):
    from imageorg import db

    db.connect(tmp_path / "l.sqlite").execute("DROP TABLE source_files")
    assert db.connect(tmp_path / "l.sqlite").execute("SELECT count(*) FROM source_files").fetchone()[0] == 0


def test_two_different_files_with_one_name_is_ambiguous(conn, tmp_path):
    make_png(tmp_path / "out/swap_1.png", swap_graph())
    make_png(tmp_path / "p/1/jane_doe_face.png", color=(1, 1, 1))
    make_png(tmp_path / "p/2/jane_doe_face.png", color=(2, 2, 2))
    scan(conn, tmp_path / "out", sources=[tmp_path / "p"])
    assert src(conn)["match_status"] == "ambiguous" and src(conn)["resolved_path"] is None


def test_generic_name_replaced_after_output_is_not_trusted(conn, tmp_path):
    p = make_png(tmp_path / "out/swap_1.png", swap_graph(face="image.png"))
    make_png(tmp_path / "p/image.png", color=(1, 1, 1))
    scan(conn, tmp_path / "out")
    conn.execute("UPDATE images SET created_at=created_at-9999")
    indexer.resolve_sources(conn, False)
    scan(conn, tmp_path / "out", sources=[tmp_path / "p"])
    assert src(conn)["match_status"] == "ambiguous", p


# ---------- organize ----------

@pytest.fixture
def library(conn, tmp_path):
    out = tmp_path / "out"
    for i in range(3):
        make_png(out / f"run{i}/swap_1.png", swap_graph(seed=i), color=(i, 0, 0))
    (out / "run0/swap_1.txt").write_text("caption")
    scan(conn, out)
    for r in images_all(conn):
        sidecar.write(conn, r["id"], "beside")
    return out


def images_all(conn):
    return conn.execute("SELECT * FROM images ORDER BY path").fetchall()


def do_plan(conn, tmp_path, dest, template="{subject}/{model}"):
    p = organize.plan(conn, template, str(dest), [r["id"] for r in images_all(conn)])
    f = tmp_path / "plan.json"
    f.write_text(json.dumps(p))
    return p, str(f)


def test_plan_changes_nothing_and_apply_then_undo_restores(conn, tmp_path, library):
    before = sorted(str(p) for p in library.rglob("*") if p.is_file())
    dest = tmp_path / "sorted"
    dest.mkdir()
    p, f = do_plan(conn, tmp_path, dest)
    assert before == sorted(str(x) for x in library.rglob("*") if x.is_file())
    assert len(p["moves"]) == 3 and p["conflicts"] == 2
    r = organize.apply(conn, f, never)
    assert (r["moved"], r["failed"]) == (3, 0)
    folder = dest / "Jane Doe/qwen-image-edit-2511"
    assert sorted(x.name for x in folder.glob("*.png")) == ["swap_1 (2).png", "swap_1 (3).png", "swap_1.png"]
    assert len(list(folder.glob("*.imageorg.json"))) == 3 and len(list(folder.glob("*.txt"))) == 1
    assert all(os.path.exists(x["path"]) for x in images_all(conn))
    assert scan(conn, dest)["unchanged"] == 3
    organize.undo(conn, None)
    assert before == sorted(str(x) for x in library.rglob("*") if x.is_file())
    assert all(os.path.exists(x["path"]) for x in images_all(conn))


@pytest.fixture
def cloud(monkeypatch):
    """Pretend iCloud. Files in `away` are placeholders until they are asked for."""
    class Cloud:
        away, asked, offline = set(), [], False

    def start(path):
        Cloud.asked.append(os.path.basename(path))
        if not Cloud.offline:
            Cloud.away.discard(os.stat(path).st_ino)

    Cloud.away, Cloud.asked, Cloud.offline = set(), [], False
    fake = lambda st: st.st_ino in Cloud.away
    monkeypatch.setattr(organize, "is_dataless", fake)
    monkeypatch.setattr(indexer, "is_dataless", fake)
    monkeypatch.setattr(organize, "_start_download", start)
    monkeypatch.setattr(organize, "_download_problem", lambda p: None)
    monkeypatch.setattr(organize, "_PAUSE", 0.001)
    monkeypatch.setattr(organize, "_PATIENCE", 0.05)
    return Cloud


def cloud_library(conn, tmp_path, cloud, count=12):
    drive = tmp_path / "Library/Mobile Documents/com~apple~CloudDocs"
    for n in range(count):
        cloud.away.add(make_png(drive / f"out/a{n}.png", swap_graph(seed=n)).stat().st_ino)
    scan(conn, drive / "out")
    assert {r["status"] for r in images_all(conn)} == {"cloud_only"}
    return drive


def test_moving_out_of_icloud_downloads_reads_and_can_be_undone(conn, tmp_path, cloud):
    drive = cloud_library(conn, tmp_path, cloud)
    pictures = tmp_path / "Pictures"
    make_png(pictures / "private.png")
    make_png(pictures / "Photos Library.photoslibrary/originals/x.png")
    _, f = do_plan(conn, tmp_path, pictures, "Work/{date}")
    assert not cloud.asked                                       # a preview downloads nothing
    assert organize.apply(conn, f, never)["moved"] == 12
    rows = images_all(conn)
    assert all(r["status"] == "present" and r["sha256"] and r["seed"] is not None for r in rows)
    assert all(str(pictures / "Work") in r["path"] and os.path.getsize(r["path"]) for r in rows)
    assert not list((drive / "out").glob("*.png"))
    # Only the new folder joins the library, not everything else in Pictures.
    assert os.path.realpath(pictures / "Work") in {r[0] for r in conn.execute("SELECT path FROM roots")}
    assert os.path.realpath(pictures) not in {r[0] for r in conn.execute("SELECT path FROM roots")}
    assert [os.path.basename(p) for p in indexer._walk(str(pictures))].count("x.png") == 0
    assert organize.undo(conn, None)["restored"] == 12 and len(list((drive / "out").glob("*.png"))) == 12


def test_moving_within_icloud_downloads_nothing(conn, tmp_path, cloud):
    drive = cloud_library(conn, tmp_path, cloud, 3)
    (drive / "sorted").mkdir()
    _, f = do_plan(conn, tmp_path, drive / "sorted", "Work")
    assert organize.apply(conn, f, never)["moved"] == 3
    assert not cloud.asked and {r["status"] for r in images_all(conn)} == {"cloud_only"}


def test_placeholders_never_leave_icloud_when_it_does_not_answer(conn, tmp_path, cloud):
    drive = cloud_library(conn, tmp_path, cloud, 5)
    cloud.offline = True
    (tmp_path / "home").mkdir()
    _, f = do_plan(conn, tmp_path, tmp_path / "home", "Work")
    r = organize.apply(conn, f, never)
    assert (r["moved"], r["failed"]) == (0, 5)
    assert len(list((drive / "out").glob("*.png"))) == 5 and not (tmp_path / "home/Work").exists()
    assert len(conn.execute("SELECT * FROM roots").fetchall()) == 1
    cloud.asked.clear()
    assert organize.apply(conn, f, lambda: bool(cloud.asked)) is None  # Stop works while waiting


def test_apply_never_overwrites_a_file_that_appeared_later(conn, tmp_path, library):
    dest = tmp_path / "sorted"
    dest.mkdir()
    p, f = do_plan(conn, tmp_path, dest)
    victim = Path(p["moves"][0]["dst"])
    victim.parent.mkdir(parents=True)
    victim.write_text("precious")
    r = organize.apply(conn, f, never)
    assert victim.read_text() == "precious" and r["failed"] == 1
    assert os.path.exists(p["moves"][0]["src"])


def test_apply_rejects_paths_outside_destination(conn, tmp_path, library):
    dest = tmp_path / "sorted"
    dest.mkdir()
    p, f = do_plan(conn, tmp_path, dest)
    p["moves"][0]["dst"] = str(dest / "../escape.png")
    Path(f).write_text(json.dumps(p))
    assert organize.apply(conn, f, never)["failed"] == 1
    assert not (tmp_path / "escape.png").exists()


@pytest.mark.parametrize("bad", ["", "/", "{nope}", "../{model}", ".x/{model}"])
def test_bad_templates(bad):
    with pytest.raises(EngineError):
        organize.check_template(bad)


def test_unsafe_names_become_plain_folders():
    assert organize._safe("a/b:c*?") == "a b c"
    assert organize._safe("..") == "Unnamed"
    assert len(organize._safe("é" * 200).encode()) <= 120


def test_cross_volume_copy_is_verified(tmp_path, monkeypatch):
    class Lib:
        def renamex_np(self, *a):
            import ctypes
            import errno
            ctypes.set_errno(errno.EXDEV)
            return -1
    monkeypatch.setattr(organize, "_libc", Lib())
    a, b = tmp_path / "a", tmp_path / "b"
    a.write_text("x")
    organize.move_no_overwrite(str(a), str(b))
    assert b.read_text() == "x" and not a.exists()
    a.write_text("y")
    with pytest.raises(FileExistsError):
        organize.move_no_overwrite(str(a), str(b))
    assert (a.read_text(), b.read_text()) == ("y", "x")


def test_trash_and_undo(conn, tmp_path, library, monkeypatch):
    bin_ = tmp_path / "bin"
    bin_.mkdir()

    def fake(p):
        d = bin_ / f"{len(list(bin_.iterdir()))}-{os.path.basename(p)}"
        os.rename(p, d)
        return str(d)
    monkeypatch.setattr(organize, "trash_file", fake)
    ids = [images_all(conn)[0]["id"]]
    assert organize.trash(conn, ids, never)["trashed"] == 1
    assert images_all(conn)[0]["status"] == "trashed"
    scan(conn, library)
    assert images_all(conn)[0]["status"] == "trashed"
    assert organize.undo(conn, None)["restored"] == 1
    assert images_all(conn)[0]["status"] == "present" and os.path.exists(images_all(conn)[0]["path"])


# ---------- extra copies ----------

@pytest.fixture
def bin_(tmp_path, monkeypatch):
    folder = tmp_path / "bin"
    folder.mkdir()

    def fake(p):
        d = folder / f"{len(list(folder.iterdir()))}-{os.path.basename(p)}"
        os.rename(p, d)
        return str(d)
    monkeypatch.setattr(organize, "trash_file", fake)
    return folder


def copies_plan(conn, tmp_path, dest, ids=None):
    p = organize.plan(conn, "{family}", str(dest), ids or [r["id"] for r in images_all(conn)], True)
    f = tmp_path / "plan.json"
    f.write_text(json.dumps(p))
    return p, str(f)


@pytest.fixture
def two_folders(conn, tmp_path):
    """The same image in two output folders under different names, and one other image."""
    make_png(tmp_path / "one/a.png", swap_graph())
    make_png(tmp_path / "one/other.png", swap_graph(seed=99))
    (tmp_path / "two").mkdir()
    shutil.copy2(tmp_path / "one/a.png", tmp_path / "two/b.png")
    scan(conn, tmp_path / "one", tmp_path / "two")
    (tmp_path / "sorted").mkdir()
    return {os.path.basename(r["path"]): r["id"] for r in images_all(conn)}


def test_organize_and_remove_copies_in_one_pass(conn, tmp_path, two_folders, bin_):
    before = sorted(p for d in ("one", "two") for p in (tmp_path / d).rglob("*") if p.is_file())
    conn.execute("INSERT INTO reviews(image_id, decision, reviewed_at) VALUES (?, 'keep', 1)", (two_folders["b.png"],))
    p, f = copies_plan(conn, tmp_path, tmp_path / "sorted")
    assert [(d["image_id"], d["keep_id"]) for d in p["duplicates"]] == [(two_folders["a.png"], two_folders["b.png"])]
    assert sorted(m["image_id"] for m in p["moves"]) == sorted([two_folders["b.png"], two_folders["other.png"]])
    done = organize.apply(conn, f, never)
    assert (done["moved"], done["duplicates"], done["failed"]) == (2, 1, 0)
    assert {p.name for p in (tmp_path / "sorted").rglob("*.png")} == {"b.png", "other.png"}
    assert conn.execute("SELECT status FROM images WHERE id=?", (two_folders["a.png"],)).fetchone()[0] == "trashed"
    assert organize.undo(conn, None)["restored"] == 3
    assert sorted(p for d in ("one", "two") for p in (tmp_path / d).rglob("*") if p.is_file()) == before
    assert {r["status"] for r in images_all(conn)} == {"present"}


def test_copy_already_in_the_destination_stays(conn, tmp_path, two_folders, bin_):
    _, f = copies_plan(conn, tmp_path, tmp_path / "sorted", [two_folders["b.png"]])
    organize.apply(conn, f, never)
    p, _ = copies_plan(conn, tmp_path, tmp_path / "sorted", [two_folders["a.png"]])
    assert not p["moves"] and p["duplicates"][0]["keep_id"] == two_folders["b.png"]


def test_only_true_copies_go_to_the_trash(conn, tmp_path, two_folders, bin_):
    def left_alone():
        _, f = copies_plan(conn, tmp_path, tmp_path / "sorted")
        plan = json.loads(open(f).read())
        plan["moves"] = []
        open(f, "w").write(json.dumps(plan))
        return plan["duplicates"], organize.apply(conn, f, never)

    extra = copies_plan(conn, tmp_path, tmp_path / "sorted")[0]["duplicates"][0]
    path, keep = extra["path"], extra["keep"]
    original = open(path, "rb").read()
    with open(path, "ab") as f:  # edited after the last scan
        f.write(b"x")
    assert left_alone()[1] == {"batch_id": 1, "moved": 0, "duplicates": 0, "failed": 1}
    os.unlink(path)
    os.link(keep, path)          # one file with two names
    assert left_alone()[1]["duplicates"] == 0
    os.unlink(path)
    open(path, "wb").write(original)
    os.rename(keep, keep + ".away")  # the other copy is gone
    assert left_alone()[1]["duplicates"] == 0
    os.rename(keep + ".away", keep)
    assert os.path.exists(path) and os.path.exists(keep) and not list(bin_.iterdir())
    conn.execute("INSERT INTO source_dirs(path) VALUES (?)", (os.path.dirname(path),))
    assert left_alone()[0] == []  # source photos are never extra copies
    conn.execute("DELETE FROM source_dirs")
    assert left_alone()[1]["duplicates"] == 1 and len(list(bin_.glob("*.png"))) == 1


def test_copies_in_icloud_are_known_by_name_and_checked_after_download(conn, tmp_path, cloud, bin_):
    code = "ab" * 32
    row = {"sha256": None, "filename": f"{code}.png"}
    assert organize._content_key(row) == code
    for name in (f"{code} (1).png", f"{code} 2.png", f"{code} copy.png", f"{code} copy 3.png", f"{code}(1).png"):
        assert organize._content_key({**row, "filename": name}) == code
    for name in ("photo.png", f"{code}-upscaled.png", "ComfyUI_00001_.png"):
        assert organize._content_key({**row, "filename": name}) is None

    drive = tmp_path / "Library/Mobile Documents/com~apple~CloudDocs"
    first = make_png(drive / f"one/{code}.png", swap_graph())
    (drive / "two").mkdir()
    second = Path(shutil.copy2(first, drive / f"two/{code}.png"))
    cloud.away |= {first.stat().st_ino, second.stat().st_ino}
    scan(conn, drive / "one", drive / "two")
    (tmp_path / "sorted").mkdir()
    p, f = copies_plan(conn, tmp_path, tmp_path / "sorted")
    assert len(p["moves"]) == len(p["duplicates"]) == 1 and not cloud.asked
    cloud.offline = True  # nothing can be compared, so nothing goes to the Trash
    assert organize.apply(conn, f, never)["duplicates"] == 0 and first.exists() and second.exists()
    cloud.offline = False
    done = organize.apply(conn, copies_plan(conn, tmp_path, tmp_path / "sorted")[1], never)
    assert (done["moved"], done["duplicates"], done["failed"]) == (1, 1, 0) and len(list(bin_.glob("*.png"))) == 1


# ---------- the rest ----------

def test_sidecar_locations_and_content(conn, tmp_path, library):
    r = images_all(conn)[0]
    d = json.loads(sidecar.path_for(r["path"], "beside").read_text())
    assert d["schema"] == 1 and d["generation"]["model"] == "qwen-image-edit-2511" and d["grouping"]["subject"] == "Jane Doe"
    assert sidecar.write(conn, r["id"], "hidden") and not sidecar.write(conn, r["id"], "off")


def test_calibrate(conn, tmp_path):
    for i in range(24):
        make_png(tmp_path / f"out/{i}.png", color=(i, i, i))
    scan(conn, tmp_path / "out")
    assert calibrate.calibrate(conn)["suggested_pass_at"] is None
    for n, r in enumerate(images_all(conn)):
        keep = n % 2 == 0
        conn.execute("INSERT INTO analyses(image_id,engine_version,analyzed_at,grade,verdict) VALUES (?,'x',0,?,?)", (r["id"], 85 if keep else 40, "pass" if keep else "fail"))
        conn.execute("INSERT INTO reviews(image_id,decision,reviewed_at) VALUES (?,?,0)", (r["id"], "keep" if keep else "reject"))
    c = calibrate.calibrate(conn)
    assert (c["agreement"], c["suggested_fail_below"], c["suggested_pass_at"]) == (1.0, 41, 85)


def fake_analysis(monkeypatch, fn):
    from types import SimpleNamespace
    mod = SimpleNamespace(preflight=lambda s: None, analyze_image=fn)
    monkeypatch.setitem(sys.modules, "imageorg.analysis", mod)
    import imageorg
    monkeypatch.setattr(imageorg, "analysis", mod, raising=False)


def test_cli_analyze_saves_and_resumes(tmp_path, monkeypatch, events):
    make_png(tmp_path / "out/a.png")
    make_png(tmp_path / "out/b.png", color=(3, 3, 3))
    d = str(tmp_path / "c.sqlite")
    assert cli.main(["--db", d, "index", str(tmp_path / "out")]) == 0
    c = db.connect(d)
    c.execute("INSERT OR REPLACE INTO settings VALUES ('sidecar_location','beside')")
    c.close()
    fake_analysis(monkeypatch, lambda c, row, s, q, tell: {
        "analysis": {"grade": None if row["filename"] == "b.png" else 91, "error": "Could not grade" if row["filename"] == "b.png" else None},
        "issues": [{"category": "hands", "severity": 4, "confidence": .9, "description": "Six fingers", "detector": "vlm:hand"}]})
    events()
    assert cli.main(["--db", d, "analyze", "--all"]) == 0
    last = events()[-1]
    assert (last["event"], last["analyzed"], last["failed"]) == ("result", 1, 1)
    cli.main(["--db", d, "analyze", "--all"])
    assert events()[-1]["skipped"] == 1  # only the failure is retried
    assert Path(tmp_path / "out/a.png.imageorg.json").exists()


def test_cli_reports_plain_errors(tmp_path, events):
    assert cli.main(["--db", str(tmp_path / "c.sqlite"), "index", "/nope/nope"]) == 1
    e = events()[-1]
    assert e["event"] == "error" and "not available" in e["message"]


def test_sigterm_stops_cleanly(tmp_path):
    for i in range(400):
        make_png(tmp_path / f"out/{i}.png", swap_graph(seed=i), size=(400, 400))
    env = {**os.environ, "IMAGEORG_HOME": str(tmp_path / "home")}
    p = subprocess.Popen([sys.executable, "-m", "imageorg.cli", "index", str(tmp_path / "out")], stdout=subprocess.PIPE, text=True, env=env)
    p.stdout.readline()
    p.send_signal(signal.SIGTERM)
    out, _ = p.communicate(timeout=20)
    assert p.returncode == 0 and json.loads(out.splitlines()[-1])["event"] in ("cancelled", "result")


def test_index_speed(conn, tmp_path):
    for i in range(300):
        make_png(tmp_path / f"out/{i}.png", swap_graph(seed=i))
    t = time.time()
    scan(conn, tmp_path / "out")
    assert time.time() - t < 10


def test_remove_folder_leaves_files(conn, tmp_path, events):
    p = make_png(tmp_path / "out/a.png")
    d = str(tmp_path / "r.sqlite")
    cli.main(["--db", d, "index", str(tmp_path / "out"), "--source-dir", str(tmp_path / "out")])
    assert cli.main(["--db", d, "remove-folder", str(tmp_path / "out")]) == 0
    assert events()[-1]["images"] == 1 and p.exists()
    assert cli.main(["--db", d, "remove-folder", str(tmp_path / "out"), "--source"]) == 0
    assert cli.main(["--db", d, "remove-folder", str(tmp_path / "out")]) == 1


def test_new_rules_reach_earlier_grades_once(conn, tmp_path):
    make_png(tmp_path / "out/a.png", swap_graph())
    scan(conn, tmp_path / "out")
    iid = images_all(conn)[0]["id"]
    thumb = {"category": "hands", "severity": 5, "confidence": 1.0, "description": "No thumb: the thumb is missing.", "box": None}
    raw = {"full": {"issues": []}, "crops": [{"kind": "hand", "box": [0, 0, 1, 1], "answer": {"hands": [{"fingers_visible": 4, "partly_hidden": False}], "issues": [thumb]}}]}
    cli.save_analysis(conn, iid, {"analysis": {"model": "m", "grade": 18, "letter": "F", "verdict": "fail", "raw_json": json.dumps(raw)},
                                  "issues": [{**thumb, "detector": "vlm:hand"}, {"category": "blur", "severity": 1, "confidence": 0.6, "description": "Soft.", "detector": "vision"}]})
    conn.execute("UPDATE images SET has_likeness_transfer=0, positive_prompt='Keep her face identical, on a red bicycle'")
    assert cli.apply_rules(conn) == 1 and cli.apply_rules(conn) == 0
    a = conn.execute("SELECT * FROM analyses").fetchone()
    assert a["verdict"] == "pass" and "not been compared" in a["likeness_reason"]
    assert [r[0] for r in conn.execute("SELECT description FROM issues")] == ["Soft."]
    assert images_all(conn)[0]["has_likeness_transfer"] == 1


def test_regrade_applies_new_marks(conn, tmp_path, events):
    make_png(tmp_path / "out/a.png")
    d = str(tmp_path / "g.sqlite")
    cli.main(["--db", d, "index", str(tmp_path / "out")])
    c = db.connect(d)
    iid = c.execute("SELECT id FROM images").fetchone()[0]
    cli.save_analysis(c, iid, {"analysis": {"grade": 98, "letter": "A", "verdict": "pass", "likeness_cosine": 0.45, "likeness_verdict": "review", "likeness_score": 70}, "issues": []})
    c.execute("INSERT INTO settings VALUES ('likeness_fail_cosine','0.48')")
    assert cli.main(["--db", d, "regrade"]) == 0
    r = c.execute("SELECT * FROM analyses").fetchone()
    assert r["likeness_verdict"] == "fail" and r["verdict"] != "pass" and r["grade"] < 98
    c.execute("UPDATE settings SET value='0.2'")
    c.execute("INSERT INTO settings VALUES ('likeness_pass_cosine','0.4')")
    cli.main(["--db", d, "regrade"])
    r = c.execute("SELECT * FROM analyses").fetchone()
    assert (r["likeness_verdict"], r["verdict"], r["grade"]) == ("pass", "pass", 98.0)
    c.close()


def test_cloud_probe_tells_partial_from_full(conn, tmp_path, monkeypatch):
    from imageorg import cloudprobe
    from imageorg.common import EngineError
    f = tmp_path / "a.png"
    f.write_bytes(b"\x89PNG\r\n\x1a\n" + b"0000tEXtprompt\0{}" + b"x" * 400_000)
    with pytest.raises(EngineError):
        cloudprobe.probe(conn, str(f), settle=0)  # already on this Mac
    for later, works in ((True, True), (False, False)):
        states = iter([{"icloud_only": True, "bytes_on_disk": 0}, {"icloud_only": later, "bytes_on_disk": 0 if later else 500_000}])
        monkeypatch.setattr(cloudprobe, "_state", lambda p, s=states: next(s))
        r = cloudprobe.probe(conn, str(f), settle=0)
        assert r["partial_read_works"] is works and r["workflow_in_first_part"] and r["read_bytes"] == cloudprobe.HEAD


def test_odd_workflow_values_do_not_stop_the_folder(conn, tmp_path):
    bad = swap_graph(prompt="broken \ud800 text")
    bad["20"] = {"class_type": "PrimitiveInt", "inputs": {"value": 10**400}}
    make_png(tmp_path / "in" / "bad.png", bad)
    make_png(tmp_path / "in" / "good.png", swap_graph())
    scan(conn, tmp_path / "in")
    found = images(conn)
    assert set(found) == {"bad.png", "good.png"} and found["bad.png"]["steps"] is None
    assert found["bad.png"]["positive_prompt"] == "broken ? text"


def test_one_image_that_cannot_be_saved_is_skipped(conn, tmp_path, monkeypatch, events):
    for n in ("a", "b", "c"):
        make_png(tmp_path / "in" / f"{n}.png", swap_graph(), color=(ord(n), 0, 0))
    real = indexer._store

    def store(conn, rec, *a):
        if rec["filename"] == "b.png":
            real(conn, dict(rec), *a)
            raise OverflowError
        return real(conn, rec, *a)

    monkeypatch.setattr(indexer, "_store", store)
    scan(conn, tmp_path / "in")
    assert set(images(conn)) == {"a.png", "c.png"}
    assert any(e["event"] == "warning" and e["path"].endswith("b.png") for e in events())


@pytest.mark.parametrize("location", ["beside", "hidden"])
def test_sidecar_never_writes_through_a_planted_link(conn, tmp_path, location):
    image = make_png(tmp_path / "in" / "a.png", swap_graph())
    scan(conn, tmp_path / "in")
    victim = tmp_path / "victim"
    iid = images(conn)["a.png"]["id"]
    if location == "beside":
        victim.write_text("keep me")
        (image.parent / ".a.png.imageorg.json.part").symlink_to(victim)
        assert sidecar.write(conn, iid, location)
        assert sidecar.path_for(image, location).stat().st_mode == image.stat().st_mode  # same access as any new file
        assert victim.read_text() == "keep me" and json.loads(sidecar.path_for(image, location).read_text())["schema"] == 1
    else:
        victim.mkdir()
        (image.parent / ".imageorg").symlink_to(victim)
        with pytest.raises(OSError):
            sidecar.write(conn, iid, location)
        assert not list(victim.iterdir())
    assert not [p for p in image.parent.iterdir() if p.name.startswith(".imageorg-")]


def test_move_to_another_disk_ignores_a_planted_link(tmp_path, monkeypatch):
    import errno
    src, dst, victim = tmp_path / "a.png", tmp_path / "out" / "a.png", tmp_path / "victim"
    dst.parent.mkdir()
    src.write_bytes(b"picture")
    victim.write_bytes(b"keep me")
    (dst.parent / ".a.png.part").symlink_to(victim)

    class Libc:
        @staticmethod
        def renamex_np(*a):
            return -1

    monkeypatch.setattr(organize, "_libc", Libc)
    monkeypatch.setattr(organize.ctypes, "get_errno", lambda: errno.EXDEV)
    organize.move_no_overwrite(str(src), str(dst))
    assert dst.read_bytes() == b"picture" and not src.exists() and victim.read_bytes() == b"keep me"
    assert not [p for p in dst.parent.iterdir() if p.name.startswith(".imageorg-")]


def test_grade_is_saved_even_if_the_app_has_closed(tmp_path, monkeypatch, events):
    make_png(tmp_path / "out/a.png")
    d = str(tmp_path / "c.sqlite")
    assert cli.main(["--db", d, "index", str(tmp_path / "out")]) == 0

    def fn(c, row, s, q, tell):
        tell(kind="open")
        return {"analysis": {"grade": 91, "error": None}, "issues": []}

    def closed(event, **fields):
        if event == "live":
            raise BrokenPipeError

    fake_analysis(monkeypatch, fn)
    monkeypatch.setattr(cli, "emit", closed)
    cli.main(["--db", d, "analyze", "--all"])
    assert sqlite3.connect(d).execute("SELECT grade FROM analyses").fetchone()[0] == 91


def test_queue_can_be_edited_while_it_runs(tmp_path, monkeypatch, events):
    for n in range(5):
        make_png(tmp_path / f"out/{n}.png", color=(n, n, n))
    d, queue, seen = str(tmp_path / "c.sqlite"), tmp_path / "queue.txt", []
    assert cli.main(["--db", d, "index", str(tmp_path / "out")]) == 0
    ids = {n: i for i, n in sqlite3.connect(d).execute("SELECT id, filename FROM images")}
    lists = {"0.png": ["0", "2", "3", "1"],  # 3 is added and 1 goes last
             "2.png": ["1"],                 # 3 is taken out again
             "1.png": None}                  # a list that can't be read changes nothing

    def write(names):
        queue.write_text("" if names is None else "\n".join(str(ids[f"{n}.png"]) for n in names))

    def fn(c, row, s, q, tell):
        seen.append(row["filename"])
        if (names := lists[row["filename"]]) is None:
            queue.unlink()
        else:
            write(names)
        return {"analysis": {"grade": 91, "error": None}, "issues": []}

    fake_analysis(monkeypatch, fn)
    write(["0", "1", "2"])
    events()
    assert cli.main(["--db", d, "analyze", "--ids-file", str(queue), "--follow"]) == 0
    got = events()
    assert seen == ["0.png", "2.png", "1.png"]
    assert [(e["done"], e["total"]) for e in got if e["event"] == "progress"] == [(1, 4), (2, 3), (3, 3)]
    assert got[-1]["analyzed"] == 3
