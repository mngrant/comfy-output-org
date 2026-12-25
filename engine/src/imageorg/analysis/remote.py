"""Opt-in: sends close-ups to a GPU you rent on Runpod. The only code in this package that sends anything off this Mac.

What leaves: the pixels of one close-up as a fresh JPEG, and our own fixed question. A whole image, made smaller, only
with a switch of its own (`remote_whole`). Never a file name, a path, a prompt or metadata. Where it may go: Runpod's API, and the pods this app created. ollama.py is separate and
stays limited to this Mac.
"""
from __future__ import annotations

import base64
import collections
import contextlib
import hashlib
import http.client
import io
import json
import os
import re
import ssl
import threading
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from PIL import Image

from ..common import home
from . import prompts
from .images import Box, View, covered, jpeg
from .ollama import BadReply, Pieces, _NoRedirect

API = "https://api.runpod.io/v2"
POD = "https://{id}-8000.proxy.runpod.net"
PREFIX = "comfy-output-org-"
SERVED = "close-ups"  # what the model is called inside the pod
MOST_PODS = 4  # that can be rented side by side
AT_ONCE = 8  # as many as one pod works on together, see --max-num-seqs in pod/template.json
_SPARE = 4  # more that wait inside each pod, so that it has the next picture when it finishes one
PATIENCE = 95.0  # seconds for one close-up; Runpod's proxy gives up after 100
_PATIENCE_WITH_OTHERS = 45.0  # when another pod could answer instead
_MAX_REPLY = 2_000_000
SPOTS = 3  # spot checks for one image, at most
_GIVE_UP_AFTER = 6  # failed views in a row, such as both views of three hands
_ANOTHER_CHANCE = 60.0  # seconds until such a pod is tried again. It costs money either way
_TRIES = 3  # for a picture without a usable answer, when this Mac is kept free
_FACE_SHARE = 0.25  # a hand close-up counts as a picture of a face when it shows more of the face than this, or is more face than this


class RemoteProblem(Exception):
    """The rented GPU or Runpod could not be used. The message is for the person. `status` is 0 when nothing answered."""

    def __init__(self, message: str, status: int = 0):
        super().__init__(message)
        self.status = status


class PutBack(Exception):
    """The person stopped the analysis while an image waited for a rented GPU. It is as if it had never been its turn."""


# No proxies, no redirects, certificates always checked.
_opener = urllib.request.build_opener(
    urllib.request.ProxyHandler({}), _NoRedirect(), urllib.request.HTTPSHandler(context=ssl.create_default_context()))


def pod_address(pod_id: str) -> str:
    if not re.fullmatch(r"[a-z0-9]{6,40}", pod_id):
        raise RemoteProblem("Runpod gave the pod an unexpected name, so nothing is sent to it.")
    return POD.format(id=pod_id)


def call_api(key: str, method: str, path: str, body: dict | None = None, headers: dict | None = None, timeout: float = 30) -> dict:
    """Runpod's own API. The only place the account key goes."""
    return _call(API + path, key, method, body, headers, timeout)


def call_pod(pod_id: str, key: str, path: str, body: dict | None = None, timeout: float = PATIENCE) -> dict:
    """Our program in the rented pod. Gets the key made for that pod, never the account key."""
    return _call(pod_address(pod_id) + path, key, "GET" if body is None else "POST", body, None, timeout)


def _call(url: str, key: str, method: str, body: dict | None, headers: dict | None, timeout: float) -> dict:
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data, {
        "Authorization": f"Bearer {key}", "Accept": "application/json", "User-Agent": "close-ups/1",
        **({"Content-Type": "application/json"} if data else {}), **(headers or {})}, method=method)
    try:
        with _opener.open(request, timeout=timeout) as response:
            reply, end = b"", time.monotonic() + timeout
            while len(reply) <= _MAX_REPLY and (part := response.read1(65536)):
                reply += part
                if time.monotonic() > end:  # a server that dribbles must not hold anyone up
                    raise TimeoutError
    except urllib.error.HTTPError as e:
        with e:
            raise RemoteProblem(_plain(e.code), e.code) from None
    except (urllib.error.URLError, http.client.HTTPException, OSError) as e:
        reason = getattr(e, "reason", e)
        if isinstance(reason, ssl.SSLCertVerificationError):
            raise RemoteProblem("The server could not prove who it is, so nothing was sent.") from None
        raise RemoteProblem("The connection failed or took too long.") from None
    if len(reply) > _MAX_REPLY:
        raise RemoteProblem("The answer was far too long.")
    if not reply:
        return {}
    try:
        answer = json.loads(reply)
    except (ValueError, RecursionError):
        answer = None
    if not isinstance(answer, dict):
        raise RemoteProblem("The answer could not be read.")
    return answer


def _plain(status: int) -> str:
    return {
        401: "Runpod did not accept the key. Check it in Settings.",
        402: "Your Runpod balance is too low to rent a GPU.",
        403: "The Runpod key is not allowed to do this. Check its permissions.",
        429: "Runpod asked to slow down. Try again in a minute.",
    }.get(status, f"Runpod answered with an error ({status}).")


# ---- keys and the note about the current pod ----

def pod_name(pod_key: str) -> str:
    """Ties the pod to its key without giving the key away."""
    return PREFIX + hashlib.sha256(pod_key.encode()).hexdigest()[:16]


def note_path(place: int = 1) -> Path:
    """Every pod has a note of its own. The first is the one that can wait for the next run."""
    return home() / ("rented-pod.json" if place == 1 else f"rented-pod-{place}.json")


def read_note(place: int = 1) -> dict | None:
    """What is known about a pod this app rented. Holds no keys. Written by rental.py."""
    try:
        note = json.loads(note_path(place).read_text())
        return {**note, "place": place} if str(note["name"]).startswith(PREFIX) else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def places() -> range:
    return range(1, MOST_PODS + 1)


@dataclass(frozen=True)
class Pod:
    """A pod that can be asked right now."""
    name: str
    id: str
    key: str
    model: str | None


# ---- close-ups ----

def question(view: View) -> tuple[str, dict]:
    """The fixed question and answer shape. The image's own prompt is always left out. A spot check adds only four numbers."""
    return prompts.question(view.kind, view.factor, view.sheet, None, view.name, view.mark)


def clean_jpeg(part: Image.Image) -> bytes:
    """Pixels only: a new picture, so no EXIF, profile, comment or text can come along."""
    bare = Image.new("RGB", part.size)
    bare.paste(part)
    return jpeg(bare)


def request_body(view: View) -> dict:
    text, schema = question(view)
    return {
        "model": SERVED, "temperature": 0, "seed": 1, "max_tokens": 1500,
        "messages": [
            {"role": "system", "content": prompts.SYSTEM},
            {"role": "user", "content": [
                {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + base64.b64encode(clean_jpeg(view.part)).decode()}},
                {"type": "text", "text": text},
            ]},
        ],
        "response_format": {"type": "json_schema", "json_schema": {"name": view.kind, "schema": schema}},
        "chat_template_kwargs": {"enable_thinking": False},
    }


def fits(value, schema: dict) -> bool:
    """The parts of JSON Schema that prompts.py uses. A rented computer's answer is checked before it counts."""
    match schema["type"]:
        case "object":
            return isinstance(value, dict) and set(value) == set(schema["properties"]) and all(
                fits(value[k], s) for k, s in schema["properties"].items())
        case "array":
            return isinstance(value, list) and len(value) <= schema.get("maxItems", 100) and all(fits(v, schema["items"]) for v in value)
        case "boolean":
            return isinstance(value, bool)
        case "string":
            return isinstance(value, str) and len(value) <= 2000 and value in schema.get("enum", (value,))
        case kind:
            right = isinstance(value, int if kind == "integer" else (int, float)) and not isinstance(value, bool)
            return right and schema.get("minimum", value) <= value <= schema.get("maximum", value)


class _Question:
    """One picture to be checked: by the rented GPU, or by the model on this Mac when that has time and the line is long."""

    def __init__(self, view: View, here: Callable[[View], dict] | None = None, then: Callable[[View, dict], None] | None = None):
        self.sent, self.on, self.model, self.text, self.answer, self.problem, self.seconds = False, None, None, "", None, "", 0.0
        self.can_stay, self.urgent = here is not None, False
        self._view, self._here, self._then = view, here, then
        self._body = request_body(view)
        self._done, self._lock, self._cancelled, self._began = threading.Event(), threading.Lock(), False, 0.0
        self._asked: set[str] = set()  # the pods, by name

    def send(self, run: CloseUps, pod: Pod) -> bool:
        """Asks this pod. False when it gave no answer and another one could be asked. Runs in a thread that can never keep the
        engine from ending."""
        try:
            with self._lock:
                if self._cancelled:
                    raise RemoteProblem("")
                self.sent, self.on, self.model, self._began = True, "runpod", pod.model, time.monotonic()
                self._asked.add(pod.name)
            with run.speed.during(pod.name):
                reply = call_pod(pod.id, pod.key, "/v1/chat/completions", self._body, timeout=min(PATIENCE, _PATIENCE_WITH_OTHERS) if self.can_go(run) else PATIENCE)
            self.seconds = round(time.monotonic() - self._began, 1)
            choice = reply["choices"][0]
            text = choice["message"]["content"]
            answer = json.loads(text)
            if choice.get("finish_reason") != "stop" or not fits(answer, question(self._view)[1]):
                raise ValueError
        except RemoteProblem as e:
            if not self._cancelled:
                run.failed(pod)
                if self.can_go(run):
                    return False
            self._finish(problem=str(e))
        except Exception:  # noqa: BLE001 - whatever came back, somebody is waiting for this to end
            run.failed(pod)  # every pod runs the same model, so another one would answer the same
            self._finish(problem="The rented GPU gave no usable answer.")
        else:
            run.answered(pod)
            self._finish(text, answer)
        return True

    def can_go(self, run: CloseUps) -> bool:
        """There is a pod that hasn't been asked yet."""
        return any(self.suits(p.name) for p in run.pods()[0])

    def suits(self, pod_name: str) -> bool:
        return pod_name not in self._asked

    def give_up(self, why: str) -> None:
        self._finish(problem=why)

    def stay(self) -> bool:
        """Asks the model on this Mac. False when it gave no answer; then the rented GPU can still be asked."""
        with self._lock:
            if self._cancelled:
                return True
            self.on = "mac"
        try:
            answer = self._here(self._view)
        except Exception:  # noqa: BLE001 - this was only an offer to help
            self.on, self.can_stay = None, False
            return False
        self._finish(json.dumps(answer), answer)
        return True

    def _finish(self, text: str = "", answer: dict | None = None, problem: str = "") -> None:
        self.text, self.answer, self.problem = text, answer, problem
        if answer is not None and self._then:
            with contextlib.suppress(Exception):  # a second look that isn't sent now is asked for later
                self._then(self._view, answer)  # before anyone hears of this answer, so what follows from it is on its way by then
        self._body = self._view = self._here = self._then = None
        self._done.set()

    def cancel(self) -> bool:
        """Nothing is sent that hasn't been yet. Says whether it had been."""
        with self._lock:
            self._cancelled = True
            return self.sent

    def wait(self) -> None:
        """Never longer than PATIENCE for a place, and PATIENCE for the answer. The model on this Mac has limits of its own."""
        if self._done.wait(PATIENCE + 1):
            return
        if self.on == "mac":
            self._done.wait()
        elif not self.cancel():
            self.problem = "The rented GPU was too busy."
        elif not self._done.wait(max(0.0, self._began + PATIENCE + 1 - time.monotonic())):
            self.problem = "The rented GPU took too long."


class _Line:
    """The pictures waiting for the rented GPUs, each of which works on AT_ONCE of them together. Whichever is free takes the
    next one, so a slow pod holds nobody up. The image that is being finished goes first. While the line is long, the model
    on this Mac takes pictures from its end."""

    def __init__(self, run: CloseUps):
        self._run, self._waiting, self._change = run, collections.deque(), threading.Condition()
        self._senders: collections.Counter[str] = collections.Counter()  # by pod
        self._hand_checks = 0
        self._helping = False

    def add(self, asked: list[_Question], first: bool = False) -> None:
        with self._change:
            self._waiting.extendleft(reversed(asked)) if first else self._waiting.extend(asked)
            pods, _ = self._run.pods()
            for pod in pods:
                for _ in range(min(AT_ONCE + _SPARE - self._senders[pod.name], len(asked))):
                    self._senders[pod.name] += 1
                    threading.Thread(target=self._send, args=(pod.name,), daemon=True).start()
            self._drop_hopeless()
            self._change.notify_all()

    def hurry(self, asked: _Question) -> None:
        with self._change:
            asked.urgent = True
            if asked in self._waiting:
                self._waiting.remove(asked)
                self._waiting.appendleft(asked)

    def _send(self, name: str) -> None:
        """One of the threads that keep one pod busy."""
        while found := self._next(name):
            asked, pod = found
            if not asked.send(self._run, pod):
                self.add([asked], first=True)  # for another pod

    def _next(self, name: str) -> tuple[_Question, Pod] | None:
        def first() -> _Question | None:
            return next((q for q in self._waiting if q.suits(name)), None)

        with self._change:
            if self._change.wait_for(first, timeout=2):
                if pod := next((p for p in self._run.pods()[0] if p.name == name), None):  # it may have ended while this was waiting
                    asked = first()
                    self._waiting.remove(asked)
                    return asked, pod
                self._drop_hopeless()
            self._senders[name] -= 1
            return None

    def _drop_hopeless(self) -> None:
        """What no pod can answer any more goes back to this Mac at once."""
        pods, why = self._run.pods()
        for asked in [q for q in self._waiting if not any(q.suits(p.name) for p in pods)]:
            self._waiting.remove(asked)
            asked.give_up(why or "The rented GPUs gave no answer.")

    def help_out(self) -> None:
        """Lets the model on this Mac take part, until `stop_helping`."""
        self._helping = True
        threading.Thread(target=self._help, daemon=True).start()

    def look_again(self) -> None:
        """Whether this Mac may help has changed."""
        with self._change:
            self._change.notify_all()

    def stop_helping(self) -> None:
        with self._change:
            self._helping = False
            self._change.notify_all()

    @contextlib.contextmanager
    def hand_check(self):
        """Hand checks use the same GPU as the model on this Mac, and only this Mac can do them, so they go first."""
        with self._change:
            self._hand_checks += 1
        try:
            with self._run.speed.during("model"):
                yield
        finally:
            with self._change:
                self._hand_checks -= 1
                self._change.notify_all()

    def _help(self) -> None:
        while asked := self._last():
            with self._run.speed.during("helping"):
                answered = asked.stay()
            if not answered:
                self.add([asked], first=asked.urgent)

    def _last(self) -> _Question | None:
        with self._change:
            while self._helping:
                # A shorter line is finished by the rented GPU before one answer is written here. With several of them, everything
                # waits for the hand checks, and an answer written here would only slow those down.
                if len(self._waiting) >= AT_ONCE and not self._run.mac_is_free and not self._hand_checks and len(self._run.pods()[0]) == 1:
                    for asked in reversed(self._waiting):
                        if asked.can_stay:
                            self._waiting.remove(asked)
                            return asked
                self._change.wait()
        return None


class Speed:
    """What the last images cost: seconds of one fully used pod, and seconds of the work only this Mac can do. Tells the app
    how many pods are worth it."""

    _IMAGES = 20

    def __init__(self):
        self._lock, self._since = threading.Lock(), time.monotonic()
        self._busy: collections.Counter[str] = collections.Counter()  # what is going on now: pods by name, lines on this Mac, helping
        self._used: collections.Counter[str] = collections.Counter()  # seconds of each
        self._marks: collections.deque[dict] = collections.deque(maxlen=self._IMAGES + 1)

    def _count(self) -> None:
        now = time.monotonic()
        passed, self._since = now - self._since, now
        for what, n in self._busy.items():
            if what.startswith(PREFIX):
                self._used["gpu"] += passed * min(1.0, n / AT_ONCE)
            elif n and what != "helping":  # two models at once are each about half as fast, and with more pods this Mac stops helping
                self._used[what] += passed / (2 if what == "model" and self._busy["helping"] else 1)

    @contextlib.contextmanager
    def during(self, what: str):
        """`what` is a pod's name, "helping", or a line of work only this Mac can do, one after the other: "model" for whatever
        needs a model in Ollama, "images" for getting images ready."""
        self._change(what, 1)
        try:
            yield
        finally:
            self._change(what, -1)

    def _change(self, what: str, by: int) -> None:
        with self._lock:
            self._count()
            self._busy[what] += by

    def image_done(self) -> dict | None:
        """Seconds per image, or None while there is too little to say."""
        with self._lock:
            self._count()
            self._marks.append(dict(self._used))
            before, count = self._marks[0], len(self._marks) - 1
            each = {k: (n - before.get(k, 0)) / max(1, count) for k, n in self._used.items()}
            if count < 5 or not each.get("gpu"):
                return None
            return {"gpu": round(each["gpu"], 2), "mac": round(max(each.get("model", 0), each.get("images", 0)), 2)}


class CloseUps:
    """The rented GPUs for a whole run. `begin` gives each image its own `Sending`, so several can be on their way at once.

    `save(image_id, crops)` puts on record what is about to leave, before it does. Then the record exists even if the
    engine is killed a moment later. What can't be recorded isn't sent.
    """

    def __init__(self, pod_keys: str, settings: dict, save: Callable[[int, list[dict]], None] | None = None, stopped: Callable[[], bool] = lambda: False):
        """`pod_keys`, separated by spaces, can also hold keys of pods that are rented later in this run."""
        self._stopped = stopped
        self.save, self._keys = save, {pod_name(key): key for key in pod_keys.split()}
        self.whole = settings.get("remote_whole") == "1"
        self.kinds = {"hand", "mouth"} | ({"face"} if self.whole or settings.get("remote_faces") == "1" else set()) | ({"full", "scene", "fit", "spot"} if self.whole else set())
        self._failures: collections.Counter[str] = collections.Counter()  # in a row, by pod
        self._failed_at: dict[str, float] = {}
        self.speed = Speed()
        self.line = _Line(self)
        self.mac_is_free = False
        self.keep_mac_free(settings.get("remote_only") == "1")

    def keep_mac_free(self, on: bool) -> None:
        """The person can change this at any time. Only possible when everything may be sent: otherwise nothing would get done."""
        if (on := on and self.whole) != self.mac_is_free:
            self.mac_is_free = on
            self.line.look_again()

    def wait_for_pod(self) -> bool:
        """While this Mac is kept free, everything waits for a rented GPU. False when this Mac may do it after all."""
        while self.mac_is_free:
            if self._stopped():
                raise PutBack
            if self.pods()[0]:
                return True
            time.sleep(0.1)
        return False

    def begin(self, image_id: int) -> Sending:
        """A new image, of which nothing has been sent."""
        return Sending(self, image_id)

    def pods(self) -> tuple[list[Pod], str]:
        """The pods that can be asked now, or why there are none."""
        ready, why = [], "There is no rented GPU at the moment."
        for place in places():
            note = read_note(place)
            if not note or note["name"] not in self._keys or note.get("state") == "ending" or not note.get("id"):
                continue
            if self._failures[note["name"]] >= _GIVE_UP_AFTER and time.monotonic() - self._failed_at[note["name"]] < _ANOTHER_CHANCE:
                why = "The rented GPU failed several times, so it gets a break."
            elif note.get("state") != "ready":
                why = "The rented GPU is still starting."
            else:
                ready.append(Pod(note["name"], note["id"], self._keys[note["name"]], note.get("model")))
        return ready, "" if ready else why

    def failed(self, pod: Pod) -> None:
        self._failures[pod.name] += 1
        self._failed_at[pod.name] = time.monotonic()

    def answered(self, pod: Pod) -> None:
        self._failures[pod.name] = 0


class Sending:
    """One image: asks the rented GPU, and falls back to this Mac for anything it can't answer."""

    def __init__(self, run: CloseUps, image_id: int):
        self._run, self._image, self.whole = run, image_id, run.whole
        self._sent: dict[tuple, tuple[_Question | None, dict]] = {}  # by close-up and view, everything handed over for this image
        self._ahead: dict[tuple, _Question] = {}  # by close-up and view
        self._faces: list[Box] = []
        self._told: set[str] = set()
        self._lock, self._closed = threading.RLock(), False  # a second look is sent by the thread that got the first answer
        self._here: Callable[[View], dict] | None = None
        self._second_look: Callable[[View, dict], list[View]] | None = None

    def start(self, views: list[View], faces: list[Box], here: Callable[[View], dict] | None = None,
              second_look: Callable[[View, dict], list[View]] | None = None) -> None:
        """Send the image's pictures now, all at once, while this Mac does something else. With `here`, the model on this Mac
        may take some of them. `second_look` says what else to send once the whole image or a face was answered."""
        self._faces, self._here, self._second_look = faces, here, second_look
        if self._run.pods()[0]:
            self._send([view for view in views if self._may_go(view)])

    def sent(self) -> list[dict]:
        """What left this Mac for this image, in the form of raw_json's crops, for an image that ends in an error.
        Stops what is still waiting to be sent."""
        with self._lock:
            self._closed = True
            gone = [(place, {**check, "sent": asked.cancel() if asked else True}) for place, (asked, check) in self._sent.items()]
        return _as_crops([(place, check) for place, check in gone if check["sent"]])

    @property
    def mac_is_free(self) -> bool:
        return self._run.mac_is_free

    def ask(self, view: View, record: dict, heard, tell, here: Callable[[], dict]) -> dict:
        """`here` asks the model on this Mac. Notes in `record` where this view was checked."""
        place, check = _place(view), {"view": view.name, "on": "mac", "sent": False}
        record.setdefault("checks", []).append(check)
        def told(**more) -> None:
            if tell:
                tell(kind="checked", part=view.kind, **check, **more)

        if not self._may_go(view):
            told(why="faces")
            with self.only_here():
                return here()
        tries = 0
        while True:
            asked, (pods, why) = self._take(place), self._run.pods()
            if asked is None and pods and view.kind == "spot" and not self._room() and not check["sent"]:
                why, tries = "Enough of this image was sent already.", _TRIES
            elif asked is None and pods:
                self._send([view], first=True)
                asked = self._take(place)
                why = "What is sent could not be recorded, so nothing was sent."
            if asked:
                with self._lock:
                    self._sent[place] = asked, check
                self._run.line.hurry(asked)
                asked.wait()
                check["sent"], why = check["sent"] or asked.sent, asked.problem
                if asked.answer is not None:
                    if asked.on == "runpod":
                        check.update(on="runpod", model=asked.model)
                        told(seconds=asked.seconds)
                    else:
                        told()
                    if heard:
                        for piece in Pieces().feed(asked.text):
                            heard(piece)
                    return asked.answer
            if pods:
                tries += 1
            if self.mac_is_free and tries >= _TRIES:
                check["on"] = None
                raise BadReply(f"{why} This Mac is kept free, so it didn’t check this instead.")
            if not self._run.wait_for_pod():
                break
        if tell and why not in self._told:
            self._told.add(why)
            tell(kind="note", text=f"{why} This Mac checks the {'image' if view.kind in ('full', 'scene') else 'close-up'} instead.")
        told()
        with self.only_here():
            return here()

    def only_here(self):
        """Around whatever the model on this Mac has to answer for the image that is being finished."""
        return self._run.speed.during("model")

    def skip(self, record: dict) -> None:
        """This close-up is given up. Views of it that are already on their way still have to be on record."""
        for name in ("wide", "closer"):
            if asked := self._take((record["kind"], tuple(record["box"]), name)):
                record["checks"].append({"view": name, "on": None, "sent": asked.cancel()})

    def _take(self, place: tuple) -> _Question | None:
        with self._lock:
            return self._ahead.pop(place, None)

    def _may_go(self, view: View) -> bool:
        if view.kind not in self._run.kinds:
            return False
        if view.kind != "hand" or "face" in self._run.kinds:
            return True
        # The whole close-up counts for both of its views. A large face can fill a picture that shows only a small part of it.
        return not any(max(covered(face, part), covered(part, face)) > _FACE_SHARE for face in self._faces for part in (view.frame, view.spot))

    def _send(self, views: list[View], first: bool = False) -> None:
        with self._lock:
            if self._closed or not views:
                return
            planned = {_place(v): {"view": v.name, "on": None, "sent": True} for v in views}
            if self._run.save:
                everything = {**{place: check for place, (_, check) in self._sent.items()}, **planned}
                try:
                    self._run.save(self._image, _as_crops([(place, {**check, "sent": True}) for place, check in everything.items()]))
                except Exception:  # noqa: BLE001 - whatever is wrong with the library, the picture stays here
                    return
            asked = {_place(v): _Question(v, self._here, self._look_again if v.kind in ("full", "face") else None) for v in views}
            self._sent.update({place: (asked[place], check) for place, check in planned.items()})
            self._ahead.update(asked)
            self._run.line.add(list(asked.values()), first)

    def _look_again(self, asked: View, answer: dict) -> None:
        if not self._second_look or not self._run.pods()[0]:
            return
        views = [view for view in self._second_look(asked, answer) if self._may_go(view)]
        with self._lock:
            self._send([view for view in views if _place(view) not in self._sent][:self._room()], first=True)

    def _room(self) -> int:
        """Spot checks that may still go. The app tells the person how many pictures of an image leave at most."""
        return max(0, SPOTS - sum(kind == "spot" for kind, *_ in self._sent))

    def rest(self) -> list[dict]:
        """Spot checks that were sent ahead and turned out not to be needed. What left stays on record."""
        with self._lock:
            unused = {place: self._ahead.pop(place) for place in list(self._ahead) if place[0] == "spot"}
        return _as_crops([(place, {"view": place[2][0], "on": None, "sent": True}) for place, asked in unused.items() if asked.cancel()])


def _place(view: View) -> tuple:
    # Two spots in a small picture can be shown with the same surroundings, and are still two questions.
    return view.kind, tuple(round(v, 5) for v in view.frame), (view.name, view.mark) if view.kind == "spot" else view.name


def _as_crops(checks: list[tuple[tuple, dict]]) -> list[dict]:
    crops: dict[tuple, dict] = {}
    for (kind, box, _), check in checks:
        crops.setdefault((kind, box), {"kind": kind, "box": list(box), "checks": []})["checks"].append(check)
    return list(crops.values())
