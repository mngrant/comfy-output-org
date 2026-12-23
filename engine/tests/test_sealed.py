"""An encrypted library: nothing in its folder can be read without the key, and everything works with it."""
import io
import json
import os
import shutil
import sys
from pathlib import Path

import pytest
from conftest import make_png, swap_graph
from PIL import Image
from test_moving import moved, plain  # noqa: F401  (a fixture)

from imageorg import cli, common, db, indexer, relocate, sealed
from imageorg.analysis import likeness
from imageorg.common import EngineError

never = lambda: False
KEY, OTHER = bytes(range(32)), bytes(32)
# What must never be readable: a prompt, a note, names, and the starts of pictures and of a plain database.
SECRETS = [b"beach", b"Good light", b"jane_doe", b"swap_1", b"Six fingers", b"CREATE TABLE", b"SQLite format", b"\x89PNG\r\n\x1a\n", b"ftypheic"]


@pytest.fixture(autouse=True)
def fresh():
    sealed.forget()
    yield
    sealed.forget()


def mark(folder: Path, key=KEY, key_id="key-1"):
    folder.mkdir(parents=True, exist_ok=True)
    (folder / sealed.INFO).write_text(json.dumps({"version": 1, "key_id": key_id, "check": sealed.Box(key).check(key_id)}))


def give(**keys):
    """As if the app had written them to standard input."""
    sealed.forget()
    common._keys = {k: v.hex() for k, v in keys.items()}


@pytest.fixture
def stdin(monkeypatch):
    """Runs a command with one line of keys on a real pipe."""
    def run(args, **keys):
        read, write = os.pipe()
        os.write(write, json.dumps({k: v.hex() for k, v in keys.items()}).encode() + b"\n")
        with os.fdopen(read) as f:
            monkeypatch.setattr(sys, "stdin", f)
            try:
                return cli.main(args)
            finally:
                os.close(write)
    return run


@pytest.fixture
def encrypted(tmp_path, plain):  # noqa: F811
    """The plain library turned into an encrypted one, in use from there."""
    previews = common.library() / relocate.PREVIEWS
    previews.mkdir()
    heic = b"\0\0\0\x18ftypheic made up"
    (previews / "1-5250.heic").write_bytes(heic)
    (previews / "2-5250c.heic").write_bytes(heic)
    to = tmp_path / "sealed"
    mark(to)
    give(new_library_key=KEY)
    assert relocate.copy(plain, to, to, never)["source_photos"] == 1
    assert relocate.check(plain, to, to)["images"] == 3
    (to / "library-id").write_text("test\n")
    moved(to)
    give(library_key=KEY)
    return to


def everything(folder: Path) -> dict[str, bytes]:
    return {str(p.relative_to(folder)): p.read_bytes() for p in folder.rglob("*") if p.is_file()}


def expect_unreadable(folder: Path):
    for name, data in everything(folder).items():
        assert not [s for s in SECRETS if s in data or s in name.encode()], name
        assert name in ("library.sqlite", "library.sqlite-wal", "library.sqlite-shm", sealed.INFO, "library-id") or data.startswith(sealed.MAGIC), name


def test_the_format_is_the_one_the_app_reads():
    """The same values are in EncryptionTests.swift."""
    box = sealed.Box(KEY)
    assert box.database == "x'14ea1491970f0ea4f932fb5cf107742634433d1e96490a7f9922d140cb1fbf54'"
    assert box.check("key-1") == "ded559a432f6a8196216086b135c72550985d35b2b589ea232e20471f6d900f5"
    assert box.source_name("ab" * 32) == "17aa7cab7c5e59286f12fce1aa507ed133b47d0c.sealed"
    assert box._files.decrypt(bytes(12), bytes.fromhex("a6aeeaa395dbbe6c6147bd3fdfb2e240de67b6db3ecb69"), b"name.sealed") == b"made up"
    assert box._previews.decrypt(bytes(12), bytes.fromhex("332765d84596d8554860da528f1b9fd794f87d6111b5dd3f"), None) == b"12-5250c"


def test_nothing_in_the_folder_can_be_read(tmp_path, encrypted):
    expect_unreadable(encrypted)
    sha = sealed.digest((tmp_path / "people/jane_doe_face.png").read_bytes())
    files = everything(encrypted)
    assert len(files) == 3 + 1 + 2 and not any(sha[:12] in f or "5250" in f for f in files)
    # Also not while it is in use, when changes are in a second file.
    conn = db.connect()
    conn.execute("UPDATE reviews SET notes='beach at night, Good light'")
    assert (encrypted / "library.sqlite-wal").stat().st_size > 0
    expect_unreadable(encrypted)
    assert conn.execute("SELECT count(*) FROM reviews WHERE notes LIKE 'beach%'").fetchone()[0] == 3
    conn.close()


def test_everything_is_still_there(tmp_path, encrypted):
    box, conn = sealed.box(), db.connect()
    (path,) = {r[0] for r in conn.execute("SELECT resolved_path FROM image_sources WHERE match_status='found'")}
    assert Path(path).parent == encrypted / "sources" and box.read(Path(path)) == (tmp_path / "people/jane_doe_face.png").read_bytes()
    assert oct(Path(path).stat().st_mode & 0o777) == "0o600"
    names = [bytes.fromhex(p.stem) for p in (encrypted / relocate.PREVIEWS).iterdir()]
    assert {box._previews.decrypt(n[:12], n[12:], None) for n in names} == {b"1-5250", b"2-5250c"}
    assert all(box.read(p).endswith(b"made up") for p in (encrypted / relocate.PREVIEWS).iterdir())
    conn.close()


def test_new_source_copies_are_encrypted_and_likeness_reads_them(tmp_path, encrypted, monkeypatch):
    make_png(tmp_path / "people/ana_smith_face.png", color=(8, 8, 8))
    make_png(tmp_path / "out/new.png", swap_graph(face="ana_smith_face.png"))
    conn = db.connect()
    indexer.index(conn, [str(tmp_path / "out")], [str(tmp_path / "people")], False, never)
    row = conn.execute("SELECT * FROM image_sources WHERE filename LIKE 'ana%'").fetchone()
    assert Path(row["resolved_path"]).parent == encrypted / "sources"
    expect_unreadable(encrypted)

    seen = []
    monkeypatch.setattr(likeness, "models", lambda: type("M", (), {"faces": lambda self, im: seen.append(im.getpixel((0, 0))) or []})())
    likeness._sources.clear()
    assert likeness._source_embedding(row) is None and seen == [(8, 8, 8)]
    # One that was tampered with is a problem of that photo, never of the analysis.
    p = Path(row["resolved_path"])
    p.write_bytes(p.read_bytes()[:-1] + b"x")
    os.utime(p, (1, 1))
    with pytest.raises(OSError, match="damaged"):
        likeness._source_embedding(row)
    likeness._sources.clear()
    conn.close()


@pytest.mark.parametrize("harm", ["value", "photo", "plain photo", "other name", "no photo", "extra photo", "file"])
def test_an_encrypted_copy_that_differs_is_refused(tmp_path, plain, harm):  # noqa: F811
    to = tmp_path / "to"
    mark(to)
    give(new_library_key=KEY)
    relocate.copy(plain, to, to, never)
    photo, box = next((to / "sources").iterdir()), sealed.Box(KEY)
    if harm == "value":
        c = db.open_file(to / "library.sqlite", box)
        c.execute("UPDATE reviews SET notes='Bad light' WHERE image_id=1")
        c.close()
    elif harm == "photo":
        photo.write_bytes(photo.read_bytes()[:-1] + b"x")
    elif harm == "plain photo":
        photo.write_bytes((tmp_path / "people/jane_doe_face.png").read_bytes())
    elif harm == "other name":
        photo.write_bytes(box.seal(box.read(photo), "another.sealed"))
    elif harm == "no photo":
        photo.unlink()
    elif harm == "extra photo":
        box.write(to / "sources" / box.source_name("x"), b"x")
    else:
        shutil.copyfile(common.home() / "library.sqlite", to / "library.sqlite")
    with pytest.raises(EngineError):
        relocate.check(plain, to, to)


def test_gaps_left_by_deleted_rows_dont_count_as_a_difference(tmp_path, plain):  # noqa: F811
    plain.execute("DELETE FROM image_models WHERE rowid % 2 = 0")
    plain.execute("DELETE FROM settings WHERE key='x'")
    to = tmp_path / "to"
    mark(to)
    give(new_library_key=KEY)
    assert relocate.copy(plain, to, to, never)["images"] == 3


def test_it_can_be_encrypted_while_the_app_keeps_others_from_saving(tmp_path, plain):  # noqa: F811
    to = tmp_path / "to"
    mark(to)
    give(new_library_key=KEY)
    app = db.connect()
    app.execute("BEGIN IMMEDIATE")
    assert relocate.copy(plain, to, to, never)["images"] == 3
    app.close()


def test_an_encrypted_library_moves_and_never_becomes_plain(tmp_path, encrypted):
    conn, to, bare = db.connect(), tmp_path / "next", tmp_path / "bare"
    shutil.copytree(encrypted / relocate.PREVIEWS, tmp_path / "before")
    to.mkdir()
    shutil.copyfile(encrypted / sealed.INFO, to / sealed.INFO)
    relocate.copy(conn, to, to, never)
    assert relocate.check(conn, to, to)["source_photos"] == 1
    expect_unreadable(to)
    assert everything(to / relocate.PREVIEWS) == everything(tmp_path / "before")
    bare.mkdir()
    with pytest.raises(EngineError, match="without encryption"):
        relocate.copy(conn, bare, bare, never)
    assert not list(bare.iterdir())
    conn.close()


def test_without_its_key_nothing_opens_and_nothing_changes(tmp_path, encrypted, events, stdin):
    before = everything(encrypted)
    for keys, words in [({}, "only Comfy Output Org can open it"), ({"library_key": OTHER}, "isn't the key"), ({"api_key": KEY}, "only Comfy Output Org")]:
        for args in (["init"], ["regrade"], ["analyze", "--all"], ["--db", str(encrypted / "library.sqlite"), "init"]):
            assert stdin(args, **keys) == 1 and words in events()[-1]["message"]
    assert everything(encrypted) == before
    (encrypted / sealed.INFO).write_text("{}")
    assert stdin(["init"], library_key=KEY) == 1 and "can't be read" in events()[-1]["message"]
    (encrypted / sealed.INFO).unlink()
    assert stdin(["init"], library_key=KEY) == 1 and "another key" in events()[-1]["message"]
    assert {k: v for k, v in everything(encrypted).items() if k != sealed.INFO} == {k: v for k, v in before.items() if k != sealed.INFO}


def test_commands_from_the_app_and_the_key_stays_out_of_sight(tmp_path, encrypted, stdin, capfd, monkeypatch):
    assert stdin(["init"], library_key=KEY) == 0
    assert stdin(["regrade"], library_key=KEY) == 0
    monkeypatch.setattr(cli.relocate, "settle", lambda _: 1 / 0)
    assert stdin(["init"], library_key=KEY) == 1
    out = capfd.readouterr()
    assert "ZeroDivisionError" in out.err
    assert not [k for k in (KEY.hex(), sealed.Box(KEY).database[2:-1]) if k in out.out + out.err]


def test_encrypting_from_the_app(tmp_path, plain, events, stdin):  # noqa: F811
    to = tmp_path / "to"
    mark(to)
    events()
    where = ["--to", str(to), "--opens-at", str(to)]
    assert stdin(["copy-library", *where], new_library_key=KEY) == 0 and stdin(["check-library", *where], new_library_key=KEY) == 0
    assert events()[-1]["images"] == 3
    assert stdin(["check-library", *where], new_library_key=OTHER) == 1
    expect_unreadable(to)


def test_an_image_from_memory_reads_like_a_file(tmp_path):
    p, out = make_png(tmp_path / "a.png", color=(1, 2, 3)), io.BytesIO()
    Image.open(p).save(out, "PNG")
    assert likeness.load_rgb(p, out.getvalue()).getpixel((0, 0)) == (1, 2, 3)
