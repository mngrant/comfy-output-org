"""The life of one rented pod: create, wait, watch, delete. Runs as its own process for as long as the app needs the pod.

A pod costs money until it is deleted, so every way out of `rent` deletes it. If this process is killed, the note on disk
lets the next start delete it, and the pod also ends itself (see pod/gatekeeper.py).

The one exception is chosen by the person: with `remote_keep_minutes`, a pod outlives the app, so that `resume` can pick
it up at the next launch. It never lives longer than the same limits allow, because the pod counts the time itself.

Several pods can work side by side. Each has a place from 1 to MOST_PODS with its own process, note, lock and limits, so
whatever happens to one leaves the others alone. Only the pod in the first place is ever kept.
"""
from __future__ import annotations

import base64
import contextlib
import datetime
import fcntl
import hashlib
import json
import os
import re
import sys
import threading
import time
from collections.abc import Callable
from pathlib import Path
from urllib.parse import quote, urlencode

from ..common import EngineError, emit, home
from .remote import PREFIX, RemoteProblem, call_api, call_pod, note_path, places, pod_name, read_note

POLL = 5.0
STEPS = ("software", "model", "loading")  # of starting. Nothing answers during the first, and Runpod calls the pod running after it
START_LIMIT = 20 * 60  # a pod that is not ready by then won't be
UNPACK_LIMIT = 10 * 60  # Runpod doesn't say whether it can unpack the smaller server software. The standard one took 2 to 5 minutes
SILENCE = 180  # the pod ends itself when this Mac says nothing for so long
_TRIES = 6
_PAUSE = 0.5  # doubles with every try
_GONE = ("TERMINATED",)
_WEIGHTS = "/weights"
_KEPT = "kept"
_MONEY_UP, _TIME_UP = "The spending limit was reached.", "The maximum time was reached."
_JUST_BEFORE = 60  # Runpod and the pod count the time themselves, and may be a little ahead of this Mac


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


def _program() -> bytes:
    return (Path(__file__).parent / "pod/gatekeeper.py").read_bytes()


def _version() -> str:
    """A pod runs the program it was started with. After an update of this one, they may not understand each other."""
    return hashlib.sha256(_program()).hexdigest()[:16]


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
    path = note_path(note.get("place", 1))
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
                note_path(note.get("place", 1)).unlink(missing_ok=True)
                return
        except RemoteProblem as e:
            problem = e
            if e.status in (401, 403):
                break
    raise EngineError(
        f"The rented GPU could not be deleted{f' ({problem})' if problem else ''}. It may still cost money. "
        f"Open console.runpod.io, choose Pods and delete “{note['name']}”.")


@contextlib.contextmanager
def _only_one(wait: float, place: int = 1):
    """Two processes must not look after the same pod at the same time."""
    home().mkdir(parents=True, exist_ok=True)
    with open(note_path(place).with_suffix(".lock"), "w") as lock:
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


def clean_up(key: str, wait: float = 60, place: int | None = None) -> dict:
    """Deletes the pod that an earlier run left behind in this place, or in all of them. One that can't be deleted doesn't
    keep the others."""
    deleted, problem, end = 0, None, time.monotonic() + wait
    for spot in [place] if place else places():
        try:
            with _only_one(max(0.0, end - time.monotonic()), spot):
                if note := read_note(spot):
                    delete(key, note)
                    deleted += 1
        except EngineError as e:
            problem = problem or e
    if problem:
        raise problem
    return {"deleted": deleted}


# ---- renting ----

def _create_body(name: str, pod_key: str, gpu: str, settings: dict, lifetime: float, idle: float, silence: float = SILENCE) -> dict:
    plan = template()
    body = plan["request"]
    if image := settings.get("remote_image"):
        if not re.fullmatch(r"vllm/vllm-openai:[\w.-]{1,100}", image):
            raise EngineError("The server software for the rented GPU has to be an official vLLM image. Choose one in Settings.")
        body["image"] = image
    end = datetime.datetime.now(datetime.UTC) + datetime.timedelta(seconds=lifetime)
    body.update(name=name, stopAt=end.strftime("%Y-%m-%dT%H:%M:%SZ"))
    body["gpu"]["id"] = gpu
    body["env"].update(
        CLOSE_UPS_PROGRAM=base64.b64encode(_program()).decode(), CLOSE_UPS_KEY=pod_key, CLOSE_UPS_MODEL=settings["remote_model"],
        CLOSE_UPS_REVISION=settings["remote_model_revision"], CLOSE_UPS_SERVE=json.dumps(plan["serve"]),
        CLOSE_UPS_SILENCE_SECONDS=str(round(silence)), CLOSE_UPS_IDLE_SECONDS=str(round(idle)), CLOSE_UPS_LIFETIME_SECONDS=str(round(lifetime)))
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

    @property
    def lost(self) -> bool:
        """The app is gone and never said that the pod should go too."""
        return self._gone.is_set() and not self._stopped()

    def sleep(self, seconds: float) -> None:
        end = time.monotonic() + seconds
        while not self and time.monotonic() < end:
            time.sleep(min(0.2, seconds))


def _tell(**fields) -> None:
    with contextlib.suppress(OSError, ValueError):  # the app may be gone; the pod still has to be deleted
        emit("remote", **fields)


def rent(key: str, pod_key: str, settings: dict, stopped: Callable[[], bool], place: int = 1) -> dict:
    """Owns one pod from creation to deletion. Returns why it ended and about what it cost."""
    limit, idle = _number(settings, "remote_spend_limit", 0.01, 500), _number(settings, "remote_idle_minutes", 1, 60) * 60
    longest, most = _number(settings, "remote_max_minutes", 5, 720) * 60, _number(settings, "remote_max_price", 0.01, 20)
    keep = _number(settings, "remote_keep_minutes", 0, 120) * 60 if place == 1 else 0.0
    unused, silence = max(idle, keep), max(SILENCE, keep)
    if len(pod_key) < 32:
        raise EngineError("The rented GPU needs a longer key.")
    if settings.get("remote_volume") and not settings.get("remote_data_center"):
        raise EngineError("A network volume also needs its data center. Add it in Settings, or clear the volume.")
    watch = _Watch(stopped)
    with _only_one(60, place), _plainly():
        if old := read_note(place):
            delete(key, old)
        options = choices(key, settings)
        note = {"place": place, "name": pod_name(pod_key), "id": None, "state": "starting", "model": settings["remote_model"], "created": time.time(),
                "limit": limit, "longest": longest, "unused": unused, "keep": bool(keep), "program": _version(),
                "compact": "zstd" in (settings.get("remote_image") or template()["request"]["image"])}
        started, price, why, failure, maybe = time.monotonic(), 0.0, "stopped", None, False
        try:
            pod = None
            for option in options:
                if watch:
                    break
                price = option["price"]
                note.update(gpu=option["name"], price=price, created=time.time())
                started = time.monotonic()
                _write_note(note)  # before asking, so a crash in between can't hide a pod
                maybe = True
                try:
                    pod = _create(key, _create_body(note["name"], pod_key, option["gpu"], settings, min(longest, limit / price * 3600), unused, silence))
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
                _tell(state="starting", pod=note["id"], model=note["model"], gpu=note["gpu"], price=price, limit=limit, longest=longest, cost=0.0, seconds=0, step=STEPS[0])
                if price > most:
                    failure = RemoteProblem(f"Runpod wanted ${price:.2f} an hour, more than your limit, so the pod was deleted again.")
                else:
                    why = _look_after(key, pod_key, note, started, watch)
        finally:
            cost = (time.monotonic() - started) / 3600 * price if note["id"] else 0.0
            if why != _KEPT:
                _tell(state="ending", gpu=note.get("gpu"), price=price, limit=limit, cost=round(cost, 4))
                if maybe:
                    delete(key, note)
                else:
                    note_path(place).unlink(missing_ok=True)
            cost = (time.monotonic() - started) / 3600 * price if note["id"] else 0.0
        if failure:
            raise failure
        _tell(state=_KEPT if why == _KEPT else "ended", gpu=note.get("gpu"), price=price, limit=limit, cost=round(cost, 4), message=why)
        return _ended(why, round(cost, 4))


def _ended(why: str, cost: float) -> dict:
    """`limit` tells the app that nothing went wrong: the pod's time or money was used up."""
    return {"ended": why, "cost": cost, "limit": why in (_MONEY_UP, _TIME_UP)}


def _limit_met(note: dict, seconds: float) -> str | None:
    paid = note["limit"] / note["price"] * 3600 if note["price"] else float("inf")
    if seconds < min(paid, note["longest"]) - _JUST_BEFORE:
        return None
    return _MONEY_UP if paid < note["longest"] else _TIME_UP


def _cost(note: dict, started: float) -> float:
    return round((time.monotonic() - started) / 3600 * note["price"], 4)


def resume(key: str, pod_key: str, stopped: Callable[[], bool]) -> dict:
    """Looks after the pod that an earlier launch of the app kept, or deletes it when it can't be used. Never rents one."""
    watch = _Watch(stopped)
    with _only_one(60), _plainly():
        note = read_note()
        if not note:
            return _ended("none", 0.0)
        started = time.monotonic() - max(0.0, time.time() - float(note.get("created") or 0))
        why = _KEPT
        try:
            why = _unusable(key, pod_key, note) or _look_after(key, pod_key, note, started, watch)
        except BaseException:
            why = "stopped"
            raise
        finally:
            if why != _KEPT:
                _tell(state="ending", gpu=note.get("gpu"))
                delete(key, note)
        result = _ended(why, _cost(note, started))
        _tell(state=why if why == _KEPT else "ended", gpu=note["gpu"], cost=result["cost"], message=why)
        return result


def _unusable(key: str, pod_key: str, note: dict) -> str | None:
    """Why the pod in the note can't be picked up again."""
    other = "The rented GPU from before did not fit any more."
    if not note.get("keep") or not note.get("id") or note.get("state") not in ("starting", "ready") or note["name"] != pod_name(pod_key):
        return other
    if note.get("program") != _version():
        return other
    try:
        pod = _look(key, note["id"])
    except RemoteProblem as e:
        if e.status in (401, 403):
            raise
        return None  # Runpod can't be reached right now. `_look_after` finds out whether that lasts.
    if pod is None or pod.get("status") in ("EXITED", "ERROR"):
        return "The rented GPU from before had ended by itself."
    return None if pod.get("name") == note["name"] else other


def _look_after(key: str, pod_key: str, note: dict, started: float, watch: _Watch) -> str:
    """Watches the pod until something ends it, and says what. `_KEPT` when it should go on without us."""
    price, limit = note["price"], note["limit"]
    ready, silent, step, left = note["state"] == "ready", 0, STEPS[0], None
    heard = ready  # whether the pod has said anything, which it can once the server software is there
    while not watch:
        seconds = time.monotonic() - started
        cost = seconds / 3600 * price
        if cost + price * (POLL + 10) / 3600 >= limit:  # deleting takes a moment too
            return _MONEY_UP
        if seconds > note["longest"]:
            return _TIME_UP
        if not ready and seconds > START_LIMIT:
            return "The rented GPU did not start in time."
        try:
            health = call_pod(note["id"], pod_key, "/health", timeout=10)
            silent, heard = 0, True
            if health.get("step") in STEPS:
                step = health["step"]
            if not ready and health.get("ready") is True:
                ready, note["state"] = True, "ready"
                _write_note(note)
            if ready and isinstance(idle := health.get("idle"), (int, float)):
                left = note["unused"] - idle
                if left <= 2 * POLL:  # just before the pod would end itself
                    return f"The rented GPU was unused for {round(note['unused'] / 60)} minutes."
        except RemoteProblem as e:
            silent += 1
            if not e.status and "prove" in str(e):
                return str(e)
            # Nothing answers while the pod is still starting. Ask Runpod whether it is there at all.
            with contextlib.suppress(RemoteProblem):
                pod = _look(key, note["id"])
                if pod is None or pod.get("status") in ("EXITED", "ERROR"):
                    return _limit_met(note, seconds) or "The rented GPU ended by itself."
            if not heard and note.get("compact") and seconds > UNPACK_LIMIT:
                return "Runpod could not start the smaller server software. Choose the standard one in Settings > Rented GPU > Advanced."
            if ready and silent * POLL > 60:
                return _limit_met(note, seconds) or "The rented GPU stopped answering."
        _tell(state="ready" if ready else "starting", pod=note["id"], model=note["model"], gpu=note["gpu"], price=price, limit=limit, longest=note["longest"], cost=round(cost, 4), seconds=round(seconds),
              **({"left": round(left)} if ready and left is not None else {} if ready else {"step": step}))
        watch.sleep(POLL)
    return _KEPT if watch.lost and note["keep"] else "stopped"
