"""Comparison sheets. All pictures are made up here."""
import json

import pytest
from conftest import swap_graph
from PIL import Image, ImageDraw
from test_versions import picture, save, scan

from imageorg import analysis, cli, db, sheets


def sheet(final, *inputs, header=True):
    """The inputs above each other on the left, the finished picture on the right, and a line of settings on top."""
    top, w = 24 if header else 0, final.width // 2
    im = Image.new("RGB", (w + final.width, final.height + top), "black")
    if header:
        ImageDraw.Draw(im).text((4, 6), "steps 8 | cfg 1.0", fill="white")
    for n, i in enumerate(inputs):
        im.paste(i.resize((w, final.height // len(inputs))), (0, top + n * (final.height // len(inputs))))
    im.paste(final, (w, top))
    return im


def one_run(folder, final, joined, seed=7, names=("ComfyUI_00001_.png", "ComfyUI_00002_.png")):
    graph = swap_graph(prefix="ComfyUI", sheet_prefix="ComfyUI", seed=seed)
    save(folder, names[0], final, graph)
    save(folder, names[1], joined, graph)


def links(conn):
    return {(r[0], r[1]) for r in conn.execute("SELECT a.filename, b.filename FROM image_sheets s JOIN images a ON a.id=s.image_id JOIN images b ON b.id=s.shows")}


def number(conn, name):
    return conn.execute("SELECT id FROM images WHERE filename=?", (name,)).fetchone()[0]


def graded(conn, name, grade=62.0, issues=()):
    cli.save_analysis(conn, number(conn, name), {"issues": list(issues), "analysis": {
        "grade": grade, "letter": "D", "verdict": "review", "summary": "One problem.", "likeness_reason": "x", "raw_json": "{}"}})


HAND = {"category": "hands", "severity": 3, "confidence": 0.7, "description": "Six fingers", "detector": "vlm:hand", "x": 0.5, "y": 0.5, "w": 0.1, "h": 0.2}


@pytest.mark.parametrize("number_of_inputs", [1, 2, 3])
def test_a_sheet_is_told_from_the_picture_it_shows(conn, tmp_path, number_of_inputs):
    final = picture(1)
    one_run(tmp_path / "out", final, sheet(final, *(picture(50 + n) for n in range(number_of_inputs))))
    scan(conn, tmp_path / "out")
    assert links(conn) == {("ComfyUI_00002_.png", "ComfyUI_00001_.png")}
    flags = dict(conn.execute("SELECT filename, is_composite FROM images").fetchall())
    assert flags == {"ComfyUI_00001_.png": 0, "ComfyUI_00002_.png": 1}
    x, y, w, h = conn.execute("SELECT x, y, w, h FROM image_sheets").fetchone()
    assert (x, x + w) == (pytest.approx(1 / 3, abs=0.03), pytest.approx(1, abs=0.03)) and h > 0.93


def test_two_runs_are_never_mixed(conn, tmp_path):
    for n in (1, 2, 3):
        final = picture(n)
        one_run(tmp_path / "out", final, sheet(final, picture(60)), n, (f"ComfyUI_{n}0_.png", f"ComfyUI_{n}1_.png"))
    scan(conn, tmp_path / "out")
    assert links(conn) == {(f"ComfyUI_{n}1_.png", f"ComfyUI_{n}0_.png") for n in (1, 2, 3)}


@pytest.mark.parametrize("part", [(0.3, 0.1, 0.75, 0.5), (0, 0, 1, 0.6), (0, 0.2, 1, 0.9), (0.2, 0, 0.8, 1)])
def test_a_saved_crop_never_takes_the_place_of_the_picture(conn, tmp_path, part):
    for n in range(8):
        im, graph = picture(n), swap_graph(prefix="ComfyUI", sheet_prefix="ComfyUI", seed=n)
        crop = im.crop(tuple(int(v * s) for v, s in zip(part, (im.width, im.height) * 2)))
        for name, one in (("crop", crop), ("picture", im), ("sheet", sheet(im, picture(70)))):
            save(tmp_path / "out", f"ComfyUI_{n}_{name}.png", one, graph)
    scan(conn, tmp_path / "out")
    assert links(conn) == {(f"ComfyUI_{n}_sheet.png", f"ComfyUI_{n}_picture.png") for n in range(8)}


def test_a_face_crop_alone_makes_a_picture_no_sheet(conn, tmp_path):
    for n in range(8):
        im = picture(n)
        one_run(tmp_path / "out", im.crop((144, 64, 360, 320)), im, n, (f"ComfyUI_{n}0_.png", f"ComfyUI_{n}1_.png"))
    scan(conn, tmp_path / "out")
    assert links(conn) == set()


def test_a_workflow_that_joins_nothing_is_left_alone(conn, tmp_path):
    final, graph = picture(1), swap_graph(prefix="ComfyUI")
    for n in ("14", "15"):
        del graph[n]
    save(tmp_path / "out", "ComfyUI_1_.png", final, graph)
    save(tmp_path / "out", "ComfyUI_2_.png", sheet(final, picture(2)), graph)
    scan(conn, tmp_path / "out")
    assert links(conn) == set()


def test_a_sheet_has_the_grade_of_its_picture_and_marks_issues_in_place(conn, tmp_path):
    final = picture(1)
    one_run(tmp_path / "out", final, sheet(final, picture(2)))
    scan(conn, tmp_path / "out")
    assert sheets.follow(conn) == []  # nothing is graded yet
    graded(conn, "ComfyUI_00001_.png", issues=[HAND])
    it = number(conn, "ComfyUI_00002_.png")
    conn.execute("INSERT INTO analyses(image_id, engine_version, grade, analyzed_at, raw_json) VALUES (?,'1',20,1,?)",
                 (it, json.dumps({"full": {}, "crops": [{"kind": "face", "checks": [{"on": "runpod", "sent": True}]}]})))
    assert sheets.follow(conn) == [it]
    row = conn.execute("SELECT * FROM analyses WHERE image_id=?", (it,)).fetchone()
    assert (row["grade"], row["verdict"]) == (62.0, "review") and "ComfyUI_00001_.png" in row["summary"]
    assert json.loads(row["raw_json"])["crops"][0]["checks"][0]["sent"]  # what had left this Mac stays on record
    issue = conn.execute("SELECT * FROM issues WHERE image_id=?", (it,)).fetchone()
    assert (issue["x"], issue["w"]) == (pytest.approx(1 / 3 + 0.5 * 2 / 3, abs=0.03), pytest.approx(0.1 * 2 / 3, abs=0.01))
    assert sheets.follow(conn) == []  # nothing new
    graded(conn, "ComfyUI_00001_.png", 91.0)
    assert sheets.follow(conn, number(conn, "ComfyUI_00001_.png")) == [it]
    assert conn.execute("SELECT COUNT(*) FROM issues WHERE image_id=?", (it,)).fetchone()[0] == 0


def test_a_picture_that_is_trashed_or_replaced_ends_the_link(conn, tmp_path):
    final = picture(1)
    one_run(tmp_path / "out", final, sheet(final, picture(2)))
    scan(conn, tmp_path / "out")
    conn.execute("UPDATE images SET status='trashed' WHERE filename='ComfyUI_00001_.png'")
    sheets.link(conn)
    assert links(conn) == set()


def test_a_sheet_and_its_picture_are_no_versions(conn, tmp_path):
    final = picture(1)
    one_run(tmp_path / "out", final, sheet(final, picture(2)))
    scan(conn, tmp_path / "out")
    assert conn.execute("SELECT COUNT(*) FROM image_versions").fetchone()[0] == 0


@pytest.fixture
def looked_at(monkeypatch):
    """Which images a model was asked about."""
    seen = []

    def one(conn, row, settings, *_, **__):
        seen.append(row["filename"])
        return {"issues": [HAND], "analysis": {"grade": 80.0, "letter": "B", "verdict": "pass", "summary": "Fine.", "likeness_reason": "x", "raw_json": "{}"}}

    monkeypatch.setattr(analysis, "preflight", lambda *_: None)
    monkeypatch.setattr(analysis, "analyze_image", one)
    return seen


@pytest.mark.parametrize("order", [("ComfyUI_00001_.png", "ComfyUI_00002_.png"), ("ComfyUI_00002_.png", "ComfyUI_00001_.png")])
def test_only_the_picture_is_analyzed_in_any_order(tmp_path, looked_at, order, events):
    final, where = picture(1), str(tmp_path / "a.sqlite")
    one_run(tmp_path / "out", final, sheet(final, picture(2)))
    assert cli.main(["--db", where, "index", str(tmp_path / "out")]) == 0
    conn = db.connect(where)
    (tmp_path / "ids").write_text("\n".join(str(number(conn, n)) for n in order))
    assert cli.main(["--db", where, "analyze", "--ids-file", str(tmp_path / "ids")]) == 0
    assert looked_at == ["ComfyUI_00001_.png"]
    assert {r[0] for r in conn.execute("SELECT grade FROM analyses")} == {80.0} and conn.execute("SELECT COUNT(*) FROM analyses").fetchone()[0] == 2
    assert events()[-1]["analyzed"] == 2


def test_a_sheet_alone_in_the_queue_is_analyzed_itself(tmp_path, looked_at):
    final, where = picture(1), str(tmp_path / "a.sqlite")
    one_run(tmp_path / "out", final, sheet(final, picture(2)))
    cli.main(["--db", where, "index", str(tmp_path / "out")])
    conn = db.connect(where)
    (tmp_path / "ids").write_text(str(number(conn, "ComfyUI_00002_.png")))
    assert cli.main(["--db", where, "analyze", "--ids-file", str(tmp_path / "ids")]) == 0
    assert looked_at == ["ComfyUI_00002_.png"]


def test_a_picture_that_was_taken_for_a_sheet_is_corrected_once(tmp_path):
    graph, where = swap_graph(), str(tmp_path / "a.sqlite")
    graph["back"] = {"class_type": "InpaintStitchImproved", "inputs": {"inpainted_image": ["12", 0]}}
    graph["13"]["inputs"]["images"] = ["back", 0]
    save(tmp_path / "out", "swap_1_.png", picture(1), graph)
    cli.main(["--db", where, "index", str(tmp_path / "out")])
    conn = db.connect(where)
    graded(conn, "swap_1_.png")
    conn.execute("UPDATE images SET is_composite=1")  # as an earlier version saw it
    conn.execute("UPDATE settings SET value='6' WHERE key='grading_rules'")
    cli.main(["--db", where, "index", str(tmp_path / "out")])
    assert conn.execute("SELECT is_composite FROM images").fetchone()[0] == 0
    assert "Choose Analyze Again" in conn.execute("SELECT likeness_reason FROM analyses").fetchone()[0]
