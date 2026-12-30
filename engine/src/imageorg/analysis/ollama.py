"""Client for the Ollama server on this Mac. Refuses anything that would leave the machine."""
from __future__ import annotations

import base64
import http.client
import ipaddress
import json
import os
import re
import urllib.error
import urllib.request
from collections.abc import Callable
from urllib.parse import urlsplit

from ..common import EngineError

_TIMEOUT = 300  # the first call may have to load a very large model
_CONTEXT = 8192


class BadReply(Exception):
    """The model answered, but not with usable JSON."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


# No proxies and no redirects: images must only ever travel over loopback.
_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect())
_approved: set[tuple[str, str]] = set()


def base_url() -> str:
    raw = os.environ.get("OLLAMA_HOST", "").strip()
    if not raw:
        return "http://127.0.0.1:11434"
    parts = urlsplit(raw if "://" in raw else f"//{raw}")
    try:
        host, port = parts.hostname or "127.0.0.1", parts.port or 11434
    except ValueError:
        raise EngineError(f"OLLAMA_HOST is set to “{raw}”, which is not a valid address.") from None
    if host == "localhost":
        return f"http://127.0.0.1:{port}"
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    # 0.0.0.0 is how people tell the server to listen everywhere; from here it is still this Mac.
    if address is not None and address.is_unspecified:
        return f"http://127.0.0.1:{port}"
    if address is None or not address.is_loopback:
        raise EngineError(
            f"OLLAMA_HOST points to another computer ({host}). Images are only analyzed on this Mac. "
            "Unset OLLAMA_HOST or set it to 127.0.0.1:11434."
        )
    return f"http://[{address}]:{port}" if address.version == 6 else f"http://{address}:{port}"


def _request(path: str, body: dict | None = None, timeout: float = 15, heard=None) -> dict:
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(base_url() + path, data, {"Content-Type": "application/json"})
    try:
        with _opener.open(request, timeout=timeout) as response:
            return json.load(response) if heard is None else _read_stream(response, heard)
    except urllib.error.HTTPError as e:
        try:
            message = str(json.load(e).get("error", ""))
        except (ValueError, AttributeError):
            message = ""
        model = (body or {}).get("model", "")
        if e.code == 404 and body:
            raise EngineError(
                f"The vision model “{model}” is not installed in Ollama. Choose another model in Settings, "
                f"or run: ollama pull {model}"
            ) from e
        if "memory" in message.lower():
            raise EngineError(
                f"There is not enough free memory to load “{model}”. Close other apps or choose a smaller model."
            ) from e
        raise BadReply(f"Ollama returned an error ({e.code}). {message[:200]}".strip()) from e
    except TimeoutError as e:
        raise BadReply("The vision model took too long to answer.") from e
    except urllib.error.URLError as e:
        if isinstance(e.reason, TimeoutError):
            raise BadReply("The vision model took too long to answer.") from e
        raise _unreachable() from e
    except (http.client.HTTPException, ConnectionError) as e:
        raise _unreachable() from e
    except ValueError as e:
        raise BadReply("Ollama sent a reply that could not be read.") from e


class Pieces:
    """Picks finished parts out of a JSON answer while it is still being written."""

    def __init__(self):
        self._text, self._at, self._start, self._depth = "", 0, 0, 0
        self._quoted = self._escaped = self._named = False

    def feed(self, text: str) -> list[dict]:
        self._text += text
        found = []
        if not self._named and self._at < 2000 and (m := re.search(r'"subject"\s*:\s*("(?:[^"\\]|\\.)*")', self._text[:2000])):
            self._named = True
            found.append(m[1])
        while self._at < len(self._text):
            c, at = self._text[self._at], self._at
            self._at += 1
            if self._escaped:
                self._escaped = False
            elif self._quoted:
                self._escaped, self._quoted = c == "\\", c != '"'
            elif c == '"':
                self._quoted = True
            elif c == "{":
                self._depth += 1
                if self._depth == 2:  # one entry of a list, such as an issue
                    self._start = at
            elif c == "}":
                if self._depth == 2:
                    found.append(self._text[self._start:self._at])
                self._depth -= 1
        parts = []
        for piece in found:
            try:
                value = json.loads(piece)
            except (ValueError, RecursionError):
                continue
            parts.append(value if isinstance(value, dict) else {"subject": value})
        return parts


def _read_stream(response, heard: Callable[[dict | None], None]) -> dict:
    text, pieces = [], Pieces()
    for line in response:
        if not line.strip():
            continue
        part = json.loads(line)
        if error := part.get("error"):
            raise BadReply(f"Ollama stopped partway. {str(error)[:200]}")
        new = (part.get("message") or {}).get("content") or ""
        text.append(new)
        for piece in pieces.feed(new):
            heard(piece)
    return {"message": {"content": "".join(text)}}


def _unreachable() -> EngineError:
    return EngineError("Ollama is not running on this Mac. Open the Ollama app, wait a few seconds, then try again.")


def is_cloud(name: str, info: dict) -> bool:
    base = name.lower().removesuffix(":latest")
    return base.endswith((":cloud", "-cloud")) or bool(info.get("remote_host") or info.get("remote_model"))


def _can_see(capabilities) -> bool:
    return {"vision", "completion"} <= set(capabilities or ())


def list_vision_models() -> list[dict]:
    """Installed local models that can look at an image and write an answer."""
    found = []
    for tag in _request("/api/tags").get("models") or []:
        name = tag.get("name") or ""
        if not name or is_cloud(name, tag):
            continue
        capabilities = tag.get("capabilities")
        if capabilities is None:
            try:
                info = _request("/api/show", {"model": name})
            except (BadReply, EngineError):
                continue
            if is_cloud(name, info):
                continue
            capabilities = info.get("capabilities")
        if _can_see(capabilities):
            found.append({"name": name, "size_bytes": tag.get("size"), "vision": True})
    return sorted(found, key=lambda m: m["name"])


def require_model(name: str, *, refresh: bool = False, needs: tuple[str, ...] = ("completion", "vision")) -> None:
    """Raise EngineError unless `name` is installed, runs on this Mac and can see images."""
    key = (base_url(), name)
    if key in _approved and not refresh:
        return
    _approved.discard(key)
    if not name:
        raise EngineError("No vision model is chosen. Pick one in Settings.")
    if is_cloud(name, {}):
        raise EngineError(f"“{name}” runs in the cloud. Choose a model that runs on this Mac.")
    try:
        info = _request("/api/show", {"model": name})
    except BadReply as e:
        raise EngineError(f"Ollama could not describe the model “{name}”. {e}") from e
    if is_cloud(name, info):
        raise EngineError(f"“{name}” runs in the cloud. Choose a model that runs on this Mac.")
    if not set(needs) <= set(info.get("capabilities") or ()):
        raise EngineError(f"“{name}” cannot look at images. Choose a vision model in Settings.")
    _approved.add(key)


def decide(model: str, state: str, image: bytes, questions: dict, unload: bool = False) -> dict:
    """Yes-or-no questions about one image for a decision model. The answers are probabilities. `unload` frees its memory afterwards."""
    return _request("/v1/systemone", {
        "model": model, "state": state, "images": [base64.b64encode(image).decode()], "questions": questions,
        **({"keep_alive": 0} if unload else {})}, timeout=_TIMEOUT)


def ask(model: str, system: str, prompt: str, image: bytes | None, schema: dict,
        heard: Callable[[dict | None], None] | None = None, most: int = 1500) -> dict:
    """One image, or none, and one JSON answer. Retries once if the JSON is unusable, then raises BadReply.

    `heard` gets each finished part of the answer as it is written, and None when the answer is started over.
    """
    require_model(model)
    body = {
        "model": model, "stream": heard is not None, "think": False, "format": schema, "keep_alive": "10m",
        "options": {"temperature": 0, "seed": 1, "num_ctx": _CONTEXT, "num_predict": most},
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": prompt, **({"images": [base64.b64encode(image).decode()]} if image else {})},
        ],
    }
    for attempt in (1, 2):
        if attempt == 2 and heard:
            heard(None)
        reply = _request("/api/chat", body, timeout=_TIMEOUT, heard=heard)
        try:
            answer = json.loads((reply.get("message") or {}).get("content") or "")
            if isinstance(answer, dict):
                return answer
        except (ValueError, AttributeError):
            pass
        # Temperature 0 would repeat the same mistake.
        body["options"] = {**body["options"], "temperature": 0.3, "seed": 2, "num_predict": most + 1000}
    raise BadReply("The vision model did not return a usable answer.")
