"""Hands work to a ComfyUI that is already running, on this Mac or at an address the person gave."""
from __future__ import annotations

import http.client
import io
import ipaddress
import json
import re
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from urllib.parse import quote, urlsplit

from .common import EngineError

HERE = ("http://127.0.0.1:8188", "http://127.0.0.1:8000")  # ComfyUI, and its desktop app
_MOST = 8 * 1024 * 1024  # of an answer


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


# What is sent goes to the address the person sees, and nowhere else.
_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect())


def address(text: str) -> str:
    """"localhost:8188", "192.168.1.20" or "https://name.example.net/" as one tidy address."""
    text = text.strip()
    parts = urlsplit(text if "://" in text else f"//{text}", "http")
    try:
        host, port = parts.hostname or "", parts.port
    except ValueError:
        host, port = "", None
    if parts.scheme not in ("http", "https") or not re.fullmatch(r"[\w.\-:%]+", host):
        raise EngineError("This isn't an address the app can use. It looks like http://192.168.1.20:8188 or https://name.example.net.")
    if parts.username or parts.password or parts.query or parts.fragment:
        raise EngineError("Enter the address without a name, password or anything after the port. The app doesn't keep logins for ComfyUI.")
    host = "127.0.0.1" if host == "localhost" else f"[{host}]" if ":" in host else host
    if port is None and parts.scheme == "http":
        port = 8188
    return f"{parts.scheme}://{host}{f':{port}' if port else ''}{parts.path.rstrip('/')}"


def is_here(url: str) -> bool:
    try:
        return ipaddress.ip_address(urlsplit(url).hostname or "").is_loopback
    except ValueError:
        return False


def _call(url: str, data: bytes | None = None, kind: str = "application/json", timeout: float = 30) -> tuple[int, object]:
    """(status, answer). Only a server that can't be reached is an error here."""
    request = urllib.request.Request(url, data, {"Content-Type": kind} if data is not None else {})
    try:
        with _opener.open(request, timeout=timeout) as r:
            status, body = r.status, r.read(_MOST)
    except urllib.error.HTTPError as e:
        with e:
            status, body = e.code, e.read(_MOST)
    except (OSError, http.client.HTTPException) as e:
        raise EngineError("ComfyUI doesn't answer at this address. Check that it is running and that the address is right."
                          + ("" if is_here(url) else " If it is on another computer, it has to be started with --listen, and macOS has to allow Comfy Output Org under "
                             "System Settings > Privacy & Security > Local Network.")) from e
    try:
        return status, json.loads(body)
    except ValueError:
        return status, None


def _expect(status: int, answer, doing: str):
    if status in (401, 403):
        raise EngineError("This ComfyUI asks for a login, which the app doesn't support.")
    if status != 200 or answer is None:
        raise EngineError(f"ComfyUI didn't {doing} (error {status}). Check that the address leads to ComfyUI, and that it is up to date.")
    return answer


def look(url: str, timeout: float = 6) -> dict:
    """What is running there."""
    status, answer = _call(f"{url}/api/system_stats", timeout=timeout)
    if status in (401, 403):
        _expect(status, answer, "")
    system = answer.get("system") if isinstance(answer, dict) else None
    if status != 200 or not isinstance(system, dict):
        raise EngineError("Something answers at this address, but it isn't ComfyUI.")
    version = system.get("comfyui_version")
    return {"address": url, "version": version if isinstance(version, str) else None, "here": is_here(url)}


def find() -> list[dict]:
    """The ones on this Mac."""
    found = []
    for url in HERE:
        try:
            found.append(look(url, timeout=1.5))
        except EngineError:
            pass
    return found


def upload(url: str, path: Path, name: str) -> str:
    """Only the pixels, as a PNG. The prompt and workflow inside the file stay here."""
    from .analysis.images import ImageProblem, load_rgb

    try:
        im = load_rgb(path)
    except ImageProblem as e:
        raise EngineError(str(e)) from e
    im.info.clear()
    out = io.BytesIO()
    im.save(out, "PNG", compress_level=3)
    line = uuid.uuid4().hex
    body = b"".join(f'--{line}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode() for k, v in (("type", "input"), ("overwrite", "true")))
    body += (f'--{line}\r\nContent-Disposition: form-data; name="image"; filename="{name}"\r\nContent-Type: image/png\r\n\r\n'.encode()
             + out.getvalue() + f"\r\n--{line}--\r\n".encode())
    answer = _expect(*_call(f"{url}/api/upload/image", body, f"multipart/form-data; boundary={line}", timeout=300), "take the image")
    got = answer.get("name") if isinstance(answer, dict) else None
    if not isinstance(got, str) or not got:
        raise EngineError("ComfyUI didn't take the image. Check that it is up to date.")
    return f"{answer['subfolder']}/{got}" if answer.get("subfolder") else got


def save(url: str, name: str, editor: str) -> str:
    """Adds it to ComfyUI's list of workflows without running it. Never replaces one."""
    for n in range(1, 100):
        full = name if n == 1 else f"{name} {n}"
        status, answer = _call(f"{url}/api/userdata/{quote(f'workflows/{full}.json', safe='')}?overwrite=false", editor.encode())
        if status != 409:
            _expect(status, answer, "save the workflow")
            return full
    raise EngineError("ComfyUI already has many workflows with this name. Delete some of them, then try again.")


def run(url: str, api: str, editor: str | None) -> dict:
    """`partly` says what is missing when ComfyUI runs only some of the workflow, which it calls a success."""
    body = {"prompt": json.loads(api), "client_id": uuid.uuid4().hex}
    if editor:
        body["extra_data"] = {"extra_pnginfo": {"workflow": json.loads(editor)}}  # so the new image holds its workflow too
    status, answer = _call(f"{url}/api/prompt", json.dumps(body).encode(), timeout=60)
    if status == 400 and isinstance(answer, dict):
        raise EngineError(f"ComfyUI can't run this workflow. {_why(answer)}")
    answer = _expect(status, answer, "take the job")
    if not isinstance(answer, dict) or not answer.get("prompt_id"):
        raise EngineError("ComfyUI didn't take the job. Check that it is up to date.")
    return {"prompt_id": str(answer["prompt_id"]), "partly": _why(answer) if answer.get("node_errors") else None}


def _why(answer: dict) -> str:
    """Usually a model, node or input image that isn't there."""
    found = []
    for node in (answer.get("node_errors") or {}).values() if isinstance(answer.get("node_errors"), dict) else ():
        for e in node.get("errors") or [] if isinstance(node, dict) else ():
            info = e.get("extra_info") or {}
            if e.get("type") == "value_not_in_list" and info.get("received_value"):
                found.append(f"“{str(info['received_value'])[:120]}” isn't there ({node.get('class_type')}).")
            elif e.get("message"):
                found.append(f"{node.get('class_type')}: {str(e['message'])[:200]}{': ' + str(e['details'])[:120] if e.get('details') else ''}.")
    error = answer.get("error")
    if not found and error:
        found = [str(error.get("message") if isinstance(error, dict) else error)[:300]]
    found = list(dict.fromkeys(found))
    more = f" And {len(found) - 4} more." if len(found) > 4 else ""
    return " ".join(found[:4]) + more or "It gave no reason."
