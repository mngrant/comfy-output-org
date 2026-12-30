"""A run must never stand still because something about one image that arrived from iCloud went wrong."""
import signal
import subprocess
import sys
import threading
import time

import pytest

from imageorg import cli
from imageorg.common import EngineError
from test_remote import cli_ready, cloud, image, images, no_internet, ollama, runpod  # noqa: F401 - most are fixtures


@pytest.mark.parametrize("problem", [EngineError("The library is away."), TypeError("odd"), ValueError("odd"), cli.sqlite3.DatabaseError("odd")])
@pytest.mark.parametrize("part", ["versions.take_arrived", "sheets.link", "resolve_sources"])
def test_a_problem_with_one_arrival_does_not_end_the_watch(part, problem, conn, image, images, ollama, cloud, tmp_path, monkeypatch, events):
    run = cli_ready(conn, image, tmp_path, monkeypatch)
    from imageorg import indexer, sheets, versions
    owner, name = {"versions.take_arrived": (versions, "take_arrived"), "sheets.link": (sheets, "link"), "resolve_sources": (indexer, "resolve_sources")}[part]
    real, calls = getattr(owner, name), []

    def once(*a, **k):
        calls.append(1)
        if len(calls) == 1:
            raise problem
        return real(*a, **k)

    monkeypatch.setattr(owner, name, once)
    ids = tmp_path / "ids.txt"
    ids.write_text("1\n2\n3\n")

    def download():
        for iid in (1, 2, 3):
            time.sleep(0.2)
            cloud.here.add(iid)

    thread = threading.Thread(target=download)
    thread.start()
    started = time.monotonic()
    monkeypatch.setattr(cli, "stopped", lambda: time.monotonic() - started > 4)
    cli.main(["--db", run.arguments[1], "analyze", "--ids-file", str(ids), "--follow", "--wait"])
    thread.join()
    last = events()[-1]
    assert last["event"] == "result" and last["analyzed"] == 3, last


def test_a_silent_engine_says_what_it_is_doing(conn, image, tmp_path):
    """The app asks for this before it ends an engine that stands still."""
    conn.execute("UPDATE images SET status='cloud_only', path='/nowhere/1.png'")
    ids = tmp_path / "ids.txt"
    ids.write_text("1\n")
    waits = "import sys, time; from imageorg import analysis, cli; analysis.preflight = lambda s: None; sys.exit(cli.main(sys.argv[1:]))"
    where = conn.execute("PRAGMA database_list").fetchone()["file"]
    engine = subprocess.Popen([sys.executable, "-c", waits, "--db", where, "analyze", "--ids-file", str(ids), "--follow", "--wait"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True)
    try:
        assert '"start"' in engine.stdout.readline()
        time.sleep(0.3)
        engine.send_signal(signal.SIGUSR1)
        time.sleep(0.3)
        assert engine.poll() is None  # it only answers
        engine.terminate()
        said, report = engine.communicate(timeout=10)
    finally:
        engine.kill()
    assert '"cancelled"' in said and "cli.py" in report and "_watch_cloud" in report
