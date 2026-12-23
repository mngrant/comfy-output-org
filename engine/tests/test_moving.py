"""The library's place, copying it, and moving sidecars to the Trash."""
import json
import os
import shutil
import sqlite3
from pathlib import Path

import pytest
from conftest import make_png, swap_graph

from imageorg import cli, common, db, indexer, organize, relocate, sidecar, tidy
from imageorg.common import EngineError

never = lambda: False


def moved(folder, id="test"):
    """What the app leaves after a move: a record in the usual place and an id beside the library."""
    common.home().mkdir(parents=True, exist_ok=True)
    (common.home() / "library.json").write_text(json.dumps({"version": 2, "id": id, "folder": str(folder)}))


def placed(conn, folder, opens_at=None):
    folder.mkdir(parents=True)
    relocate.copy(conn, folder, opens_at or folder, never)
    (folder / "library-id").write_text("test\n")
    moved(folder)


@pytest.fixture
def plain(tmp_path):
    """A plain library in its usual place, with a source photo copy, a grade and a review."""
    make_png(tmp_path / "people/jane_doe_face.png", color=(9, 9, 9))
    for n in range(3):
        make_png(tmp_path / f"out/swap_{n}.png", swap_graph(seed=n), color=(n, 0, 0))
    conn = db.connect()
    indexer.index(conn, [str(tmp_path / "out")], [str(tmp_path / "people")], False, never)
    for (iid,) in conn.execute("SELECT id FROM images").fetchall():
        conn.execute("INSERT INTO analyses(image_id,engine_version,analyzed_at,grade,letter,verdict,summary) VALUES (?,'x',1.25,71.5,'C','review','Fine')", (iid,))
        conn.execute("INSERT INTO issues(image_id,category,severity,description,detector) VALUES (?,'hands',3,'Six fingers','vlm:hand')", (iid,))
        conn.execute("INSERT INTO reviews(image_id,decision,rating,notes,reviewed_at) VALUES (?,'keep',4,'Good light',0)", (iid,))
    yield conn
    conn.close()


def dump(path):
    c = sqlite3.connect(path)
    try:
        return list(c.iterdump())
    finally:
        c.close()


# ---------- a library in another folder ----------

@pytest.mark.parametrize("args", [["regrade"], ["analyze", "--all"], ["init"]])
def test_an_absent_library_is_explained_and_nothing_is_created(tmp_path, events, args):
    folder = tmp_path / "Volumes/Private/Library"
    moved(folder)
    for a in (args, ["--db", str(folder / "library.sqlite"), *args]):
        assert cli.main(a) == 1
        assert "isn't open" in events()[-1]["message"]
    assert [p.name for p in common.home().iterdir()] == ["library.json"] and not (tmp_path / "Volumes").exists()


def test_a_folder_with_no_library_or_another_one_is_not_used(tmp_path, plain, events):
    folder = tmp_path / "moved"
    placed(plain, folder)
    assert cli.main(["regrade"]) == 0
    (folder / "library-id").write_text("another")
    assert cli.main(["regrade"]) == 1 and "isn't open" in events()[-1]["message"]
    (folder / "library-id").write_text("test")
    (folder / "library.sqlite").unlink()
    assert cli.main(["init"]) == 1 and not (folder / "library.sqlite").exists()


@pytest.mark.parametrize("text", ["", "{", "[]", '{"version": 2}', '{"version": 2, "id": "x", "folder": ""}', '{"version": 1, "id": "x", "container": "/x"}', '{"version": 9, "id": "x", "folder": "/x"}'])
def test_a_damaged_record_never_falls_back_to_the_usual_place(text):
    common.home().mkdir(parents=True)
    (common.home() / "library.json").write_text(text)
    with pytest.raises(EngineError):
        db.connect()
    assert not (common.home() / "library.sqlite").exists()


def test_previews_go_along_and_never_stop_a_move(tmp_path, plain, events):
    here, to = common.library() / relocate.PREVIEWS, tmp_path / "moved"
    here.mkdir()
    for name in ("1-5250.heic", "2-5250c.heic", "3-1.heic", "half.tmp", "mine.txt"):
        (here / name).write_bytes(name.encode())
    (here / "3-1.heic").chmod(0)
    to.mkdir()
    assert relocate.copy(plain, to, to, never)
    assert {p.name: p.read_bytes() for p in (to / relocate.PREVIEWS).iterdir()} == {n: n.encode() for n in ("1-5250.heic", "2-5250c.heic")}
    (to / relocate.PREVIEWS / "1-5250.heic").unlink()
    assert relocate.check(plain, to, to, never)  # they can be made again, so they aren't compared
    assert all(e["done"] <= e["total"] for e in events() if e["event"] == "progress")


def test_source_copies_go_with_the_library(tmp_path, plain):
    to = tmp_path / "moved"
    placed(plain, to)
    plain.close()
    make_png(tmp_path / "people/ana_smith_face.png", color=(8, 8, 8))
    make_png(tmp_path / "out/new.png", swap_graph(face="ana_smith_face.png"))
    before = set(os.listdir(common.home() / "sources"))
    conn = db.connect()
    indexer.index(conn, [str(tmp_path / "out")], [str(tmp_path / "people")], False, never)
    paths = {r[0] for r in conn.execute("SELECT resolved_path FROM image_sources WHERE match_status='found'")}
    assert len(paths) == 2 and all(p.startswith(str(to / "sources")) and os.path.exists(p) for p in paths)
    assert set(os.listdir(common.home() / "sources")) == before
    conn.close()


def test_a_drive_pulled_out_during_work_is_explained(tmp_path, plain, events, monkeypatch):
    to = tmp_path / "moved"
    placed(plain, to)

    def pulled(*_):
        shutil.move(to, tmp_path / "gone")
        raise relocate.sqlite3.OperationalError("disk I/O error")

    monkeypatch.setattr(cli.relocate, "settle", pulled)
    assert cli.main(["init"]) == 1 and "was closed" in events()[-1]["message"]
    assert not to.exists()


# ---------- copying and checking ----------

def test_copy_is_complete_and_the_original_is_untouched(tmp_path, plain):
    to, after = tmp_path / "to", tmp_path / "later"
    to.mkdir()
    db_file = common.home() / "library.sqlite"
    before = dump(db_file)
    done = relocate.copy(plain, to, after, never)
    assert (done["images"], done["reviews"], done["source_photos"]) == (3, 3, 1)
    assert dump(db_file) == before
    assert relocate.check(plain, to, after)["images"] == 3
    name = os.listdir(common.home() / "sources")[0]
    copied = sqlite3.connect(to / "library.sqlite")
    assert {r[0] for r in copied.execute("SELECT resolved_path FROM image_sources WHERE match_status='found'")} == {f"{after}/sources/{name}"}
    assert copied.execute("PRAGMA user_version").fetchone()[0] == db.SCHEMA_VERSION
    copied.close()


@pytest.mark.parametrize("harm", ["row", "value", "photo", "no photo", "extra photo", "file"])
def test_a_copy_that_differs_is_refused(tmp_path, plain, harm):
    to = tmp_path / "to"
    to.mkdir()
    relocate.copy(plain, to, to, never)
    photo = next((to / "sources").iterdir())
    if harm in ("row", "value"):
        c = sqlite3.connect(to / "library.sqlite")
        c.execute("DELETE FROM reviews WHERE image_id=1" if harm == "row" else "UPDATE reviews SET notes='Bad light' WHERE image_id=1")
        c.commit()
        c.close()
    elif harm == "photo":
        photo.write_bytes(photo.read_bytes()[:-1] + b"x")
    elif harm == "no photo":
        photo.unlink()
    elif harm == "extra photo":
        (to / "sources/other.png").write_bytes(b"x")
    else:
        (to / "library.sqlite").write_bytes(b"not a database, only text" * 400)
    with pytest.raises(EngineError):
        relocate.check(plain, to, to)


def test_copy_stops_when_asked_and_never_replaces_a_library(tmp_path, plain):
    to = tmp_path / "to"
    to.mkdir()
    assert relocate.copy(plain, to, to, lambda: True) is None
    (to / "library.sqlite").write_bytes(b"something")
    with pytest.raises(EngineError, match="already"):
        relocate.copy(plain, to, to, never)
    assert (to / "library.sqlite").read_bytes() == b"something"


def test_a_change_made_while_it_is_copied_is_noticed(tmp_path, plain, monkeypatch):
    to = tmp_path / "to"
    to.mkdir()
    real = relocate.shutil.copyfile

    def copyfile(a, b):
        other = sqlite3.connect(common.home() / "library.sqlite")
        other.execute("UPDATE reviews SET rating=1")
        other.commit()
        other.close()
        return real(a, b)

    monkeypatch.setattr(relocate.shutil, "copyfile", copyfile)
    with pytest.raises(EngineError, match="doesn't match"):
        relocate.copy(plain, to, to, never)


def test_it_can_be_copied_while_the_app_keeps_others_from_saving(tmp_path, plain):
    to = tmp_path / "to"
    to.mkdir()
    app = sqlite3.connect(common.home() / "library.sqlite", isolation_level=None)
    app.execute("BEGIN IMMEDIATE")
    assert relocate.copy(plain, to, to, never)["images"] == 3
    app.close()


def test_a_full_disk_is_explained(tmp_path, plain, monkeypatch):
    to = tmp_path / "to"
    to.mkdir()

    def full(*_):
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(relocate.shutil, "copyfile", full)
    with pytest.raises(EngineError, match="space"):
        relocate.copy(plain, to, to, never)


def test_a_library_whose_folder_was_moved_finds_its_source_copies(tmp_path, plain):
    placed(plain, tmp_path / "moved", opens_at=Path("/Volumes/Old name/Library"))
    assert cli.main(["init"]) == 0
    conn = db.connect()
    assert all(os.path.exists(r[0]) for r in conn.execute("SELECT resolved_path FROM image_sources WHERE match_status='found'"))
    conn.close()


def test_commands_from_the_app(tmp_path, plain, events):
    to = tmp_path / "to"
    to.mkdir()
    events()
    assert cli.main(["copy-library", "--to", str(to), "--opens-at", str(to)]) == 0
    got = events()
    assert got[-1]["event"] == "result" and got[-1]["images"] == 3 and any(e["event"] == "progress" for e in got)
    assert cli.main(["check-library", "--to", str(to), "--opens-at", str(to)]) == 0
    assert events()[-1]["images"] == 3


# ---------- sidecars ----------

def test_new_libraries_save_no_sidecars_and_older_ones_carry_on(tmp_path):
    conn = db.connect(tmp_path / "new.sqlite")
    assert db.settings(conn)["sidecar_location"] == "off"
    conn.execute("DELETE FROM settings")
    conn.close()
    conn = db.connect(tmp_path / "new.sqlite")  # made before this setting was written
    assert db.settings(conn)["sidecar_location"] == "beside"
    conn.close()


@pytest.fixture
def bin_(tmp_path, monkeypatch):
    folder = tmp_path / "bin"
    folder.mkdir()

    def trash(path):
        dst = folder / f"{len(list(folder.iterdir()))}-{os.path.basename(path)}"
        shutil.move(path, dst)
        return str(dst)

    monkeypatch.setattr(tidy, "trash_file", trash)
    return folder


def ids(conn):
    return [r[0] for r in conn.execute("SELECT id FROM images ORDER BY filename")]


def notes(events):
    return {os.path.basename(e["path"]): e["message"] for e in events() if e["event"] == "warning"}


def test_matching_sidecars_go_to_the_trash_from_both_places(tmp_path, plain, bin_, events):
    a, b, c = ids(plain)
    sidecar.write(plain, a, "beside")
    sidecar.write(plain, b, "hidden")
    sidecar.write(plain, b, "beside")
    images = sorted(p for p in (tmp_path / "out").glob("*.png"))
    assert tidy.count(plain, never) == {"found": 3} and not list(bin_.iterdir())
    assert tidy.trash_sidecars(plain, never) == {"found": 3, "trashed": 3, "kept": 0}
    assert len(list(bin_.iterdir())) == 3 and not list((tmp_path / "out").rglob("*.imageorg.json"))
    assert sorted((tmp_path / "out").glob("*.png")) == images and not (tmp_path / "out/.imageorg").exists()
    assert not notes(events)


@pytest.mark.parametrize("change, word", [
    (lambda d: d["review"].update(notes="Something only written here"), "notes"),
    (lambda d: d["review"].update(rating=5), "rating"),
    (lambda d: d["review"].update(decision="reject"), "decision"),
    (lambda d: d["grouping"].update(subject="Someone Else"), "subject"),
    (lambda d: d["analysis"].update(grade=12), "grade"),
    (lambda d: d["analysis"]["issues"].append({"category": "eyes"}), "grade"),
    (lambda d: d["generation"].update(positive_prompt="Another prompt"), "prompt"),
    (lambda d: d["image"].update(sha256="0" * 64), "image"),
    (lambda d: d["sources"].clear() or d["sources"].append({"filename": "x.png", "role": "face"}), "source"),
    (lambda d: d.update(extra="Something new"), "doesn’t know"),
    (lambda d: d["review"].update(extra="Something new"), "decision"),
])
def test_a_sidecar_that_says_something_else_stays(tmp_path, plain, bin_, events, change, word):
    iid = ids(plain)[0]
    sidecar.write(plain, iid, "beside")
    f = tmp_path / "out/swap_0.png.imageorg.json"
    d = json.loads(f.read_text())
    change(d)
    f.write_text(json.dumps(d))
    text = f.read_text()
    assert tidy.trash_sidecars(plain, never) == {"found": 1, "trashed": 0, "kept": 1}
    assert f.read_text() == text and word in notes(events)[f.name]


def test_details_worked_out_again_later_do_not_count_as_different(tmp_path, plain, bin_):
    iid = ids(plain)[0]
    plain.execute("DELETE FROM reviews WHERE image_id=?", (iid,))
    sidecar.write(plain, iid, "beside")
    plain.execute("UPDATE images SET prompt_group=99, prompt_label='x', source_label='y', subject='Renamed' WHERE id=?", (iid,))
    assert tidy.trash_sidecars(plain, never)["trashed"] == 1


def test_a_sidecar_that_moved_with_a_renamed_image_still_matches(tmp_path, plain, bin_):
    iid = ids(plain)[0]
    sidecar.write(plain, iid, "beside")
    (tmp_path / "sorted").mkdir()
    make_png(tmp_path / "sorted/All/swap_0.png")
    p = organize.plan(plain, "All", str(tmp_path / "sorted"), [iid])
    (tmp_path / "plan.json").write_text(json.dumps(p))
    assert organize.apply(plain, str(tmp_path / "plan.json"), never)["moved"] == 1
    assert (tmp_path / "sorted/All/swap_0 (2).png.imageorg.json").exists()
    assert tidy.trash_sidecars(plain, never) == {"found": 1, "trashed": 1, "kept": 0}


def test_a_review_the_library_lacks_keeps_the_sidecar(tmp_path, plain, bin_):
    iid = ids(plain)[0]
    sidecar.write(plain, iid, "beside")
    plain.execute("DELETE FROM reviews")
    assert tidy.trash_sidecars(plain, never) == {"found": 1, "trashed": 0, "kept": 1}


def test_files_that_are_not_ours_stay(tmp_path, plain, bin_, events):
    out = tmp_path / "out"
    (out / "swap_0.png.imageorg.json").write_text('{"made": "by another app"}')
    (out / "swap_1.png.imageorg.json").write_text("not json")
    secret = tmp_path / "elsewhere.json"
    sidecar.write(plain, ids(plain)[2], "beside")
    (out / "swap_2.png.imageorg.json").rename(secret)
    (out / "swap_2.png.imageorg.json").symlink_to(secret)
    stranger = out / "unknown.png.imageorg.json"
    stranger.write_text(secret.read_text())
    assert tidy.trash_sidecars(plain, never) == {"found": 4, "trashed": 0, "kept": 4}
    said = notes(events)
    assert "isn’t in the library" in said["unknown.png.imageorg.json"] and "link" in said["swap_2.png.imageorg.json"]
    assert secret.exists() and stranger.exists() and not list(bin_.iterdir())


def test_unfinished_sidecars_from_a_crash_are_found(tmp_path, plain, bin_, events):
    out = tmp_path / "out"
    sidecar.write(plain, ids(plain)[0], "beside")
    (out / "swap_0.png.imageorg.json").rename(out / ".imageorg-abc.part")
    (out / ".imageorg-def.part").write_text('{\n  "schema": 1,\n  "image": {"filen')
    shutil.copy(out / "swap_1.png", out / ".imageorg-ghi.part")  # an image on its way to another disk
    assert tidy.trash_sidecars(plain, never) == {"found": 2, "trashed": 1, "kept": 1}
    assert (out / ".imageorg-ghi.part").exists() and ".imageorg-def.part" in notes(events)


def test_sidecars_in_icloud_are_downloaded_to_be_checked(tmp_path, plain, bin_, events, monkeypatch):
    a, b, c = ids(plain)
    for i in (a, b, c):
        sidecar.write(plain, i, "beside")
    away = {str(tmp_path / f"out/swap_{n}.png.imageorg.json") for n in (0, 1)}
    asked = []
    monkeypatch.setattr(tidy, "is_dataless", lambda st: any(os.path.exists(p) and os.lstat(p).st_ino == st.st_ino for p in away))

    def download(path, stopped):
        asked.append(os.path.basename(path))
        away.discard(path)

    monkeypatch.setattr(tidy, "_download", download)
    assert tidy.count(plain, never) == {"found": 3} and not asked
    assert tidy.trash_sidecars(plain, never)["trashed"] == 3 and len(asked) == 2


def test_offline_icloud_is_asked_once_and_its_sidecars_stay(tmp_path, plain, bin_, events, monkeypatch):
    for i in ids(plain):
        sidecar.write(plain, i, "beside")
    asked = []
    monkeypatch.setattr(tidy, "is_dataless", lambda st: True)

    def download(path, stopped):
        asked.append(path)
        raise organize._Stalled(60, "iCloud stopped responding")

    monkeypatch.setattr(tidy, "_download", download)
    assert tidy.trash_sidecars(plain, never) == {"found": 3, "trashed": 0, "kept": 3}
    assert len(asked) == 1 and all("iCloud" in m for m in notes(events).values())


def test_trash_sidecars_stops_when_asked(tmp_path, plain, bin_):
    for i in ids(plain):
        sidecar.write(plain, i, "beside")
    assert tidy.trash_sidecars(plain, lambda: True) is None and not list(bin_.iterdir())


def test_the_plan_file_is_private(tmp_path, plain, events):
    (tmp_path / "sorted").mkdir()
    assert cli.main(["plan", "--template", "{subject}", "--dest", str(tmp_path / "sorted"), "--all", "--out", str(tmp_path / "p.json")]) == 0
    assert (tmp_path / "p.json").stat().st_mode & 0o777 == 0o600
