"""The life of one rented pod: create, wait, watch, delete. Runs as its own process for as long as the app needs the pod.

A pod costs money until it is deleted, so every way out of `rent` deletes it. If this process is killed, the note on disk
lets the next start delete it, and the pod also ends itself (see pod/gatekeeper.py).
"""
from __future__ import annotations

import base64
import contextlib
import datetime
import fcntl
import json
import os
import sys
import threading
import time
from collections.abc import Callable
from pathlib import Path
from urllib.parse import quote, urlencode

from ..common import EngineError, emit, home
from .remote import PREFIX, RemoteProblem, call_api, call_pod, note_path, pod_name, read_note

POLL = 5.0
STEPS = ("software", "model", "loading")  # of starting. Nothing answers during the first, and Runpod calls the pod running after it
START_LIMIT = 20 * 60  # a pod that is not ready by then won't be
SILENCE = 180  # the pod ends itself when this Mac says nothing for so long
_TRIES = 6
_PAUSE = 0.5  # doubles with every try
_GONE = ("TERMINATED",)
_WEIGHTS = "/weights"


def _number(settings: dict, key: str, low: float, high: float) -> float:
    try:
        value = float(settings[key])
    except (KeyError, ValueError):
        value = float("nan")
    if not low <= value <= high:  # also catches "not a number"
        raise EngineError("One of the limits for the rented GPU is not a usable number. Check them in Settings.")
    return value


def template() -> dict:
    return json.loads((Path(__file__).parent / "pod/template.json").read_text())


# ---- choosing a GPU ----

def choices(key: str, settings: dict) -> list[dict]:
    """The GPUs from the settings that can be rented on Secure Cloud right now within the price limit, in the chosen order."""
    most = _number(settings, "remote_max_price", 0.01, 20)
    wanted = [name.strip() for name in settings["remote_gpus"].split(",") if name.strip()]
    query = urlencode({"include": "AVAILABILITY", "product": "POD", "minCudaVersion": template()["request"]["gpu"]["minCudaVersion"]})
    offered = {}
    for gpu in call_api(key, "GET", f"/catalog/gpus?{query}").get("gpus") or []:
        price = (gpu.get("price") or {}).get("secure")
        places = {d.get("id") for d in gpu.get("dataCenters") or [] if d.get("availability") != "NONE"}
        here = not settings.get("remote_volume") or settings.get("remote_data_center") in places
        if gpu.get("secure") and isinstance(price, (int, float)) and 0 < price <= most and gpu.get("availability") != "NONE" and here:
            offered[gpu["id"]] = {"gpu": gpu["id"], "name": gpu.get("name") or gpu["id"], "price": price}
    found = [offered[name] for name in wanted if name in offered]
    if not found:
        raise EngineError(f"No GPU from your list can be rented for ${most:.2f} an hour or less right now. Try again later or change the list in Settings.")
    return found


def check(key: str, settings: dict) -> dict:
    """Test Connection, and the price shown before a run. Only reads."""
    with _plainly():
        best = choices(key, settings)[0]
        ours = [p for p in _all_pods(key) if str(p.get("name", "")).startswith(PREFIX)]
    return {**best, "pods": len(ours)}


@contextlib.contextmanager
def _plainly():
    try:
        yield
    except RemoteProblem as e:
        raise EngineError(str(e)) from e


# ---- the note, and deleting ----

def _write_note(note: dict) -> None:
    path = note_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".new")
    with open(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(note, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(temporary, path)


def _all_pods(key: str) -> list[dict]:
    pods, cursor = [], None
    for _ in range(50):
        page = call_api(key, "GET", "/pods" + (f"?{urlencode({'cursor': cursor})}" if cursor else ""))
        pods += page.get("pods") or []
        cursor = (page.get("pagination") or {}).get("nextCursor")
        if not cursor or not page["pagination"].get("hasNextPage", True):
            break
    return pods


def _look(key: str, pod_id: str) -> dict | None:
    try:
        pod = call_api(key, "GET", f"/pods/{quote(pod_id, safe='')}", timeout=15)
    except RemoteProblem as e:
        if e.status == 404:
            return None
        raise
    return None if pod.get("status") in _GONE else pod


def delete(key: str, note: dict) -> None:
    """Deletes the pod in the note and makes sure it is gone. Touches no pod whose name is not exactly the one we gave it."""
    _write_note({**note, "state": "ending"})
    problem = None
    for attempt in range(_TRIES):
        if attempt:
            time.sleep(min(16 * _PAUSE, _PAUSE * 2 ** attempt))
        try:
            if note.get("id"):
                ids = [note["id"]]
            else:  # stopped between asking for the pod and hearing its id
                ids = [p["id"] for p in _all_pods(key) if p.get("name") == note["name"] and p.get("status") not in _GONE]
                if not ids and not attempt:
                    continue  # a brand-new pod may take a moment to show up in the list
            left = False
            for pod_id in ids:
                pod = _look(key, pod_id)
                if pod and pod.get("name") == note["name"]:
                    call_api(key, "DELETE", f"/pods/{quote(pod_id, safe='')}", timeout=20)
                    left = left or _look(key, pod_id) is not None
            if not left:
                note_path().unlink(missing_ok=True)
                return
        except RemoteProblem as e:
            problem = e
            if e.status in (401, 403):
                break
    raise EngineError(
        f"The rented GPU could not be deleted{f' ({problem})' if problem else ''}. It may still cost money. "
        f"Open console.runpod.io, choose Pods and delete “{note['name']}”.")


@contextlib.contextmanager
def _only_one(wait: float):
    """Two processes must not look after pods at the same time."""
    home().mkdir(parents=True, exist_ok=True)
    with open(home() / "rented-pod.lock", "w") as lock:
        end = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.monotonic() > end:
                    raise EngineError("Another part of the app is still looking after a rented GPU.") from None
                time.sleep(0.2)
        yield


def clean_up(key: str, wait: float = 60) -> dict:
    """Deletes a pod that an earlier run left behind."""
    with _only_one(wait):
        note = read_note()
        if note:
            delete(key, note)
        return {"deleted": int(bool(note))}


# ---- renting ----

def _create_body(name: str, pod_key: str, gpu: str, settings: dict, lifetime: float, idle: float) -> dict:
    plan = template()
    body = plan["request"]
    program = (Path(__file__).parent / "pod/gatekeeper.py").read_bytes()
    end = datetime.datetime.now(datetime.UTC) + datetime.timedelta(seconds=lifetime)
    body.update(name=name, stopAt=end.strftime("%Y-%m-%dT%H:%M:%SZ"))
    body["gpu"]["id"] = gpu
    body["env"].update(
        CLOSE_UPS_PROGRAM=base64.b64encode(program).decode(), CLOSE_UPS_KEY=pod_key, CLOSE_UPS_MODEL=settings["remote_model"],
        CLOSE_UPS_REVISION=settings["remote_model_revision"], CLOSE_UPS_SERVE=json.dumps(plan["serve"]),
        CLOSE_UPS_SILENCE_SECONDS=str(SILENCE), CLOSE_UPS_IDLE_SECONDS=str(round(idle)), CLOSE_UPS_LIFETIME_SECONDS=str(round(lifetime)))
    if settings.get("remote_volume"):
        body["mounts"] = {"network": [{"volumeId": settings["remote_volume"], "path": _WEIGHTS}]}
        body["dataCenterIds"] = [settings["remote_data_center"]]
        body["env"]["CLOSE_UPS_VOLUME"] = _WEIGHTS
    return body


def _create(key: str, body: dict) -> dict:
    """Safe to repeat: with the same Idempotency-Key, Runpod returns the pod it already made instead of a second one."""
    for attempt in range(3):
        if attempt:
            time.sleep(4 * _PAUSE * attempt)
        try:
            return call_api(key, "POST", "/pods", body, {"Idempotency-Key": f"{body['name']}-{body['gpu']['id'].replace(' ', '-')}"}, timeout=60)
        except RemoteProblem as e:
            if e.status not in (0, 429) and e.status < 500 or attempt == 2:
                raise
    raise AssertionError


class _Watch:
    """Says when to stop: the app asked, or the app is gone (its end of the pipe closed)."""

    def __init__(self, stopped: Callable[[], bool]):
        self._stopped, self._gone = stopped, threading.Event()
        threading.Thread(target=self._listen, daemon=True).start()

    def _listen(self) -> None:
        source = sys.stdin.fileno()
        with contextlib.suppress(OSError):
            while os.read(source, 1000):
                pass
        self._gone.set()

    def __bool__(self) -> bool:
        return self._stopped() or self._gone.is_set()

    def sleep(self, seconds: float) -> None:
        end = time.monotonic() + seconds
        while not self and time.monotonic() < end:
            time.sleep(min(0.2, seconds))


def _tell(**fields) -> None:
    with contextlib.suppress(OSError, ValueError):  # the app may be gone; the pod still has to be deleted
        emit("remote", **fields)


def rent(key: str, pod_key: str, settings: dict, stopped: Callable[[], bool]) -> dict:
    """Owns one pod from creation to deletion. Returns why it ended and about what it cost."""
    limit, idle = _number(settings, "remote_spend_limit", 0.01, 500), _number(settings, "remote_idle_minutes", 1, 60) * 60
    longest, most = _number(settings, "remote_max_minutes", 5, 720) * 60, _number(settings, "remote_max_price", 0.01, 20)
    if len(pod_key) < 32:
        raise EngineError("The rented GPU needs a longer key.")
    if settings.get("remote_volume") and not settings.get("remote_data_center"):
        raise EngineError("A network volume also needs its data center. Add it in Settings, or clear the volume.")
    watch = _Watch(stopped)
    with _only_one(60), _plainly():
        if old := read_note():
            delete(key, old)
        options = choices(key, settings)
        note = {"name": pod_name(pod_key), "id": None, "state": "starting", "model": settings["remote_model"], "created": time.time()}
        started, price, why, failure, maybe = time.monotonic(), 0.0, "stopped", None, False
        try:
            pod = None
            for option in options:
                if watch:
                    break
                price = option["price"]
                note.update(gpu=option["name"], price=price)
                started = time.monotonic()
                _write_note(note)  # before asking, so a crash in between can't hide a pod
                maybe = True
                try:
                    pod = _create(key, _create_body(note["name"], pod_key, option["gpu"], settings, min(longest, limit / price * 3600), idle))
                    break
                except RemoteProblem as e:
                    failure, maybe = e, not 400 <= e.status < 500  # refused outright: there is no pod
                    if e.status not in (400, 403, 404, 409):  # those can mean "none of this kind left"
                        break
            if pod:
                failure = None
                note["id"] = pod.get("id")  # at once, before anything can wait or fail
                _write_note(note)
                price = note["price"] = max(price, float(pod.get("cost") or 0))
                _write_note(note)
                _tell(state="starting", pod=note["id"], gpu=note["gpu"], price=price, limit=limit, cost=0.0, seconds=0, step=STEPS[0])
                if price > most:
                    failure = RemoteProblem(f"Runpod wanted ${price:.2f} an hour, more than your limit, so the pod was deleted again.")
                else:
                    why = _look_after(key, pod_key, note, started, price, limit, longest, watch)
        finally:
            cost = (time.monotonic() - started) / 3600 * price if note["id"] else 0.0
            _tell(state="ending", gpu=note.get("gpu"), price=price, limit=limit, cost=round(cost, 4))
            if maybe:
                delete(key, note)
            else:
                note_path().unlink(missing_ok=True)
            cost = (time.monotonic() - started) / 3600 * price if note["id"] else 0.0
        if failure:
            raise failure
        _tell(state="ended", gpu=note["gpu"], price=price, limit=limit, cost=round(cost, 4), message=why)
        return {"ended": why, "cost": round(cost, 4)}


def _look_after(key: str, pod_key: str, note: dict, started: float, price: float, limit: float, longest: float, watch: _Watch) -> str:
    ready, silent, step = False, 0, STEPS[0]
    while not watch:
        seconds = time.monotonic() - started
        cost = seconds / 3600 * price
        if cost + price * (POLL + 10) / 3600 >= limit:  # deleting takes a moment too
            return "The spending limit was reached."
        if seconds > longest:
            return "The maximum time was reached."
        if not ready and seconds > START_LIMIT:
            return "The rented GPU did not start in time."
        try:
            health = call_pod(note["id"], pod_key, "/health", timeout=10)
            silent = 0
            if health.get("step") in STEPS:
                step = health["step"]
            if not ready and health.get("ready") is True:
                ready, note["state"] = True, "ready"
                _write_note(note)
        except RemoteProblem as e:
            silent += 1
            if not e.status and "prove" in str(e):
                return str(e)
            # Nothing answers while the pod is still starting. Ask Runpod whether it is there at all.
            with contextlib.suppress(RemoteProblem):
                pod = _look(key, note["id"])
                if pod is None or pod.get("status") in ("EXITED", "ERROR"):
                    return "The rented GPU ended by itself."
            if ready and silent * POLL > 60:
                return "The rented GPU stopped answering."
        _tell(state="ready" if ready else "starting", pod=note["id"], gpu=note["gpu"], price=price, limit=limit, cost=round(cost, 4), seconds=round(seconds),
              **({} if ready else {"step": step}))
        watch.sleep(POLL)
    return "stopped"
