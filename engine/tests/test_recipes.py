"""Recipes: they hold what the file held, outlive it, and one workflow makes one of them."""
import json
import os

import pytest
from conftest import make_png, swap_graph
from PIL import Image
from test_library import cloud, cloud_library, scan  # noqa: F401  (fixtures and helpers)
from test_sealed import KEY, SECRETS, fresh, give, mark  # noqa: F401

from imageorg import cli, db, indexer, organize, recipes, relocate, workflow

never = lambda: False


def ids(conn):
    return {r["filename"]: r["id"] for r in conn.execute("SELECT id, filename FROM images")}


def all_recipes(conn):
    return conn.execute("SELECT * FROM recipes ORDER BY id").fetchall()


def grade(conn, iid, value, letter="D"):
    conn.execute("INSERT OR REPLACE INTO analyses(image_id,engine_version,analyzed_at,grade,letter,verdict,summary) VALUES (?,'x',1,?,?,'review','Six fingers.')", (iid, value, letter))
    conn.execute("INSERT INTO issues(image_id,category,severity,description,detector) VALUES (?,'hands',4,'Six fingers','vlm:hand')", (iid,))


def test_a_recipe_holds_everything_and_outlives_the_file_the_image_and_its_folder(conn, tmp_path):
    file = make_png(tmp_path / "out/swap_1.png", swap_graph(seed=7), size=(1600, 800))
    raw = workflow._png_text(file)[2]
    scan(conn, tmp_path / "out")
    (iid,) = ids(conn).values()
    grade(conn, iid, 61.5)
    conn.execute("INSERT INTO reviews(image_id,decision,notes,reviewed_at) VALUES (?,'reject','Softer light',0)", (iid,))
    result = recipes.save(conn, [iid], never)
    assert result == {"saved": 1, "recipes": 1, "new": 1, "no_workflow": 0, "left": [], "failed": [], "no_preview": []}

    file.unlink()
    conn.execute("DELETE FROM roots")
    assert not conn.execute("SELECT 1 FROM images").fetchone()
    (r,) = all_recipes(conn)
    assert recipes.unpack(r["prompt_data"]) == raw["prompt"] and recipes.unpack(r["workflow_data"]) == raw["workflow"]
    assert (r["seed"], r["steps"], r["cfg"], r["sampler"], r["scheduler"], r["model_family"]) == (7, 8, 1.0, "euler", "simple", "Qwen Image Edit")
    assert "sunny beach" in r["positive_prompt"] and (r["grade"], r["letter"], r["state"], r["note"]) == (61.5, "D", "try", "Softer light")
    details = json.loads(r["details"])
    assert {"kind": "lora", "name": "bfs_head_v5_2511_merged_version_rank_16_fp16.safetensors", "strength": 1.0} in details["models"]
    assert {s["filename"] for s in details["sources"]} == {"jane_doe_face.png", "beach-pose.jpg"}
    assert details["issues"] == [{"category": "hands", "severity": 4, "description": "Six fingers"}]
    import io
    im = Image.open(io.BytesIO(r["preview"]))
    assert im.size == (640, 320) and not im.getexif() and b"beach" not in r["preview"]
    (link,) = conn.execute("SELECT * FROM recipe_images").fetchall()
    assert link["image_id"] is None and link["filename"] == "swap_1.png"


def test_one_workflow_is_one_recipe_whatever_the_seed(conn, tmp_path):
    for n in range(4):
        make_png(tmp_path / f"out/swap_{n}.png", swap_graph(seed=n), color=(n * 9, 0, 0))
    make_png(tmp_path / "out/other.png", swap_graph(seed=1, prompt="A lighthouse in a storm at night"), color=(1, 99, 0))
    make_png(tmp_path / "out/renamed.png", swap_graph(seed=9, prefix="cloud run"), color=(1, 2, 90))
    scan(conn, tmp_path / "out")
    i = ids(conn)
    grade(conn, i["swap_2.png"], 72)
    grade(conn, i["swap_1.png"], 40)
    result = recipes.save(conn, list(i.values()), never)
    assert (result["saved"], result["recipes"], result["new"]) == (6, 2, 2)
    beach = conn.execute("SELECT * FROM recipes WHERE positive_prompt LIKE '%beach%'").fetchone()
    assert (beach["filename"], beach["seed"]) == ("swap_2.png", 2)  # the best graded one
    links = conn.execute("SELECT filename, seed, is_shown FROM recipe_images WHERE recipe_id=? ORDER BY filename", (beach["id"],)).fetchall()
    assert [tuple(x) for x in links] == [("renamed.png", 9, 0), ("swap_0.png", 0, 0), ("swap_1.png", 1, 0), ("swap_2.png", 2, 1), ("swap_3.png", 3, 0)]

    # Picking one by hand shows that one, with its own workflow, and makes it something to try again.
    conn.execute("UPDATE recipes SET state='done', note='Try Flux'")
    recipes.save(conn, [i["swap_3.png"]], never, picked=True)
    beach = conn.execute("SELECT * FROM recipes WHERE id=?", (beach["id"],)).fetchone()
    assert (beach["filename"], beach["state"], beach["note"]) == ("swap_3.png", "try", "Try Flux")
    assert json.loads(recipes.unpack(beach["prompt_data"]))["10"]["inputs"]["noise_seed"] == 3
    # Several picked together show the best of them.
    recipes.save(conn, [i["swap_1.png"], i["swap_2.png"], i["swap_0.png"]], never, picked=True)
    assert conn.execute("SELECT filename FROM recipes WHERE id=?", (beach["id"],)).fetchone()[0] == "swap_2.png"
    recipes.save(conn, [i["swap_3.png"]], never, picked=True)
    # Many at once for the Trash don't take its place, and nothing is there twice.
    recipes.save(conn, list(i.values()), never)
    assert conn.execute("SELECT filename FROM recipes WHERE id=?", (beach["id"],)).fetchone()[0] == "swap_3.png"
    assert len(all_recipes(conn)) == 2 and conn.execute("SELECT count(*) FROM recipe_images").fetchone()[0] == 6


def test_a_seed_from_its_own_node_does_not_count_but_other_numbers_do():
    def graph(seed, steps):
        g = swap_graph()
        g["30"] = {"class_type": "PrimitiveInt", "inputs": {"value": seed}}
        g["10"]["inputs"]["noise_seed"] = ["30", 0]
        g["20"]["inputs"]["value"] = steps
        return {"prompt": json.dumps(g)}
    mark = lambda *a: recipes.fingerprint(graph(*a), None)
    assert mark(1, 8) == mark(2, 8) != mark(2, 9)


def test_saving_again_updates_the_grade(conn, tmp_path):
    make_png(tmp_path / "out/a.png", swap_graph())
    scan(conn, tmp_path / "out")
    (iid,) = ids(conn).values()
    recipes.save(conn, [iid], never)
    assert all_recipes(conn)[0]["grade"] is None
    grade(conn, iid, 88, "B")
    assert recipes.save(conn, [iid], never)["new"] == 0
    (r,) = all_recipes(conn)
    assert (r["grade"], r["letter"]) == (88, "B") and r["preview"]


def test_images_without_a_workflow_and_damaged_files(conn, tmp_path, events):
    make_png(tmp_path / "out/plain.png", color=(5, 5, 5))
    bad = make_png(tmp_path / "out/bad.png", swap_graph())
    gone = make_png(tmp_path / "out/gone.png", swap_graph(prompt="Something else entirely here"), color=(8, 8, 8))
    scan(conn, tmp_path / "out")
    i = ids(conn)
    bad.write_bytes(b"nothing of a picture")
    gone.unlink()
    events()
    result = recipes.save(conn, [i["plain.png"], i["bad.png"], i["gone.png"]], never)
    assert (result["saved"], result["no_workflow"], result["failed"], result["no_preview"]) == (2, 2, [i["bad.png"]], [i["gone.png"]])
    assert [e["path"] for e in events() if e["event"] == "warning"] == [str(bad)]
    r = conn.execute("SELECT * FROM recipes WHERE filename='gone.png'").fetchone()
    assert "Something else" in r["positive_prompt"] and r["prompt_data"] is None


def test_nothing_is_downloaded_without_a_yes(conn, tmp_path, cloud, monkeypatch):  # noqa: F811
    files = [make_png(tmp_path / f"out/swap_{n}.png", swap_graph(seed=n, prompt=f"Number {n} of some prompts"), color=(n, 0, 0)) for n in range(2)]
    scan(conn, tmp_path / "out")
    i, away = ids(conn), {str(f) for f in files}
    started = []
    monkeypatch.setattr(recipes, "is_dataless", lambda st: any(os.path.samestat(st, os.stat(p)) for p in away))
    monkeypatch.setattr(organize, "_download", lambda p, stopped=never: (started.append(p), away.discard(p)))
    a, b = i["swap_0.png"], i["swap_1.png"]

    assert recipes.save(conn, [a, b], never)["left"] == [a, b] and not started and not all_recipes(conn)
    result = recipes.save(conn, [a], never, without_file=True)
    assert (result["saved"], result["no_workflow"], result["no_preview"], started) == (1, 1, [a], [])
    conn.execute("UPDATE recipes SET note='Later'")
    # With the workflow, the same recipe is completed instead of a second one made.
    assert recipes.save(conn, [a], never, include_cloud=True) == {"saved": 1, "recipes": 1, "new": 0, "no_workflow": 0, "left": [], "failed": [], "no_preview": []}
    (r,) = all_recipes(conn)
    assert started == [str(files[0])] and r["prompt_data"] and r["preview"] and r["note"] == "Later" and r["fingerprint"].startswith("run:")
    away.add(str(files[0]))  # its copy was removed again: what is saved is enough
    assert recipes.save(conn, [a], never)["left"] == [] and all_recipes(conn)[0]["prompt_data"]


def test_without_a_connection_the_wait_is_not_repeated(conn, tmp_path, monkeypatch):
    for n in range(3):
        make_png(tmp_path / f"out/swap_{n}.png", swap_graph(seed=n), color=(n, 0, 0))
    scan(conn, tmp_path / "out")
    tries = []

    def stalls(p, stopped=never):
        tries.append(p)
        raise organize._Stalled(60, "iCloud stopped responding.", p)
    monkeypatch.setattr(recipes, "is_dataless", lambda st: True)
    monkeypatch.setattr(organize, "_download", stalls)
    assert len(recipes.save(conn, list(ids(conn).values()), never, include_cloud=True)["left"]) == 3
    assert len(tries) == 1 and not all_recipes(conn)


def test_an_image_never_read_before_is_understood_from_its_file(conn, tmp_path, monkeypatch):
    file = make_png(tmp_path / "out/swap_5.png", swap_graph(seed=5))
    monkeypatch.setattr(indexer, "is_dataless", lambda st: True)
    scan(conn, tmp_path / "out")
    (iid,) = ids(conn).values()
    assert conn.execute("SELECT positive_prompt FROM images").fetchone()[0] is None
    recipes.save(conn, [iid], never)
    (r,) = all_recipes(conn)
    assert r["seed"] == 5 and "beach" in r["positive_prompt"] and json.loads(r["details"])["sources"] and file.exists()


def test_trash_keeps_recipes(conn, tmp_path, monkeypatch):
    make_png(tmp_path / "out/a.png", swap_graph())
    scan(conn, tmp_path / "out")
    (iid,) = ids(conn).values()
    recipes.save(conn, [iid], never)
    monkeypatch.setattr(organize, "trash_file", lambda p: (os.rename(p, tmp_path / "gone"), str(tmp_path / "gone"))[1])
    organize.trash(conn, [iid], never)
    assert len(all_recipes(conn)) == 1


def test_an_older_library_gets_the_tables_and_an_older_engine_is_not_disturbed(tmp_path, events):
    c = db.connect(tmp_path / "lib.sqlite")
    c.execute("DROP TABLE recipe_images")
    c.execute("DROP TABLE recipes")
    c.execute("INSERT INTO settings VALUES ('pass_at','71')")
    c.close()
    c = db.connect(tmp_path / "lib.sqlite")
    assert not all_recipes(c) and db.settings(c)["pass_at"] == "71" and c.execute("PRAGMA user_version").fetchone()[0] == 1
    c.close()
    empty = tmp_path / "ids"
    empty.write_text("")
    assert cli.main(["--db", str(tmp_path / "lib.sqlite"), "save-recipes", "--ids-file", str(empty), "--picked"]) == 0
    assert events()[-1]["saved"] == 0


@pytest.mark.parametrize("encrypts", [False, True])
def test_recipes_come_along_when_the_library_moves_or_is_encrypted(tmp_path, encrypts):
    make_png(tmp_path / "out/swap_1.png", swap_graph())
    conn = db.connect()
    scan(conn, tmp_path / "out")
    recipes.save(conn, list(ids(conn).values()), never)
    before = tuple(all_recipes(conn)[0])
    to = tmp_path / "new"
    to.mkdir()
    if encrypts:
        mark(to)
        give(new_library_key=KEY)
    assert relocate.copy(conn, to, to, never) and relocate.check(conn, to, to, never)
    conn.close()
    if encrypts:
        for f in (p for p in to.rglob("*") if p.is_file() and p.name != "encryption.json"):
            data = f.read_bytes()
            assert not any(s in data for s in (*SECRETS, b"swap_1", b"JFIF")), f.name
    from imageorg import sealed
    copied = db.open_file(to / "library.sqlite", sealed.box(to, "new_library_key") if encrypts else None)
    assert tuple(all_recipes(copied)[0]) == before
    copied.close()


def test_a_workflow_with_a_great_many_seed_links_is_still_quick():
    import json
    import time

    big = {f"v{n}": n for n in range(200_000)}
    prompt = {"1": {"class_type": "Seeds", "inputs": big}}
    prompt |= {str(n): {"class_type": "S", "inputs": {f"{i}_seed": ["1", 0] for i in range(20)}} for n in range(2, 4000)}
    started = time.monotonic()
    first = recipes.fingerprint({"prompt": json.dumps(prompt)}, {})
    assert time.monotonic() - started < 5
    big["v7"] = -1  # the seed node's numbers don't count
    assert recipes.fingerprint({"prompt": json.dumps(prompt)}, {}) == first
