"""Runs inside the rented pod, as its main process. Standard library only: it travels inside the create request.

- The pod's web address is public, and vLLM's own key check leaves several paths open. So vLLM listens only inside the
  pod, and this program is the one thing that answers from outside. It wants the pod's key for everything and passes on
  a single path.
- It is also the dead-man's switch. It ends when the Mac has been silent for a while, when no close-up came for a while,
  when the maximum time is up, or when vLLM dies. The pod is created with "never restart, terminate on exit", so ending this program deletes the pod.
  No Runpod credential is needed for that, and the one Runpod puts in every pod is removed before vLLM starts.
"""
import hmac
import http.client
import json
import os
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = os.environ.pop("CLOSE_UPS_KEY", "")
for name in [n for n in os.environ if n.startswith("RUNPOD_") and "KEY" in n]:
    del os.environ[name]
MODEL, REVISION = os.environ.get("CLOSE_UPS_MODEL", ""), os.environ.get("CLOSE_UPS_REVISION", "")
SERVE = json.loads(os.environ.get("CLOSE_UPS_SERVE", '["vllm", "serve"]'))
VOLUME = os.environ.get("CLOSE_UPS_VOLUME", "")
SILENCE = float(os.environ.get("CLOSE_UPS_SILENCE_SECONDS", "300"))
IDLE = float(os.environ.get("CLOSE_UPS_IDLE_SECONDS", "300"))
LIFETIME = float(os.environ.get("CLOSE_UPS_LIFETIME_SECONDS", "3600"))
PORT, INSIDE = int(os.environ.get("CLOSE_UPS_PORT", "8000")), int(os.environ.get("CLOSE_UPS_INSIDE_PORT", "8001"))
PATH = "/v1/chat/completions"
MAX_BODY = 8_000_000

started = heard = asked = time.monotonic()
ready = False
step = "model"  # what the pod is doing until it is ready: "model" (downloading it), then "loading"
busy = 0
server = None  # the vLLM process
lock = threading.Lock()


def leave(why):
    print("Closing the pod: " + why, flush=True)
    if server and server.poll() is None:
        try:
            os.killpg(server.pid, signal.SIGKILL)
        except OSError:
            pass
    os._exit(0)


def watch():
    while True:
        time.sleep(min(1.0, SILENCE / 5, IDLE / 5))
        now = time.monotonic()
        if now - started > LIFETIME:
            leave("the maximum time is up")
        with lock:
            silent, idle = now - heard, now - asked
            waiting = ready and not busy
        if silent > SILENCE:
            leave("nothing was heard from the Mac")
        if waiting and idle > IDLE:
            leave("no close-up came for a while")
        if server and server.poll() is not None:
            leave("the model server stopped")


class Door(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, *args):
        pass

    def answer(self, status, data):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def allowed(self):
        global heard
        given = self.headers.get("Authorization", "").encode("utf-8", "replace")
        if not KEY or not hmac.compare_digest(given, ("Bearer " + KEY).encode()):
            self.answer(401, b"{}")
            return False
        with lock:
            heard = time.monotonic()
        return True

    def do_GET(self):
        if self.allowed():
            if self.path == "/health":
                with lock:
                    idle = round(time.monotonic() - asked, 1) if ready and not busy else 0
                self.answer(200, json.dumps({"ready": ready, "step": step, "idle": idle, "model": MODEL}).encode())
            else:
                self.answer(404, b"{}")

    def do_POST(self):
        global asked, busy
        if not self.allowed():
            return
        length = self.headers.get("Content-Length", "")
        if self.path != PATH:
            return self.answer(404, b"{}")
        if not length.isdigit() or int(length) > MAX_BODY:
            return self.answer(413, b"{}")
        if not ready:
            return self.answer(503, b"{}")
        with lock:
            busy += 1
        try:
            body = self.rfile.read(int(length))
            inside = http.client.HTTPConnection("127.0.0.1", INSIDE, timeout=90)
            inside.request("POST", PATH, body, {"Content-Type": "application/json"})
            reply = inside.getresponse()
            data = reply.read()
            inside.close()
        except (OSError, http.client.HTTPException):
            return self.answer(502, b"{}")
        finally:
            with lock:
                busy, asked = busy - 1, time.monotonic()
        self.answer(reply.status, data)


def weights():
    """Downloads the model and says where vLLM should read it from. On a network volume the weights stay for the next pod."""
    from huggingface_hub import snapshot_download  # comes with vLLM
    if not VOLUME:
        snapshot_download(MODEL, revision=REVISION or None)  # vLLM would do it too, but then nobody could tell how far it is
        return [MODEL] + (["--revision", REVISION] if REVISION else [])
    kept = os.path.join(VOLUME, "close-ups", MODEL.replace("/", "--"), REVISION or "main")
    mark = os.path.join(kept, ".complete")
    if not os.path.exists(mark):
        snapshot_download(MODEL, revision=REVISION or None, local_dir=kept)
        with open(mark, "w") as file:
            file.write("ok")
    return [kept]


def main():
    global server, ready, asked, step
    for sign in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sign, lambda *_: leave("asked to stop"))
    threading.Thread(target=watch, daemon=True).start()
    door = ThreadingHTTPServer(("0.0.0.0", PORT), Door)
    door.daemon_threads = True
    threading.Thread(target=door.serve_forever, daemon=True).start()
    try:
        source = weights()
    except Exception as e:  # noqa: BLE001 - whatever went wrong, a pod without a model must not stay
        print("The model could not be downloaded:", type(e).__name__, flush=True)
        leave("there is no model")
    step = "loading"
    server = subprocess.Popen(SERVE[:2] + source + SERVE[2:] + ["--host", "127.0.0.1", "--port", str(INSIDE)], start_new_session=True)
    while not ready:
        time.sleep(1)
        try:
            inside = http.client.HTTPConnection("127.0.0.1", INSIDE, timeout=5)
            inside.request("GET", "/health")
            up = inside.getresponse().status == 200
            inside.close()
            with lock:
                asked, ready = time.monotonic(), up
        except (OSError, http.client.HTTPException):
            pass
    print("Ready after %d seconds" % (time.monotonic() - started), flush=True)
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    sys.exit(main())
