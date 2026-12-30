"""Command line for the Comfy Output Org engine. Stdout carries JSON Lines only; see docs/CONTRACT.md."""
from __future__ import annotations

import argparse
import contextlib
import faulthandler
import json
import os
import signal
import sys
import threading
import time
import traceback
import uuid
from pathlib import Path

from sqlcipher3 import dbapi2 as sqlite3

from . import __version__, comfy, db, indexer, organize, recipes, relocate, remix, sealed, sheets, sidecar, tidy, versions
from .common import AWAY, EngineError, emit, is_away, keys

_stop = False


def _on_signal(*_):
    global _stop
    _stop = True


def stopped() -> bool:
    return _stop


ANALYSIS_COLUMNS = ("engine_version model grade letter verdict summary likeness_score likeness_cosine likeness_verdict likeness_reason "
                    "likeness_source_id sharpness aesthetic duration_s analyzed_at error raw_json").split()


def save_analysis(conn, image_id: int, result: dict) -> None:
    a = {"engine_version": __version__, "analyzed_at": time.time(), "likeness_verdict": "not_graded", **result["analysis"]}
    cols = [c for c in ANALYSIS_COLUMNS if c in a]
    with db.transaction(conn):
        conn.execute("DELETE FROM issues WHERE image_id=?", (image_id,))
        conn.execute(f"INSERT OR REPLACE INTO analyses(image_id,{','.join(cols)}) VALUES (?{',?' * len(cols)})", (image_id, *(a[c] for c in cols)))
        _insert_issues(conn, image_id, result["issues"])
        conn.execute("DELETE FROM postponed WHERE image_id=?", (image_id,))
        if what := _postponed(a):
            conn.execute("INSERT INTO postponed VALUES (?,?)", (image_id, what))


def _postponed(analysis: dict) -> str:
    """The kinds of checks that wait until this Mac may be used again."""
    if analysis.get("grade") is None:
        return ""
    return " ".join(sorted({c["later"] for c in json.loads(analysis.get("raw_json") or "{}").get("crops", []) if c.get("later")}))


def _insert_issues(conn, image_id: int, issues: list[dict]) -> None:
    for x in issues:
        conn.execute("INSERT INTO issues(image_id,category,severity,confidence,description,detector,x,y,w,h) VALUES (?,?,?,?,?,?,?,?,?,?)",
                     (image_id, *(x.get(k) for k in ("category", "severity", "confidence", "description", "detector", "x", "y", "w", "h"))))


_CUT_SHORT = "The analysis was stopped before it finished."


def _record_sent(conn, image_id: int, crops: list[dict]) -> None:
    """Called just before close-ups leave this Mac. The finished analysis replaces it. If there never is one, because the
    engine was killed or Ollama stopped, the image counts as failed and is tried again next time. An earlier grade stays."""
    old = conn.execute("SELECT grade, raw_json FROM analyses WHERE image_id=?", (image_id,)).fetchone()
    if old and old["grade"] is not None:
        try:
            raw = json.loads(old["raw_json"] or "{}")
        except ValueError:
            raw = {}
        conn.execute("UPDATE analyses SET raw_json=? WHERE image_id=?", (json.dumps({**raw, "interrupted": crops}, ensure_ascii=False), image_id))
        return
    save_analysis(conn, image_id, {"issues": [], "analysis": {
        "error": _CUT_SHORT, "likeness_reason": "The image could not be analyzed", "raw_json": json.dumps({"crops": crops})}})


def _forget_sent(conn, image_id: int) -> None:
    """Takes back `_record_sent` when nothing had left after all."""
    old = conn.execute("SELECT grade, error, raw_json FROM analyses WHERE image_id=?", (image_id,)).fetchone()
    if old and old["error"] == _CUT_SHORT:
        conn.execute("DELETE FROM analyses WHERE image_id=?", (image_id,))
    elif old and "interrupted" in (raw := json.loads(old["raw_json"] or "{}")):
        del raw["interrupted"]
        conn.execute("UPDATE analyses SET raw_json=? WHERE image_id=?", (json.dumps(raw, ensure_ascii=False), image_id))


def _live(image_id: int, path: str):
    """Reports each part of one analysis. The grade matters more, so a closed app never stops it."""
    def tell(**fields) -> None:
        try:
            emit("live", image_id=image_id, path=path, **fields)
        except OSError:
            pass
    return tell


def cmd_analyze(conn, a) -> dict | None:
    from . import analysis

    settings = db.settings(conn)
    away, agreed = _close_ups(conn, a, settings)
    if a.model:
        settings["vision_model"] = a.model
    started = time.time()
    usable: dict[int, bool] = {}
    coming: list[int] = []

    def waiting() -> list[int]:
        ids = db.read_ids(conn, a.ids_file)
        if away and away.mac_is_free:  # what has to wait must not keep the others from being looked for
            yes, later = agreed(), {r["image_id"] for r in conn.execute("SELECT image_id FROM postponed")} if not a.force else ()
            ids.sort(key=lambda iid: iid not in yes or iid in later)
        coming[:] = []
        for iid in ids:
            if len(coming) == _LOOK_FOR:
                break
            if iid not in usable:
                r = conn.execute("""SELECT i.status, a.image_id AS has, a.error, p.what FROM images i LEFT JOIN analyses a ON a.image_id=i.id
                                    LEFT JOIN postponed p ON p.image_id=i.id WHERE i.id=?""", (iid,)).fetchone()
                if a.wait and r and r["status"] == "cloud_only":
                    coming.append(iid)
                else:
                    usable[iid] = bool(r and r["status"] == "present" and (a.force or not r["has"] or r["error"] or r["what"]))
        return [iid for iid in ids if usable.get(iid)]

    todo = waiting()
    if a.limit:
        todo = todo[: a.limit]
    emit("start", command="analyze", total=len(todo))
    if todo or coming:
        analysis.preflight(settings)
    ahead = analysis.Ahead(away, settings) if away and away.whole else None
    ended = threading.Event()
    where = conn.execute("PRAGMA database_list").fetchone()["file"]
    if a.wait:
        threading.Thread(target=_watch_cloud, args=(where, coming, usable, ended), daemon=True).start()
    if away and away.whole:
        threading.Thread(target=_watch_switch, args=(where, away, ended), daemon=True).start()
    try:
        finished = _analyze_all(conn, a, settings, todo, waiting, coming, away, agreed, ahead)
    finally:
        ended.set()
        # Images that were on their way when the run ended or that were taken out of the queue. What left stays on record.
        for iid, crops in (ahead.close() if ahead else {}).items():
            _record_sent(conn, iid, crops) if crops else _forget_sent(conn, iid)
    if finished is None:
        return None
    good, failed = finished
    return {"analyzed": good, "failed": failed, "skipped": sum(not ok for ok in usable.values()), "seconds": round(time.time() - started, 1)}


_LOOK_FOR = 50  # images that are looked for in iCloud at a time. The app downloads far fewer, in the order of the list


def _watch_cloud(where: str, coming: list[int], usable: dict[int, bool], ended: threading.Event) -> None:
    """Reads images as they arrive from iCloud, while the ones before them are analyzed, and notes which have left again.
    Whatever goes wrong with one of them, this goes on: without it, the app and the engine would wait for each other forever."""
    here: set[int] = set()
    told: set[str] = set()

    def trouble(e: Exception) -> None:
        if (what := type(e).__name__) not in told:
            told.add(what)
            emit("trouble", what=what, where=_place_of(e))

    while not ended.is_set():
        try:
            with contextlib.closing(db.connect(where)) as own:  # a connection belongs to one thread
                while not ended.wait(0.1):
                    try:
                        here.update(indexer.arrived(own, list(coming), trouble))
                        for iid in indexer.returned(own, list(here)):
                            here.discard(iid)
                            usable.pop(iid, None)  # it may be put back into the list
                    except (sqlite3.OperationalError, OSError):
                        pass  # the library was busy, so it is tried again
        except Exception as e:  # noqa: BLE001 - with a new connection, and not too often
            trouble(e)
            ended.wait(1)


def _place_of(e: BaseException) -> str:
    """Where in the engine something went wrong. Holds no names of files or images."""
    steps = [s for s in traceback.extract_tb(e.__traceback__) if f"{os.sep}imageorg{os.sep}" in s.filename]
    return " ".join(f"{Path(s.filename).stem}:{s.lineno}" for s in steps[-3:])


def _watch_switch(where: str, away, ended: threading.Event) -> None:
    """Hears within a moment when the person wants this Mac for something else, or has no more need of it."""
    with contextlib.closing(db.connect(where)) as own:
        while not ended.wait(0.3):
            with contextlib.suppress(sqlite3.OperationalError, OSError):
                row = own.execute("SELECT value FROM settings WHERE key='remote_only'").fetchone()
                away.keep_mac_free(bool(row) and row["value"] == "1")


def _analyze_all(conn, a, settings: dict, todo: list[int], waiting, coming: list[int], away, may_go, ahead) -> tuple[int, int] | None:
    """How many worked and how many failed. None when it was stopped."""
    from . import analysis
    from .analysis.images import ImageProblem
    from .analysis.remote import PutBack

    def image(iid: int):
        return conn.execute("SELECT * FROM images WHERE id=?", (iid,)).fetchone()

    def only_a_sheet(iid: int) -> bool:
        """Whether this only shows another image beside its inputs, and that image has a grade or gets one in this run."""
        shows = sheets.shown_by(conn, iid)
        return shows is not None and (shows in todo or shows in coming or bool(
            conn.execute("SELECT 1 FROM analyses WHERE image_id=? AND grade IS NOT NULL", (shows,)).fetchone()))

    def write_sidecar(iid: int, path: str) -> None:
        try:
            sidecar.write(conn, iid, settings["sidecar_location"])
        except OSError as e:
            emit("warning", message=f"Could not write the sidecar file: {e.strerror}", path=path)

    def is_postponed(iid: int) -> bool:
        """Has a grade that only misses what this Mac has to do. To be graded again is another matter, unless that was in this run."""
        return (not a.force or iid in just_postponed) and conn.execute("SELECT 1 FROM postponed WHERE image_id=?", (iid,)).fetchone() is not None

    def may_be_next(iid: int, agreed) -> bool:
        return iid in agreed and not is_postponed(iid)

    handled: set[int] = set()
    just_postponed: set[int] = set()  # may be put into the list once more, when this Mac can be used again
    good = failed = 0
    app = os.getppid()

    def look_again() -> list[int]:
        try:
            return [i for i in waiting() if i not in handled or i in just_postponed and not away.mac_is_free]
        except EngineError:
            coming[:] = []  # nobody writes the list any more
            return todo  # keep going with the list from before

    def may_catch_up() -> bool:
        """Asked before the end. The app lists the images that miss a check a moment before the switch is off, so both are looked at again."""
        end = time.monotonic() + 1.5
        while just_postponed and away.mac_is_free and time.monotonic() < end and not stopped():
            with contextlib.suppress(EngineError):
                if just_postponed.isdisjoint(waiting()):
                    break
            time.sleep(0.1)
        if just_postponed and not away.mac_is_free:
            todo[:] = look_again()
        return bool(todo or coming)

    while todo or coming or may_catch_up():
        if stopped():
            emit("cancelled", done=len(handled))
            return None
        if not todo:
            if os.getppid() != app:
                break  # whoever was downloading is gone
            time.sleep(0.1)
            todo = look_again()
            continue
        agreed = may_go()
        if away and away.mac_is_free:  # only what may be sent, and only while there is a rented GPU
            iid = next((i for i in todo if may_be_next(i, agreed)), None) if away.pods()[0] else None
            if iid is None:
                if os.getppid() != app:
                    break
                time.sleep(0.2)
                todo = look_again()
                continue
            todo.remove(iid)
        else:
            iid = todo.pop(0)
        handled.add(iid)
        row = image(iid)
        if is_postponed(iid):
            if a.wait and indexer.is_away(row["path"]) and os.getppid() == app:  # its copy just left, and the app gets it again
                handled.discard(iid)
                time.sleep(0.1)
                todo = look_again()
                continue
            just_postponed.discard(iid)
            try:
                result = analysis.finish_image(conn, row, settings, _live(iid, row["path"]))
            except ImageProblem as e:  # the grade stays as it is
                result = {}
                if not indexer.is_away(row["path"]):
                    conn.execute("DELETE FROM postponed WHERE image_id=?", (iid,))
                emit("warning", message=str(e), path=row["path"])
            if result is not None:
                if result:
                    save_analysis(conn, iid, result)
                    write_sidecar(iid, row["path"])
                    for sheet in sheets.follow(conn, iid):
                        write_sidecar(sheet, image(sheet)["path"])
                    good += 1
                if a.follow:
                    todo = look_again()
                emit("progress", done=len(handled), total=len(handled) + len(todo), path=row["path"], image_id=iid)
                continue
        if only_a_sheet(iid):
            sheets.follow(conn, sheets.shown_by(conn, iid))
            write_sidecar(iid, row["path"])
            good += 1
            if a.follow:
                todo = look_again()
            emit("progress", done=len(handled), total=len(handled) + len(todo), path=row["path"], image_id=iid)
            continue
        if ahead:
            ahead.plan([row if i == iid else image(i) for i in [iid, *todo[:ahead.count]] if i in agreed and (i == iid or not (is_postponed(i) or only_a_sheet(i)))])
        try:
            result = analysis.analyze_image(conn, row, settings, a.quick, _live(iid, row["path"]), **({"away": away, "ahead": ahead} if iid in agreed else {}))
        except PutBack:
            handled.discard(iid)
            _live(iid, row["path"])(kind="putback")
            continue  # and stop
        save_analysis(conn, iid, result)
        if _postponed(result["analysis"]):
            just_postponed.add(iid)
        if err := result["analysis"].get("error"):
            failed += 1
            emit("warning", message=err, path=row["path"])
        else:
            good += 1
        write_sidecar(iid, row["path"])
        for sheet in sheets.follow(conn, iid):
            write_sidecar(sheet, image(sheet)["path"])
        if a.follow:
            todo = look_again()
        if ahead and iid in agreed and (speed := away.speed.image_done()):
            _live(iid, row["path"])(kind="speed", **speed)
        emit("progress", done=len(handled), total=len(handled) + len(todo), path=row["path"], image_id=iid)
    return good, failed


def _close_ups(conn, a, settings: dict):
    """The rented GPU, when the person turned it on, and what tells for which images they agreed to it. That list can grow while this runs."""
    if not a.remote or a.quick or settings["remote_enabled"] != "1":
        return None, frozenset
    from .analysis import remote
    pod_key = keys().get("pod_key") or ""
    if not pod_key and not (settings.get("remote_whole") == settings.get("remote_only") == "1"):  # then it waits for one
        return None, frozenset
    here, where = threading.get_ident(), conn.execute("PRAGMA database_list").fetchone()["file"]

    def save(iid: int, crops: list[dict]) -> None:
        if threading.get_ident() == here:
            return _record_sent(conn, iid, crops)
        with contextlib.closing(db.connect(where)) as own:  # a connection belongs to one thread
            _record_sent(own, iid, crops)

    known: frozenset[int] = frozenset(db.read_ids(conn, a.remote))

    def agreed() -> frozenset[int]:
        nonlocal known
        with contextlib.suppress(EngineError, OSError):  # the app removes the list at the end
            known = frozenset(db.read_ids(conn, a.remote))
        return known

    return remote.CloseUps(pod_key, settings, save, stopped), agreed


def cmd_remote(conn, a) -> dict:
    """The pod itself. `run` and `resume` keep going until they are stopped, their standard input closes, or a limit is reached."""
    from .analysis import remote, rental

    key = keys()
    if not key.get("api_key"):
        raise EngineError("There is no Runpod key yet. Add it in Settings.")
    if a.action == "stop":  # needs no library, so a locked or damaged one can't keep a pod running
        return rental.clean_up(key["api_key"], place=a.place)
    if a.action == "resume":
        return rental.resume(key["api_key"], key.get("pod_key", ""), stopped)
    settings = db.settings(conn)
    conn.close()  # a pod can take an hour, and the library's disk may have to be ejected
    if a.action == "check":
        return rental.check(key["api_key"], settings)
    if settings["remote_enabled"] != "1":
        raise EngineError("Using a rented GPU is turned off in Settings.")
    # What the person agreed to for this one pod. The same highest values apply.
    settings.update({k: v for k, v in (("remote_max_minutes", a.minutes), ("remote_spend_limit", a.spend)) if v is not None})
    return rental.rent(key["api_key"], key.get("pod_key", ""), settings, stopped, a.place or 1)


def cmd_remove_folder(conn, a) -> dict:
    """Forget a folder. Files on disk, and their sidecars, are left alone."""
    path = os.path.realpath(os.path.expanduser(a.path))
    if a.source:
        n = conn.execute("DELETE FROM source_dirs WHERE path IN (?,?)", (path, a.path)).rowcount
        conn.execute("DELETE FROM source_files WHERE substr(path, 1, ?) = ?", (len(path) + 1, path + "/"))
        images = 0
    else:
        images = conn.execute("SELECT COUNT(*) FROM images i JOIN roots r ON r.id=i.root_id WHERE r.path IN (?,?)", (path, a.path)).fetchone()[0]
        n = conn.execute("DELETE FROM roots WHERE path IN (?,?)", (path, a.path)).rowcount
    if not n:
        raise EngineError(f"This folder is not in the library: {a.path}")
    return {"removed": path, "images": images}


RULES = 7  # raise this when the same model answers should give different issues


def apply_rules(conn) -> int:
    """Work out the issues of earlier analyses again from the model's saved answers, once per change of the rules."""
    from .analysis import findings, prompts
    from .analysis.images import crop_scale
    from .analysis.people import unsure_faces
    from .workflow import wants_likeness

    if int(db.settings(conn).get("grading_rules") or 0) >= RULES:
        return 0
    changed = []
    with db.transaction(conn):
        for r in conn.execute("""SELECT a.image_id, a.raw_json, i.width, i.height FROM analyses a JOIN images i ON i.id=a.image_id
                                 WHERE a.grade IS NOT NULL AND a.raw_json IS NOT NULL""").fetchall():
            try:
                raw = json.loads(r["raw_json"])
                for c in raw["crops"]:
                    c.setdefault("enlarged", crop_scale(c["box"], r["width"], r["height"]))
                faces = (raw.get("vision") or {}).get("faces", [])
                issues, _ = findings.combine(raw["full"], raw["crops"], prompts.CATEGORIES, [f["box"] for f in faces], raw.get("again"), unsure_faces(faces))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue  # saved by an older version in another form
            before = conn.execute("SELECT category, severity, confidence, description FROM issues WHERE image_id=? AND detector LIKE 'vlm:%'", (r["image_id"],)).fetchall()
            if sorted(tuple(x) for x in before) == sorted((x["category"], x["severity"], x["confidence"], x["description"]) for x in issues):
                continue
            conn.execute("DELETE FROM issues WHERE image_id=? AND detector LIKE 'vlm:%'", (r["image_id"],))
            _insert_issues(conn, r["image_id"], issues)
            changed.append(r["image_id"])
        for r in conn.execute("""SELECT i.id, i.positive_prompt, COUNT(*) AS n FROM images i JOIN image_sources s ON s.image_id=i.id
                                 WHERE i.has_likeness_transfer=0 GROUP BY i.id""").fetchall():
            if wants_likeness(r["positive_prompt"], r["n"]):
                conn.execute("UPDATE images SET has_likeness_transfer=1, likeness_method='Requested in the prompt' WHERE id=?", (r["id"],))
                conn.execute("""UPDATE analyses SET likeness_reason='The prompt asks to keep the face, but it has not been compared yet. Once the source image is found, choose Analyze Again'
                                WHERE image_id=? AND likeness_verdict='not_graded'""", (r["id"],))
        conn.execute("INSERT OR REPLACE INTO settings(key, value) VALUES ('grading_rules', ?)", (str(RULES),))
    sheets.recheck(conn)
    sheets.link(conn)
    cmd_regrade(conn, None)
    location = db.settings(conn)["sidecar_location"]
    for r in conn.execute("SELECT image_id FROM analyses WHERE grade IS NOT NULL").fetchall():
        try:
            sidecar.write(conn, r["image_id"], location)
        except OSError as e:
            emit("warning", message=f"Could not update the sidecar file: {e.strerror}")
    return len(changed)


def cmd_regrade(conn, a) -> dict:
    """Apply the current pass marks to finished analyses without looking at any image again."""
    from .analysis import grading, likeness

    s = db.settings(conn)
    pass_at, fail_below = float(s["pass_at"]), float(s["fail_below"])
    like_pass, like_fail = float(s["likeness_pass_cosine"]), float(s["likeness_fail_cosine"])
    with db.transaction(conn):
        for r in conn.execute("SELECT * FROM analyses WHERE grade IS NOT NULL").fetchall():
            like = r["likeness_verdict"]
            if like != "not_graded" and r["likeness_cosine"] is not None:
                like = "pass" if r["likeness_cosine"] >= like_pass else "fail" if r["likeness_cosine"] < like_fail else "review"
            if (like == "fail") != (r["likeness_verdict"] == "fail"):
                # a likeness failure is also an issue that lowers the grade
                if like == "fail":
                    conn.execute("INSERT INTO issues(image_id,category,severity,confidence,description,detector) VALUES (?,'likeness',4,0.8,'The face does not match the source photo.','likeness')", (r["image_id"],))
                else:
                    conn.execute("DELETE FROM issues WHERE image_id=? AND detector='likeness'", (r["image_id"],))
            issues = [dict(x) for x in conn.execute("SELECT * FROM issues WHERE image_id=?", (r["image_id"],))]
            g = grading.grade(issues, s, like)
            if (g["verdict"], g["grade"], like) != (r["verdict"], r["grade"], r["likeness_verdict"]):
                score = likeness.to_score(r["likeness_cosine"], like_pass, like_fail) if r["likeness_cosine"] is not None else r["likeness_score"]
                conn.execute("UPDATE analyses SET grade=?, letter=?, verdict=?, summary=?, likeness_verdict=?, likeness_score=? WHERE image_id=?",
                             (g["grade"], g["letter"], g["verdict"], g["summary"], like, score, r["image_id"]))
    sheets.follow(conn)
    return {"regraded": conn.execute("SELECT COUNT(*) FROM analyses WHERE grade IS NOT NULL").fetchone()[0], "pass_at": pass_at, "fail_below": fail_below}


def cmd_sidecars(conn, a) -> dict:
    ids, loc, n = db.read_ids(conn, a.ids_file), db.settings(conn)["sidecar_location"], 0
    emit("start", command="sidecars", total=len(ids))
    for iid in ids:
        n += sidecar.write(conn, iid, loc)
    return {"written": n}


def cmd_plan(conn, a) -> dict:
    p = organize.plan(conn, a.template, a.dest, db.read_ids(conn, a.ids_file), a.dedupe)
    # It lists file names and subjects, so only this user can read it.
    with open(a.out, "w", encoding="utf-8", opener=lambda path, flags: os.open(path, flags, 0o600)) as f:
        json.dump({k: p[k] for k in ("version", "template", "dest", "moves", "duplicates")}, f, ensure_ascii=False)
    return {"moves": len(p["moves"]), "duplicates": len(p["duplicates"]), "unchanged": p["unchanged"], "conflicts": p["conflicts"], "plan": os.path.abspath(a.out)}


def _request() -> dict:
    """What the app asks for, on standard input like the keys, because a prompt is nobody else's business."""
    try:
        found = json.loads(keys().get("request", ""))
        if isinstance(found, dict):
            return found
    except ValueError:
        pass
    raise EngineError("The app's question didn't arrive. Try again.")


def _file_of(conn, image_id) -> tuple[sqlite3.Row, Path]:
    """An image that can be read. One in iCloud is downloaded; the app removes that copy again."""
    image = conn.execute("SELECT * FROM images WHERE id=?", (image_id,)).fetchone()
    path = Path(image["path"]) if image else None
    try:
        organize._download(str(path), stopped)
    except (TypeError, FileNotFoundError):
        raise EngineError("The image is no longer where it was. Choose Refresh, then try again.") from None
    except organize._Stopped:
        raise
    except OSError as e:
        raise EngineError(e.strerror or "The image can't be read.") from e
    return image, path


def cmd_describe(conn, a) -> dict | None:
    from .analysis import describe

    q = _request()
    try:
        image, path = _file_of(conn, q.get("image_id"))
    except organize._Stopped:
        return emit("cancelled", done=None)
    emit("start", command="describe", total=1)
    text = {k: v if isinstance(v := q.get(k), str) else "" for k in ("mode", "style", "replace", "item", "wish")}
    return {"prompt": describe.write(path, db.settings(conn)["vision_model"], **text)}


NO_LAYOUT = ("ComfyUI's list of workflows needs the editor's layout, and this workflow has none that could be filled in. "
             "Use Run Now, or save the workflow and drag it into ComfyUI.")


def cmd_workflow(conn, a) -> dict | None:
    """Fills a prompt into the workflow of an image or a recipe, and hands it back or on to ComfyUI."""
    q, action = _request(), a.action
    away = q.get("address") if isinstance(q.get("address"), str) else ""
    if action in ("save", "run"):
        away = comfy.address(away)
        if not comfy.is_here(away) and q.get("may_leave") is not True:
            raise EngineError("Nothing was sent, because this ComfyUI isn't on this Mac and you weren't asked first.")
        if not comfy.is_here(away) and q.get("uses_image") and q.get("image_may_leave") is not True:
            raise EngineError("Nothing was sent, because the image would leave this Mac and you weren't asked about that first.")
    uses_image, recipe = bool(q.get("uses_image")), None
    if q.get("recipe_id") is not None:
        recipe = conn.execute("SELECT filename, prompt_data, workflow_data FROM recipes WHERE id=?", (q["recipe_id"],)).fetchone()
        if not recipe:
            raise EngineError("This recipe was deleted. Choose another workflow.")
        texts, filename = {"prompt": recipes.unpack(recipe["prompt_data"]), "workflow": recipes.unpack(recipe["workflow_data"])}, recipe["filename"]
    if not recipe or uses_image:
        try:
            image, path = _file_of(conn, q.get("image_id"))
        except organize._Stopped:
            return emit("cancelled", done=None)
    if not recipe:
        try:
            texts, filename = recipes.embedded_texts(path), image["filename"]
        except Exception as e:  # noqa: BLE001 - an odd or damaged file
            raise EngineError("The workflow in this image can't be read.") from e
    work = remix.Remix(texts.get("prompt"), texts.get("workflow"), filename)
    if action == "look":
        slots = work.slots()
        work.set_prompt("x")
        return {"slots": slots, "opens": work.editor is not None}
    prompt = q.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise EngineError("There is no prompt yet.")
    work.set_prompt(prompt.strip())
    name = Path(filename).stem[:60] + " new prompt"
    if uses_image:
        slot = work.slot(q.get("slot"))  # before anything is sent
        if action == "save" and not work.editor:
            raise EngineError(NO_LAYOUT)
        # With a name of its own, so nothing in ComfyUI's input folder is replaced.
        work.set_image(slot, image["filename"] if action == "export" else comfy.upload(away, path, f"comfy-output-org-{uuid.uuid4().hex[:12]}.png"))
    if action == "run":
        work.new_seed()
    done = work.texts()
    if action == "save":
        if not done["editor"]:
            raise EngineError(NO_LAYOUT)
        return {"name": comfy.save(away, name, done["editor"])}
    if action == "run":
        return comfy.run(away, done["api"], done["editor"])
    return {**done, "name": name}


def cmd_comfy(a) -> dict:
    where = _request().get("address")
    return {"found": [comfy.look(comfy.address(where))] if isinstance(where, str) and where.strip() else comfy.find()}


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="imageorg", description=__doc__)
    p.add_argument("--db", default=os.environ.get("IMAGEORG_DB"))
    p.add_argument("--version", action="version", version=__version__)
    sub = p.add_subparsers(dest="command", required=True)

    def add(name, **kw):
        return sub.add_parser(name, **kw)

    def scope(q, required=True):
        g = q.add_mutually_exclusive_group(required=required)
        g.add_argument("--all", action="store_true")
        g.add_argument("--ids-file")

    for name in ("init", "doctor", "setup", "models", "regrade", "versions"):
        add(name)
    q = add("index")
    q.add_argument("paths", nargs="+")
    q.add_argument("--source-dir", action="append", default=[])
    q.add_argument("--include-cloud", action="store_true", help="also read iCloud-only files, which downloads them")
    q = add("analyze")
    scope(q)
    q.add_argument("--force", action="store_true")
    q.add_argument("--quick", action="store_true", help="full image only, no face and hand close-ups")
    q.add_argument("--follow", action="store_true", help="read the ids file again before each image, so it can be edited while this runs")
    q.add_argument("--model")
    q.add_argument("--limit", type=int)
    q.add_argument("--wait", action="store_true", help="with --follow: images in the list that are only in iCloud are on their way, so wait until they arrive or are taken out of the list")
    q.add_argument("--remote", metavar="IDS_FILE", help="only for these images, close-ups may go to the rented GPU; the pods' keys come on standard input")
    q = add("remote", help="rent, delete or check a GPU on Runpod; keys come on standard input")
    q.add_argument("action", choices=("run", "resume", "stop", "check"))
    q.add_argument("--minutes", help="with run: the longest time for this pod, instead of the setting")
    q.add_argument("--spend", help="with run: the most to spend on this pod in US dollars, instead of the setting")
    q.add_argument("--place", type=int, choices=range(1, 5), help="with run and stop: which of the pods that work side by side. Only the first can outlive the app. Without it, stop deletes all")
    q = add("plan")
    q.add_argument("--template", required=True)
    q.add_argument("--dest", required=True)
    q.add_argument("--out", required=True)
    q.add_argument("--dedupe", action="store_true", help="plan to move extra copies of the same image to the Trash")
    scope(q)
    add("apply").add_argument("--plan", required=True)
    add("trash").add_argument("--ids-file", required=True)
    q = add("save-recipes", help="keep the workflow, prompt, settings and a small preview of these images, whatever happens to the files")
    q.add_argument("--ids-file", required=True)
    q.add_argument("--picked", action="store_true", help="the person chose each of these: the recipe shows it, and is one to try again")
    q = q.add_mutually_exclusive_group()
    q.add_argument("--include-cloud", action="store_true", help="download images that are only in iCloud, because the workflow is inside the file")
    q.add_argument("--without-file", action="store_true", help="save images that are only in iCloud without their workflow")
    add("describe", help="write a prompt from an image; the request comes on standard input")
    add("workflow", help="fill a prompt into the workflow of an image or recipe; the request comes on standard input").add_argument("action", choices=("look", "export", "save", "run"))
    add("comfy", help="look for a running ComfyUI; the request comes on standard input")
    add("undo").add_argument("--batch", type=int)
    q = add("remove-folder")
    q.add_argument("path")
    q.add_argument("--source", action="store_true", help="remove a source photo folder instead of a library folder")
    scope(add("sidecars"), required=False)
    for name, text in (("copy-library", "copy the library to another folder and compare the two"), ("check-library", "compare a copy with the library again")):
        q = add(name, help=text)
        q.add_argument("--to", required=True)
        q.add_argument("--opens-at", required=True, help="the folder the copy will be used from")
    add("trash-sidecars", help="move sidecars to the Trash when the library holds the same content").add_argument("--count", action="store_true", help="only count them")
    add("probe-cloud", help="read the start of one iCloud-only image and report whether the whole file was downloaded").add_argument("path", nargs="?")
    return p


def run(a) -> dict | None:
    if a.command == "setup":
        from . import analysis
        return {"models_dir": str(analysis.setup_models(emit))}
    if a.command == "models":
        from . import analysis
        return {"models": analysis.list_vision_models()}
    if a.command == "comfy":
        return cmd_comfy(a)
    if a.command == "remote" and a.action in ("stop", "resume"):
        return cmd_remote(None, a)
    conn = db.connect(a.db)
    try:
        match a.command:
            case "init":
                relocate.settle(conn)
                return {"db": os.path.abspath(a.db or db.default_path())}
            case "copy-library":
                return relocate.copy(conn, Path(a.to), Path(a.opens_at), stopped)
            case "check-library":
                return relocate.check(conn, Path(a.to), Path(a.opens_at), stopped)
            case "trash-sidecars":
                return (tidy.count if a.count else tidy.trash_sidecars)(conn, stopped)
            case "doctor":
                from . import analysis
                checks = analysis.doctor_checks(db.settings(conn))
                return {"checks": checks, "ok": all(c["ok"] for c in checks)}
            case "index":
                result = indexer.index(conn, a.paths, a.source_dir, a.include_cloud, stopped)
                if result is not None:
                    result["regraded"] = apply_rules(conn)
                return result
            case "analyze":
                return cmd_analyze(conn, a)
            case "remote":
                return cmd_remote(conn, a)
            case "plan":
                return cmd_plan(conn, a)
            case "apply":
                return organize.apply(conn, a.plan, stopped)
            case "trash":
                return organize.trash(conn, db.read_ids(conn, a.ids_file), stopped)
            case "save-recipes":
                return recipes.save(conn, db.read_ids(conn, a.ids_file), stopped, a.picked, a.include_cloud, a.without_file)
            case "describe":
                return cmd_describe(conn, a)
            case "workflow":
                return cmd_workflow(conn, a)
            case "undo":
                return organize.undo(conn, a.batch)
            case "sidecars":
                return cmd_sidecars(conn, a)
            case "remove-folder":
                return cmd_remove_folder(conn, a)
            case "versions":
                return versions.update(conn, stopped) or emit("cancelled", done=None)
            case "regrade":
                return cmd_regrade(conn, a)
            case "probe-cloud":
                from . import cloudprobe
                return cloudprobe.probe(conn, a.path)
    finally:
        conn.close()


def main(argv: list[str] | None = None) -> int:
    global _stop
    _stop = False
    sealed.forget()
    a = parser().parse_args(argv)
    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)
    with contextlib.suppress(AttributeError, ValueError, OSError):  # standard error may be no real file
        faulthandler.register(signal.SIGUSR1, all_threads=True)  # the app asks what every thread is doing when nothing happens any more
    try:
        result = run(a)
        if result is not None:
            emit("result", **result)
        return 0
    except EngineError as e:
        emit("error", message=str(e))
    except BrokenPipeError:
        os._exit(1)
    except Exception as e:
        if isinstance(e, (sqlite3.Error, OSError)) and is_away():
            emit("error", message=f"The drive or disk image with the library was closed. Finished work is kept. {AWAY}")
            return 1
        traceback.print_exc(file=sys.stderr)
        emit("error", message=f"Something unexpected went wrong ({type(e).__name__}). Details are in the log.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
