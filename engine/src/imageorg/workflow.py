"""Read ComfyUI metadata embedded in images and turn the node graph into plain facts."""
from __future__ import annotations

import hashlib
import json
import re
import struct
import time
import zlib
from collections import deque
from itertools import islice
from pathlib import Path
from typing import Any

# Images can come from anyone, so everything read from one has a limit.
MAX_TEXT = 16 * 1024 * 1024   # embedded metadata per file, after decompression
MAX_PROMPT = 200_000          # characters in one prompt
MAX_NAME = 1024               # characters in any other text, such as a filename
MAX_LABEL = 200               # characters in a node's class or title; these are pattern-matched often
MAX_NODES = 5_000             # nodes in one workflow; large real ones have a few hundred
MAX_ENTRIES = 1_000           # values in one list or one set of inputs
MAX_VALUES = 200_000          # values in one whole workflow
MAX_MODELS = 500              # models listed for one image
MAX_SECONDS = 5.0             # a real workflow takes a few thousandths of a second
MAX_DEPTH = 8                 # lists and settings inside each other
MAX_LOOKUPS = 1_000_000       # links followed in one workflow; large real ones need far fewer
MAX_ALL_TEXT = 1_000_000      # characters put together while following text links in one workflow
MODEL_EXTS = (".safetensors", ".gguf", ".ckpt", ".pt", ".pth", ".bin", ".onnx", ".sft")


# ---------- embedded metadata ----------

def _inflate(data: bytes, limit: int) -> bytes:
    return zlib.decompressobj().decompress(data, limit) if limit > 0 else b""


def _png_text(path: Path) -> tuple[int | None, int | None, dict[str, str]]:
    """Walk PNG chunks without decoding pixels."""
    out: dict[str, str] = {}
    w = h = None
    room = MAX_TEXT
    with open(path, "rb") as f:
        if f.read(8) != b"\x89PNG\r\n\x1a\n":
            raise ValueError("not a PNG")
        while len(head := f.read(8)) == 8:
            n, kind = struct.unpack(">I4s", head)
            if kind == b"IEND":
                break
            if kind == b"IHDR":
                w, h = struct.unpack(">II", f.read(n)[:8])
                if not (0 < w < 2**31 and 0 < h < 2**31):  # more than the format allows
                    w = h = None
                f.seek(4, 1)
            elif kind in (b"tEXt", b"iTXt", b"zTXt") and n <= room:
                start = f.tell()
                key = f.read(min(n, 80)).partition(b"\0")[0]
                if key not in (b"prompt", b"workflow"):
                    f.seek(start + n + 4)
                    continue
                f.seek(start)
                val = f.read(n)[len(key) + 1:]
                f.seek(start + n + 4)
                try:
                    if kind == b"zTXt":
                        text = _inflate(val[1:], room).decode("latin-1")
                    elif kind == b"iTXt":
                        body = val[2:].split(b"\0", 2)[2]
                        text = (_inflate(body, room) if val[0] else body).decode("utf-8", "replace")
                    else:
                        try:
                            text = val.decode("utf-8")
                        except UnicodeDecodeError:
                            text = val.decode("latin-1")
                except (zlib.error, IndexError):
                    room = 0  # damaged on purpose or not, spend no more on this file's text
                    continue
                room -= max(len(text), n)
                out[key.decode("latin-1")] = text
            else:
                f.seek(n + 4, 1)
    return w, h, out


def _exif_text(im) -> dict[str, str]:
    """WebP/JPEG saves put 'prompt:{...}' and 'workflow:{...}' in EXIF string tags."""
    out: dict[str, str] = {}
    try:
        exif = im.getexif()
        values = list(exif.values()) + list(exif.get_ifd(0x8769).values())
    except Exception:
        return out
    for v in values:
        if isinstance(v, bytes):
            v = v.removeprefix(b"UNICODE\0").removeprefix(b"ASCII\0\0\0").decode("utf-8", "ignore")
        if not isinstance(v, str):
            continue
        m = re.match(r"\s*(prompt|workflow)\s*:\s*(?=\{)", v, re.I)
        if m:
            out[m[1].lower()] = v[m.end():].rstrip("\0 ")
    return out


def _loads(text: str | None) -> dict | None:
    if not text or len(text) > MAX_TEXT:
        return None
    try:
        v = json.loads(text)
        return v if isinstance(v, dict) else None
    except (ValueError, RecursionError):
        return None


def read_embedded(path: Path) -> dict[str, Any]:
    """{'width','height','prompt','workflow'}; prompt/workflow are dicts or None."""
    if path.suffix.lower() == ".png":
        try:
            w, h, text = _png_text(path)
            return {"width": w, "height": h, "prompt": _loads(text.get("prompt")), "workflow": _loads(text.get("workflow"))}
        except ValueError:
            pass  # wrong extension; let Pillow identify it
    from PIL import Image

    from .common import IMAGE_FORMATS

    with Image.open(path, formats=IMAGE_FORMATS) as im:
        text = {k: v for k, v in im.info.items() if k in ("prompt", "workflow") and isinstance(v, str)}
        text = text or _exif_text(im)
        return {"width": im.width, "height": im.height, "prompt": _loads(text.get("prompt")), "workflow": _loads(text.get("workflow"))}


# ---------- names ----------

FAMILIES = [
    (r"qwen.?image.*edit|qwen.?edit", "Qwen Image Edit"), (r"qwen.?image", "Qwen Image"),
    (r"flux.?2.*klein", "Flux 2 Klein"), (r"flux.?2", "Flux 2"), (r"kontext", "Flux Kontext"),
    (r"flux.*krea", "Flux Krea"), (r"krea.?2", "Krea 2"), (r"z.?image|zimage", "Z-Image"), (r"flux", "Flux"),
    (r"minimax", "MiniMax"), (r"mage.?flow", "Mage Flow"), (r"hidream", "HiDream"), (r"chroma", "Chroma"),
    (r"nano.?banana|gemini", "Gemini Image"), (r"wan.?\d|wan2", "Wan"), (r"hunyuan", "Hunyuan"), (r"ltx", "LTX"),
    (r"omnigen", "OmniGen"), (r"sd3|stable.?diffusion.?3", "SD 3"), (r"pony", "Pony"), (r"illustrious|noob", "Illustrious"),
    (r"sdxl|xl", "SDXL"), (r"v1-5|sd.?1\.?5|sd15", "SD 1.5"),
]
_PRECISION = re.compile(
    r"[-_. ](?:fp8_e4m3fn|fp8_e5m2|fp8_scaled|fp8_hq|fp8mixed|bf16|fp16|fp32|fp8|int8_convrot|int8|int4|w\da\d_gptq|nf4|"
    r"mxfp\d|nvfp4|scaled|convrot|f16|f32|bf16|ud-q\d\w*|q\d(?:_k)?(?:_(?:s|m|l|xl))?|q\d_0|e4m3fn|pruned|emaonly)$", re.I)


def family_of(name: str | None, *hints: str) -> str | None:
    for text in (name, *hints):
        for pattern, fam in FAMILIES:
            if text and re.search(pattern, text[-MAX_NAME:], re.I):
                return fam
    return None


def _base(name: str) -> str:
    return re.split(r"[\\/]", name)[-1]


def strip_ext(name: str) -> str:
    b = _base(name[-MAX_NAME:])
    for e in MODEL_EXTS:
        if b.lower().endswith(e):
            return b[: -len(e)]
    return b


def clean_model_name(name: str) -> str:
    """Drop folder, extension and precision suffixes so quantized variants group together."""
    b = strip_ext(name)
    while (m := _PRECISION.search(b)) and m.start() > 2:
        b = b[: m.start()]
    return b


# ---------- graph ----------

SAMPLER = re.compile(r"sampler(?!.*select)|ksampler", re.I)
REFINER = re.compile(r"upscale|detailer|refine", re.I)
COMPOSITE = re.compile(r"concat|concanate|stitch|image.?grid|grid.?image|contact.?sheet|combine.?images|compar", re.I)
# These join something else than pictures, or put a repainted part back where it was.
NO_SHEET = re.compile(r"inpaint|string|conditioning|latent|text.?concat|concat\w*.?text", re.I)
LOADER = re.compile(r"load.?image(?!.*mask)|image.?load", re.I)
SWAP_CLASS = re.compile(r"reactor|face.?swap|head.?swap|pulid|instant.?id|faceid|infinite.?you|photomaker|ace.?plus|dreamo", re.I)
SWAP_LORA = re.compile(r"\bbfs|bfs_|head.?swap|face.?swap|faceswap|likeness", re.I)
TEXT_KEYS = ("text", "prompt", "string", "value", "text_g", "t5xxl", "clip_l", "positive_prompt", "positive", "text_a", "string_a", "multiline_text")
FACE_INPUTS = ("source_image", "face_image", "image_face", "image_kps", "id_image", "pulid_image")


LONG_KEYS = {*TEXT_KEYS, "string_b", "text_b", "on_true", "on_false"}


def _size(v: Any) -> int:
    """How many values something holds, counting everything inside it."""
    n, todo = 0, [v]
    while todo and n <= MAX_VALUES:
        x = todo.pop()
        n += 1
        if isinstance(x, (dict, list)):
            todo.extend(islice(x.values() if isinstance(x, dict) else x, MAX_ENTRIES))
    return n


def _clamp(v: Any, key: str = "", depth: int = 0) -> Any:
    if isinstance(v, str):
        return v[: MAX_PROMPT if key in LONG_KEYS else MAX_NAME]
    if not isinstance(v, (dict, list)):
        return v
    if depth >= MAX_DEPTH:
        return None
    if isinstance(v, dict):
        return {k[:MAX_NAME]: _clamp(x, k, depth + 1) for k, x in islice(v.items(), MAX_ENTRIES)}
    return [_clamp(x, "", depth + 1) for x in v[:MAX_ENTRIES]]


class Graph:
    def __init__(self, prompt: dict):
        # Shortened before anything searches it, so no pattern ever runs on a huge string.
        self.nodes: dict[str, dict] = {}
        values = 0
        for k, v in islice(prompt.items(), MAX_NODES):
            if not (isinstance(v, dict) and isinstance(v.get("class_type"), str) and v["class_type"] and isinstance(v.get("inputs", {}), dict)):
                continue
            # Only these three parts are ever read.
            meta = v.get("_meta")
            title = meta.get("title") if isinstance(meta, dict) else None
            values += _size(v.get("inputs", {}))
            if values > MAX_VALUES:
                raise ValueError("This workflow is too large to read")
            self.nodes[str(k)[:MAX_NAME]] = {
                "class_type": v["class_type"][:MAX_LABEL],
                "title": title[:MAX_LABEL] if isinstance(title, str) else "",
                "inputs": _clamp(v.get("inputs", {})),
            }
        self._texts: dict[str, str | None] = {}
        self._chars = 0
        self._lookups = 0
        self._deadline = time.monotonic() + MAX_SECONDS

    def check_time(self) -> None:
        if time.monotonic() > self._deadline:
            raise ValueError("This workflow takes too long to read")

    def cls(self, nid: str) -> str:
        return self.nodes[nid]["class_type"]

    def title(self, nid: str) -> str:
        return self.nodes[nid]["title"]

    def raw(self, nid: str) -> dict:
        return self.nodes[nid]["inputs"]

    def link(self, v: Any) -> str | None:
        """Every walk through the graph comes through here, so this one count limits all of them."""
        self._lookups += 1
        if self._lookups > MAX_LOOKUPS or time.monotonic() > self._deadline:
            raise ValueError("This workflow is too tangled to read")
        # Only text or a number can be a node id. Turning anything else into text could be slow.
        if isinstance(v, list) and len(v) == 2 and isinstance(v[0], (str, int)) and isinstance(v[1], int):
            nid = str(v[0])
            return nid if nid in self.nodes else None
        return None

    def inputs(self, nid: str) -> dict:
        """Inputs that were actually used: follow only the selected branch of a switch."""
        ins = self.raw(nid)
        if "on_true" in ins and "on_false" in ins and "switch" in ins:
            on = self.scalar(ins["switch"])
            if isinstance(on, bool):
                return {"selected": ins["on_true" if on else "on_false"]}
        return ins

    def parents(self, nid: str) -> list[str]:
        return [p for v in self.inputs(nid).values() if (p := self.link(v))]

    def upstream(self, start: str, stop=None) -> list[str]:
        """Breadth-first, nearest first. `stop(nid)` keeps the node but does not go past it."""
        seen, order, q = {start}, [], deque([start])
        while q:
            n = q.popleft()
            order.append(n)
            if stop and n != start and stop(n):
                continue
            for p in self.parents(n):
                if p not in seen:
                    seen.add(p)
                    q.append(p)
        return order

    def scalar(self, v: Any, keys=("value", "seed", "noise_seed", "int", "float", "number", "boolean"), depth: int = 0) -> Any:
        nid = self.link(v)
        if nid is None:
            return None if isinstance(v, (list, dict)) else v
        if depth > 12:
            return None
        ins = self.inputs(nid)
        for k in ("selected", *keys):
            if k in ins:
                return self.scalar(ins[k], keys, depth + 1)
        return None

    def text(self, v: Any, depth: int = 0) -> str | None:
        """The text a value holds or links to. Each node is worked out once, so shared or looping links stay cheap."""
        if isinstance(v, str):
            return v[:MAX_PROMPT]
        nid = self.link(v)
        if nid is None or depth > 20:
            return None
        if nid not in self._texts:
            if self._chars > MAX_ALL_TEXT:
                return None
            self._texts[nid] = None  # a loop back to this node finds nothing
            self._texts[nid] = self._node_text(nid, depth)
            self._chars += len(self._texts[nid] or "")
        return self._texts[nid]

    def _node_text(self, nid: str, depth: int) -> str | None:
        ins = self.inputs(nid)
        if "string_a" in ins and "string_b" in ins:
            sep = self.text(ins.get("delimiter", ""), depth + 1) or ""
            parts = [self.text(ins[k], depth + 1) for k in ("string_a", "string_b")]
            return sep.join(p for p in parts if p)[:MAX_PROMPT] or None
        for k in ("selected", *TEXT_KEYS):
            if k in ins and (t := self.text(ins[k], depth + 1)):
                return t
        for k, x in ins.items():  # unknown text node: take the first linked text
            if not re.search(r"system|negative|instruction", k, re.I) and self.link(x) and (t := self.text(x, depth + 1)):
                return t
        return None

    def conditioning_text(self, v: Any, side: str) -> str | None:
        place = self.conditioning_place(v, side)
        return self.text(self.inputs(place[0])[place[1]]).strip() if place else None

    def conditioning_place(self, v: Any, side: str) -> tuple[str, str] | None:
        """The node and input that turn the prompt into what the sampler gets."""
        start = self.link(v)
        if start is None:
            return None
        seen, q = {start}, deque([start])
        while q:
            n = q.popleft()
            if re.search(r"zero.?out", self.cls(n), re.I):
                continue
            ins = self.inputs(n)
            if "text" in self.cls(n).lower() or "encode" in self.cls(n).lower() or "prompt" in self.cls(n).lower():
                keys = ("text", "prompt", "text_g", "t5xxl", "clip_l", side)
                for k in keys:
                    if k in ins and (t := self.text(ins[k])) and t.strip():
                        return n, k
            # Stay on conditioning-like links so image and model branches are not searched for text.
            for k, x in ins.items():
                p = self.link(x)
                if p and p not in seen and (k == side or re.match(r"cond|guider|selected", k)):
                    seen.add(p)
                    q.append(p)
        return None


def _is_generator(g: Graph, nid: str) -> bool:
    ins = g.raw(nid)
    if SAMPLER.search(g.cls(nid)) and any(k in ins for k in ("latent_image", "positive", "guider", "latent", "samples")):
        return True
    return isinstance(ins.get("model"), str) and "prompt" in ins  # API image nodes


def _prefix_matches(prefix: Any, filename: str) -> bool:
    if not isinstance(prefix, str):
        return False
    prefix = prefix[:MAX_NAME]
    lit = _base(prefix.split("%")[0]) if "%" in prefix else _base(prefix)
    return bool(lit) and filename.lower().startswith(lit.lower())


def _saves(g: Graph, filename: str) -> list[str]:
    """Save nodes that could have written this file, best guess first."""
    saves = [n for n in g.nodes if ("filename_prefix" in g.raw(n) or re.search(r"save.*image|image.*save", g.cls(n), re.I)) and g.parents(n)]
    matched = [(len(str(g.scalar(g.raw(n).get("filename_prefix"))or"")), n) for n in saves
               if _prefix_matches(g.text(g.raw(n).get("filename_prefix")), filename)]
    if matched:
        best = max(m[0] for m in matched)
        return [n for size, n in matched if size == best]
    return saves


def _composite(g: Graph, save: str) -> bool:
    stop = lambda n: _is_generator(g, n) or "decode" in g.cls(n).lower() or bool(LOADER.search(g.cls(n)))
    return any(COMPOSITE.search(g.cls(n)) and not NO_SHEET.search(g.cls(n)) for n in g.upstream(save, stop)[1:])


def _model_kind(key: str, cls: str) -> str:
    k, c = key.lower(), cls.lower()
    if "lora" in k or ("lora" in c and k.endswith("name")):
        return "lora"
    if "control_net" in k or "controlnet" in c:
        return "controlnet"
    if "vae" in k:
        return "vae"
    if "clip" in k or "text_encoder" in k:
        return "text_encoder"
    if "upscale" in c and k == "model_name":
        return "upscaler"
    if "unet" in k or "ckpt" in k or "diffusion" in k or (k == "model_name" and re.search(r"checkpoint|diffusion|unet", c)):
        return "diffusion"
    return "other"


def _models(g: Graph, ids: list[str]) -> list[dict]:
    out: list[dict] = []
    for n in ids:
        ins, cls = g.inputs(n), g.cls(n)
        for k, v in ins.items():
            if isinstance(v, dict) and isinstance(v.get("lora"), str):  # rgthree Power Lora Loader
                if v.get("on", True) and v["lora"].lower() != "none":
                    out.append({"kind": "lora", "name": v["lora"], "strength": _num(v.get("strength")), "node": n})
                continue
            if isinstance(v, str) and len(v) <= MAX_NAME and v.lower().endswith(MODEL_EXTS):
                kind = _model_kind(k, cls)
                strength = None
                if kind == "lora":
                    suffix = re.search(r"_?(\d+)$", k)
                    cand = [f"strength_{suffix[1]}", f"lora_wt_{suffix[1]}", f"model_str_{suffix[1]}"] if suffix else []
                    for sk in (*cand, "strength_model", "strength", "lora_strength"):
                        if sk in ins:
                            strength = _num(g.scalar(ins[sk]))
                            break
                    if strength == 0:
                        continue
                out.append({"kind": kind, "name": v, "strength": strength, "node": n})
    seen, uniq = set(), []
    for m in out:
        if (key := (m["kind"], m["name"])) not in seen:
            seen.add(key)
            uniq.append(m)
    return uniq[:MAX_MODELS]


def _num(v: Any) -> float | None:
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) and -1e15 < v < 1e15 else None


_KEEP = r"(?:keep|retain|preserv|maintain|match|same|exact|identical|unchanged|without (?:altering|changing)|(?:do not|don['’]t) (?:alter|change))\w*"
_FACE = r"(?:faces?|facial (?:features|identity|likeness)|likeness|identity)"
KEEPS_FACE = re.compile(rf"\b{_KEEP}\b[^.;\n]{{0,40}}\b{_FACE}\b|\b{_FACE}\b[^.;\n]{{0,30}}\b{_KEEP}\b", re.I)


def wants_likeness(prompt: str | None, sources: int) -> bool:
    """The prompt asks to keep the face of a source photo, though nothing in the workflow is labeled as one."""
    return bool(sources and prompt and KEEPS_FACE.search(prompt))


def _role(title: str, filename: str) -> str:
    for text in (title, Path(_base(filename)).stem):
        t = re.sub(r"[_\-.]+", " ", text).lower()
        if re.search(r"\b(face|head|likeness|identity|portrait source)\b", t):
            return "face"
        if re.search(r"\b(body|pose|target|base image|scene)\b", t):
            return "body"
        if text is title and re.search(r"\b(ref|reference|style|subject)\b", t):
            return "reference"
    return "unknown"


def _sources(g: Graph, ids: list[str]) -> list[dict]:
    face_loaders: set[str] = set()
    for n in g.nodes:
        if SWAP_CLASS.search(g.cls(n)):
            ins = g.inputs(n)
            keys = [k for k in FACE_INPUTS if k in ins] or (["image"] if "image" in ins and "input_image" not in ins else [])
            for k in keys:
                if p := g.link(ins[k]):
                    face_loaders |= {x for x in g.upstream(p) if LOADER.search(g.cls(x))}
    out = []
    for n in ids:
        name = g.raw(n).get("image")
        if LOADER.search(g.cls(n)) and isinstance(name, str) and name.strip():
            role = "face" if n in face_loaders else _role(g.title(n), name)
            out.append({"node_id": n, "node_title": g.title(n) or None, "role": role, "filename": name})
    return out


def _clean(v: Any, key: str = "") -> Any:
    """Make text safe to store: limited length, and no broken Unicode, which the database refuses."""
    if isinstance(v, str):
        return v[: MAX_PROMPT if key.endswith("_prompt") else MAX_NAME].encode("utf-8", "replace").decode()
    if isinstance(v, dict):
        return {k: _clean(x, k) for k, x in v.items()}
    return [_clean(x) for x in v] if isinstance(v, list) else v


def _signature(g: Graph) -> str:
    """Same nodes wired the same way give the same hash, whatever the ids or settings."""
    h = {n: g.cls(n) for n in g.nodes}
    for _ in range(3):
        h = {n: hashlib.sha1((g.cls(n) + "|" + "|".join(sorted(f"{k}={h[p]}" for k, v in g.raw(n).items() if (p := g.link(v))))).encode()).hexdigest() for n in g.nodes}
    return hashlib.sha1("".join(sorted(h.values())).encode()).hexdigest()[:12]


_OUTPUT = re.compile(r"save|preview|output|show|display", re.I)
_LOCAL = re.compile(r"^(?:filename_prefix|filename|.*(?:path|folder|directory|device|dtype))$", re.I)  # where and how, not what


def run_key(prompt: dict | None) -> str | None:
    """The same for all images from one run, and for the same workflow run with the same settings on another computer:
    node ids, folders, output names and the precision of the models don't count."""
    try:
        g = Graph(prompt or {})
        used = {p for n in g.nodes for v in g.raw(n).values() if (p := g.link(v))}
        kept = [n for n in g.nodes if n in used or not _OUTPUT.search(g.cls(n))]
        if not kept:
            return None

        def plain(v: Any) -> Any:
            g.check_time()
            if isinstance(v, str):
                name = _base(v) if len(v) <= MAX_NAME and "\n" not in v and re.search(r"\.\w{2,12}$", v) else v
                return clean_model_name(name).lower() if name.lower().endswith(MODEL_EXTS) else name.strip()
            if isinstance(v, dict):
                return {k: plain(x) for k, x in v.items()}
            return [plain(x) for x in v] if isinstance(v, list) else v

        own = {n: json.dumps([g.cls(n), {k: plain(v) for k, v in g.raw(n).items() if not g.link(v) and not _LOCAL.match(k)}], sort_keys=True) for n in kept}
        h = {n: hashlib.sha256(own[n].encode("utf-8", "replace")).hexdigest() for n in kept}
        for _ in range(2):  # and how they are wired
            h = {n: hashlib.sha256("|".join([h[n], *sorted(f"{k}={h.get(p)}" for k, v in g.raw(n).items() if (p := g.link(v)))]).encode()).hexdigest() for n in kept}
        return hashlib.sha256("".join(sorted(h.values())).encode()).hexdigest()[:32]
    except (ValueError, RecursionError):
        return None


def made_by(g: Graph, filename: str) -> tuple[list[str], str | None, int | None]:
    """The nodes behind this file, the sampler that made the picture, and whether the file is a comparison sheet."""
    sheet = None
    if saves := _saves(g, filename):
        flags = {_composite(g, s) for s in saves}
        sheet = int(flags.pop()) if len(flags) == 1 else None
        ids = g.upstream(([s for s in saves if not _composite(g, s)] or saves)[0])
    else:
        ids = list(g.nodes)
    gens = [n for n in ids if _is_generator(g, n)]
    return ids, next((n for n in gens if not REFINER.search(g.cls(n))), gens[0] if gens else None), sheet


def prompt_place(g: Graph, sampler: str) -> tuple[str, str] | None:
    """Where this sampler's positive prompt goes in."""
    ins = g.inputs(sampler)
    return (g.conditioning_place(ins.get("positive"), "positive") or g.conditioning_place(ins.get("guider"), "positive")
            or ((sampler, "prompt") if "prompt" in ins and g.text(ins["prompt"]) else None))


def parse(prompt: dict | None, filename: str) -> dict[str, Any]:
    out: dict[str, Any] = {k: None for k in (
        "positive_prompt", "negative_prompt", "model_name", "model_family", "seed", "steps", "cfg", "sampler",
        "scheduler", "likeness_method", "workflow_sig", "is_composite")}
    out.update(has_likeness_transfer=0, models=[], sources=[])
    g = Graph(prompt or {})
    if not g.nodes:
        return out
    out["workflow_sig"] = _signature(g)
    ids, main, out["is_composite"] = made_by(g, filename)
    models = _models(g, ids)
    out["sources"] = _sources(g, ids)

    if main:
        ins = g.inputs(main)
        if place := prompt_place(g, main):
            text = g.text(g.inputs(place[0])[place[1]])
            out["positive_prompt"] = text if place == (main, "prompt") else text.strip()
        guider = g.link(ins.get("guider"))
        negative = ins.get("negative") or (g.inputs(guider).get("negative") if guider else None)
        out["negative_prompt"] = g.conditioning_text(negative, "negative")
        near = {}
        for key, names in {"seed": ("seed", "noise_seed"), "steps": ("steps",), "cfg": ("cfg", "guidance"),
                           "sampler": ("sampler_name",), "scheduler": ("scheduler",)}.items():
            # Settings sit on the sampler or on the noise/sampler/sigmas/guider nodes feeding it.
            helper = [p for k in ("noise", "sampler", "sigmas", "guider") if (p := g.link(ins.get(k)))]
            pool = [main, *helper, *(x for h in helper for x in g.upstream(h, lambda n: "load" in g.cls(n).lower()))]
            for n in pool:
                hit = next((g.scalar(g.inputs(n)[k]) for k in names if k in g.inputs(n)), None)
                if hit is not None:
                    near[key] = hit
                    break
        out["seed"] = int(near["seed"]) if isinstance(near.get("seed"), (int, float)) and abs(near["seed"]) < 2**63 else None
        out["steps"] = int(near["steps"]) if _num(near.get("steps")) is not None and abs(near["steps"]) < 1e6 else None
        out["cfg"] = _num(near.get("cfg"))
        out["sampler"] = near["sampler"] if isinstance(near.get("sampler"), str) else None
        out["scheduler"] = near["scheduler"] if isinstance(near.get("scheduler"), str) else None

        api = ins.get("model")
        if isinstance(api, str):
            out["model_name"], out["model_family"] = api, family_of(api, g.cls(main))
        else:
            start = g.link(api) or next((p for k in ("guider", "sigmas") if (p := g.link(ins.get(k)))), None)
            if start:
                by_node = {m["node"]: m for m in reversed(models) if m["kind"] == "diffusion"}  # the first on each node wins
                own = next((by_node[n] for n in g.upstream(start) if n in by_node), None)
                if own:
                    out["model_name"] = clean_model_name(own["name"])
                    out["model_family"] = family_of(own["name"])
                    if out["model_family"] is None:
                        enc = [m["name"] for m in models if m["kind"] == "vae"][:20]
                        out["model_family"] = family_of(None, *enc)
    if out["model_name"] is None and (d := next((m for m in models if m["kind"] == "diffusion"), None)):
        out["model_name"], out["model_family"] = clean_model_name(d["name"]), family_of(d["name"])
    if out["positive_prompt"] is None:
        texts = [t.strip() for n in ids if re.search(r"encode|prompt|string", g.cls(n), re.I)
                 for k in TEXT_KEYS if isinstance(t := g.raw(n).get(k), str) and len(t.strip()) > 8 and t.strip() != out["negative_prompt"]]
        out["positive_prompt"] = max(texts, key=len, default=None)

    lora = next((m for m in models if m["kind"] == "lora" and SWAP_LORA.search(_base(m["name"]))), None)
    node = next((g.cls(n) for n in ids if SWAP_CLASS.search(g.cls(n))), None)
    if lora or node:
        out["has_likeness_transfer"], out["likeness_method"] = 1, strip_ext(lora["name"]) if lora else node
    elif any(s["role"] == "face" for s in out["sources"]):
        out["has_likeness_transfer"], out["likeness_method"] = 1, "Face reference image"
    elif wants_likeness(out["positive_prompt"], len(out["sources"])):
        out["has_likeness_transfer"], out["likeness_method"] = 1, "Requested in the prompt"
    out["models"] = [{k: m[k] for k in ("kind", "name", "strength")} for m in models]
    return _clean(out)
