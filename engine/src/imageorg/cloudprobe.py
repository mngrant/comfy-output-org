"""One-file test: can the workflow be read from iCloud without downloading the whole image?

ComfyUI writes the workflow near the start of a PNG. If macOS fetched only the part that was read, the file would
still be marked as iCloud-only afterwards. At most one image is downloaded.
"""
from __future__ import annotations

import os
import threading
import time

from .common import EngineError, is_dataless

HEAD = 256 * 1024
WAIT = 60


def _choose(conn) -> str:
    for r in conn.execute("SELECT path FROM images WHERE status='cloud_only' AND lower(ext)='png' AND size_bytes BETWEEN 3000000 AND 20000000 ORDER BY size_bytes DESC"):
        try:
            if is_dataless(os.stat(r["path"])):
                return r["path"]
        except OSError:
            continue
    raise EngineError("No PNG between 3 and 20 MB in the library is only in iCloud. Give the path of one.")


def _state(path: str) -> dict:
    st = os.stat(path)
    return {"icloud_only": is_dataless(st), "bytes_on_disk": st.st_blocks * 512}


def probe(conn, path: str | None, settle: float = 3) -> dict:
    path = os.path.abspath(os.path.expanduser(path)) if path else _choose(conn)
    before, size = _state(path), os.path.getsize(path)
    if not before["icloud_only"]:
        raise EngineError("This file is already on this Mac, so it can't show anything. Choose one that is only in iCloud.")
    got: dict = {}

    def read() -> None:
        try:
            fd = os.open(path, os.O_RDONLY)
            try:
                got["data"] = os.pread(fd, HEAD, 0)
            finally:
                os.close(fd)
        except OSError as e:
            got["error"] = e.strerror

    started = time.monotonic()
    t = threading.Thread(target=read, daemon=True)
    t.start()
    t.join(WAIT)
    seconds = round(time.monotonic() - started, 2)
    if "data" not in got:
        raise EngineError(f"iCloud did not deliver the file: {got.get('error', f'no answer in {WAIT} seconds')}")
    time.sleep(settle)  # a full download can finish after the read returns
    after, head = _state(path), got["data"]
    return {"file": os.path.basename(path), "size_bytes": size, "read_bytes": len(head), "seconds": seconds,
            "before": before, "after": after, "workflow_in_first_part": b"tEXtprompt" in head or b"tEXtworkflow" in head,
            "partial_read_works": after["icloud_only"] or after["bytes_on_disk"] < size * 0.9}
