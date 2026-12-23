"""Opt-in: sends close-ups to a GPU you rent on Runpod. The only code in this package that sends anything off this Mac.

What leaves: the pixels of one close-up as a fresh JPEG, and our own fixed question. A whole image, made smaller, only
with a switch of its own (`remote_whole`). Never a file name, a path, a prompt or metadata. Where it may go: Runpod's API, and the one pod this app created. ollama.py is separate and
stays limited to this Mac.
"""
from __future__ import annotations

import base64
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
from pathlib import Path

from PIL import Image

from ..common import home
from . import prompts
from .images import Box, View, covered, jpeg
from .ollama import Pieces, _NoRedirect

API = "https://api.runpod.io/v2"
POD = "https://{id}-8000.proxy.runpod.net"
PREFIX = "comfy-output-org-"
SERVED = "close-ups"  # what the model is called inside the pod
AT_ONCE = 8  # as many as the pod works on together, see --max-num-seqs in pod/template.json
PATIENCE = 95.0  # seconds for one close-up; Runpod's proxy gives up after 100
_MAX_REPLY = 2_000_000
_GIVE_UP_AFTER = 6  # failed views in a row, such as both views of three hands
_FACE_SHARE = 0.25  # a hand close-up counts as a picture of a face when it shows more of the face than this, or is more face than this


class RemoteProblem(Exception):
    """The rented GPU or Runpod could not be used. The message is for the person. `status` is 0 when nothing answered."""

    def __init__(self, message: str, status: int = 0):
        super().__init__(message)
        self.status = status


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


def note_path() -> Path:
    return home() / "rented-pod.json"


def read_note() -> dict | None:
    """What is known about the pod this app rented. Holds no keys. Written by rental.py."""
    try:
        note = json.loads(note_path().read_text())
        return note if str(note["name"]).startswith(PREFIX) else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


# ---- close-ups ----

def question(kind: str, factor: float, sheet: int | None = 0) -> tuple[str, dict]:
    """The fixed question and answer shape. The image's own prompt is always left out."""
    if kind == "full":
        return prompts.full(None, sheet), prompts.FULL_SCHEMA
    return getattr(prompts, kind)(None, factor), getattr(prompts, f"{kind.upper()}_SCHEMA")


def clean_jpeg(part: Image.Image) -> bytes:
    """Pixels only: a new picture, so no EXIF, profile, comment or text can come along."""
    bare = Image.new("RGB", part.size)
    bare.paste(part)
    return jpeg(bare)


def request_body(kind: str, picture: bytes, factor: float, sheet: int | None = 0) -> dict:
    text, schema = question(kind, factor, sheet)
    return {
        "model": SERVED, "temperature": 0, "seed": 1, "max_tokens": 1500,
        "messages": [
            {"role": "system", "content": prompts.SYSTEM},
            {"role": "user", "content": [
                {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + base64.b64encode(picture).decode()}},
                {"type": "text", "text": text},
            ]},
        ],
        "response_format": {"type": "json_schema", "json_schema": {"name": kind, "schema": schema}},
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
    """One close-up on its way. Runs in a thread that can never keep the engine from ending."""

    def __init__(self, pod: dict, key: str, view: View, gate: threading.Semaphore):
        self.model = pod.get("model")
        self.sent, self.text, self.answer, self.problem, self.seconds = False, "", None, "", 0.0
        self._done, self._end, self._lock = threading.Event(), time.monotonic() + PATIENCE, threading.Lock()
        body = request_body(view.kind, clean_jpeg(view.part), view.factor, view.sheet)
        self._args = pod["id"], key, body, question(view.kind, view.factor, view.sheet)[1], gate
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self) -> None:
        pod_id, key, body, schema, gate = self._args
        try:
            with gate:
                with self._lock:
                    left = self._end - time.monotonic()
                    if left < 1:
                        raise RemoteProblem("The rented GPU was too busy.")
                    self.sent = True
                began = time.monotonic()
                reply = call_pod(pod_id, key, "/v1/chat/completions", body, timeout=left)
                self.seconds = round(time.monotonic() - began, 1)
            choice = reply["choices"][0]
            text = choice["message"]["content"]
            answer = json.loads(text)
            if choice.get("finish_reason") != "stop" or not fits(answer, schema):
                raise ValueError
            self.text, self.answer = text, answer
        except RemoteProblem as e:
            self.problem = str(e)
        except (LookupError, TypeError, ValueError, RecursionError):
            self.problem = "The rented GPU gave no usable answer."
        finally:
            self._args = None
            self._done.set()

    def cancel(self) -> bool:
        """Nothing is sent that hasn't been yet. Says whether it had been."""
        with self._lock:
            self._end = 0.0
            return self.sent

    def wait(self) -> None:
        """Never longer than PATIENCE after the close-up was handed over."""
        if not self._done.wait(max(0.0, self._end - time.monotonic()) + 1):
            self.problem = "The rented GPU took too long."


class CloseUps:
    """The rented GPU for a whole run. `begin` gives each image its own `Sending`, so several can be on their way at once.

    `save(image_id, crops)` puts on record what is about to leave, before it does. Then the record exists even if the
    engine is killed a moment later. What can't be recorded isn't sent.
    """

    def __init__(self, pod_key: str, settings: dict, save: Callable[[int, list[dict]], None] | None = None):
        self.save, self.key, self._name = save, pod_key, pod_name(pod_key)
        self.whole = settings.get("remote_whole") == "1"
        self.kinds = {"hand", "mouth"} | ({"face"} if self.whole or settings.get("remote_faces") == "1" else set()) | ({"full"} if self.whole else set())
        self.gate = threading.Semaphore(AT_ONCE)
        self.failures = 0

    def begin(self, image_id: int) -> Sending:
        """A new image, of which nothing has been sent."""
        return Sending(self, image_id)

    def pod(self) -> tuple[dict | None, str]:
        """The pod if it can be asked now, or why it can't."""
        note = read_note()
        if self.failures >= _GIVE_UP_AFTER:
            return None, "The rented GPU failed several times, so it is not used any more."
        if not note or note["name"] != self._name or note.get("state") == "ending" or not note.get("id"):
            return None, "There is no rented GPU at the moment."
        if note.get("state") != "ready":
            return None, "The rented GPU is still starting."
        return note, ""


class Sending:
    """One image: asks the rented GPU, and falls back to this Mac for anything it can't answer."""

    def __init__(self, run: CloseUps, image_id: int):
        self._run, self._image, self.whole = run, image_id, run.whole
        self._sent: dict[tuple, tuple[_Question | None, dict]] = {}  # by close-up and view, everything handed over for this image
        self._ahead: dict[tuple, _Question] = {}  # by close-up and view
        self._faces: list[Box] = []
        self._told: set[str] = set()

    def start(self, views: list[View], faces: list[Box]) -> None:
        """Send the image's pictures now, all at once, while this Mac does something else."""
        self._faces = faces
        pod, _ = self._run.pod()
        if pod:
            self._ahead = self._send(pod, [view for view in views if self._may_go(view)])

    def sent(self) -> list[dict]:
        """What left this Mac for this image, in the form of raw_json's crops, for an image that ends in an error.
        Stops what is still waiting to be sent."""
        gone = [(place, {**check, "sent": asked.cancel() if asked else True}) for place, (asked, check) in self._sent.items()]
        return _as_crops([(place, check) for place, check in gone if check["sent"]])

    def ask(self, view: View, record: dict, heard, tell, here: Callable[[], dict]) -> dict:
        """`here` asks the model on this Mac. Notes in `record` where this view was checked."""
        place, check = _place(view), {"view": view.name, "on": "mac", "sent": False}
        record.setdefault("checks", []).append(check)
        def told(**more) -> None:
            if tell:
                tell(kind="checked", part=view.kind, **check, **more)

        if not self._may_go(view):
            told(why="faces")
            return here()
        asked, (pod, why) = self._ahead.pop(place, None), self._run.pod()
        if asked is None and pod:
            asked = self._send(pod, [view]).get(place)
            why = "What is sent could not be recorded, so nothing was sent."
        if asked:
            self._sent[place] = asked, check
            asked.wait()
            check["sent"], why = asked.sent, asked.problem
            if asked.answer is not None:
                self._run.failures = 0
                check.update(on="runpod", model=asked.model)
                told(seconds=asked.seconds)
                if heard:
                    for piece in Pieces().feed(asked.text):
                        heard(piece)
                return asked.answer
            self._run.failures += 1
        if tell and why not in self._told:
            self._told.add(why)
            tell(kind="note", text=f"{why} This Mac checks the {'image' if view.kind == 'full' else 'close-up'} instead.")
        told()
        return here()

    def skip(self, record: dict) -> None:
        """This close-up is given up. Views of it that are already on their way still have to be on record."""
        for name in ("wide", "closer"):
            if asked := self._ahead.pop((record["kind"], tuple(record["box"]), name), None):
                record["checks"].append({"view": name, "on": None, "sent": asked.cancel()})

    def _may_go(self, view: View) -> bool:
        if view.kind not in self._run.kinds:
            return False
        if view.kind != "hand" or "face" in self._run.kinds:
            return True
        # The whole close-up counts for both of its views. A large face can fill a picture that shows only a small part of it.
        return not any(max(covered(face, part), covered(part, face)) > _FACE_SHARE for face in self._faces for part in (view.frame, view.spot))

    def _send(self, pod: dict, views: list[View]) -> dict[tuple, _Question]:
        planned = {_place(v): (None, {"view": v.name, "on": None, "sent": True}) for v in views}
        if not planned:
            return {}
        if self._run.save:
            everything = {**self._sent, **planned}
            try:
                self._run.save(self._image, _as_crops([(place, {**check, "sent": True}) for place, (_, check) in everything.items()]))
            except Exception:  # noqa: BLE001 - whatever is wrong with the library, the picture stays here
                return {}
        questions = {}
        for view in views:
            place = _place(view)
            questions[place] = _Question(pod, self._run.key, view, self._run.gate)
            self._sent[place] = questions[place], planned[place][1]
        return questions


def _place(view: View) -> tuple:
    return view.kind, tuple(round(v, 5) for v in view.frame), view.name


def _as_crops(checks: list[tuple[tuple, dict]]) -> list[dict]:
    crops: dict[tuple, dict] = {}
    for (kind, box, _), check in checks:
        crops.setdefault((kind, box), {"kind": kind, "box": list(box), "checks": []})["checks"].append(check)
    return list(crops.values())
