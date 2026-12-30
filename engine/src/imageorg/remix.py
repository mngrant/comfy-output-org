"""Puts another prompt, and another input image, into a workflow ComfyUI wrote into a file. The original is never changed."""
from __future__ import annotations

import copy
import json
import random
import re
from typing import Any

from . import workflow
from .common import EngineError

# One text for several text models, as in Flux and SDXL. A prompt has to go into each.
_ENCODER_TEXTS = ("text", "prompt", "text_g", "text_l", "t5xxl", "clip_l", "clip_g")
# Nodes that hand a text on unchanged. Any other might shorten, translate or rewrite it.
_PASSES_ON = re.compile(r"string|text|primitive|prompt|reroute|switch|show|preview|note", re.I)
_REWRITES = re.compile(r"llm|ollama|generat|caption|florence|describe|vision|vl\b|gemini|gpt|claude|wildcard|random|translat|replace|regex|styl|enhanc|trim|split", re.I)
_SEED = re.compile(r"(?:^|_)seed(?:_num)?$", re.I)
TANGLED = "The prompt couldn't be put into this workflow, because its own prompt wasn't found in it. Copy the prompt and paste it in ComfyUI."


class Remix:
    """One workflow being filled in: `api` is what runs, `editor` is what ComfyUI's window opens. `editor` is None if it can't be filled in."""

    def __init__(self, api_text: str | None, editor_text: str | None, filename: str):
        self.api, self.editor = copy.deepcopy(workflow._loads(api_text)), copy.deepcopy(workflow._loads(editor_text))
        if not self.api:
            raise EngineError("This file has no workflow that can be run. Choose the workflow of another image.")
        if not isinstance((self.editor or {}).get("nodes"), list):
            self.editor = None
        try:
            self.g = workflow.Graph(self.api)
            self.ids, self.main, _ = workflow.made_by(self.g, filename)
            self.place = workflow.prompt_place(self.g, self.main) if self.main else None
        except ValueError as e:
            raise EngineError(f"{e}. Choose the workflow of another image.") from e

    # ---------- what is there ----------

    def slots(self) -> list[dict]:
        """The nodes an image goes into. A face photo comes last, because the picture to change is rarely that."""
        found = []
        for n in self.ids:
            name = self.g.raw(n).get("image")
            if workflow.LOADER.search(self.g.cls(n)) and isinstance(name, str) and name.strip():
                title = self.g.title(n)
                found.append({"node": n, "title": title or self.g.cls(n), "file": name, "role": workflow._role(title, name)})
        return sorted(found, key=lambda s: ("body", "unknown", "reference", "face").index(s["role"]))

    # ---------- changing ----------

    def set_prompt(self, text: str) -> None:
        if not self.place:
            raise EngineError(TANGLED)
        old = self._text(self.place)
        samplers = [n for n in self.ids if workflow._is_generator(self.g, n)]
        places = {p for n in samplers if (p := workflow.prompt_place(self.g, n)) and self._text(p) == old}  # a second pass often has the same prompt
        for node, key in sorted(places | {self.place}):
            ins = self.g.inputs(node)
            keys = [k for k in _ENCODER_TEXTS if k in ins and self._text((node, k))] if key in _ENCODER_TEXTS else [key]
            for k in keys:
                self._edit_text(node, k, text)
                self.api[node]["inputs"][k] = text  # directly, so nothing in between can change it

    def slot(self, node: str | None) -> str:
        """The chosen place for an image, or the likeliest one."""
        nodes = [s["node"] for s in self.slots()]
        if not nodes or node and node not in nodes:
            raise EngineError("This workflow takes no input image, so it can't change one. Choose the workflow of an image that was made from another.")
        return node or nodes[0]

    def set_image(self, node: str, name: str) -> None:
        self._edit(node, self.api[node]["inputs"]["image"], name)
        self.api[node]["inputs"]["image"] = name

    def new_seed(self) -> None:
        """Or ComfyUI finds nothing to do when the same job is sent twice."""
        seed, holders = random.randrange(2**48), set()
        for n in self.ids:
            for key, value in self.g.raw(n).items():
                if not _SEED.search(key):
                    continue
                if (giver := self.g.link(value)) is not None:
                    holders |= {(giver, k) for k, v in self.g.raw(giver).items() if k in ("seed", "noise_seed", "value", "int") and _is_int(v)}
                elif _is_int(value):
                    holders.add((n, key))
        for n, key in holders:
            self._edit(n, self.api[n]["inputs"][key], seed)
            self.api[n]["inputs"][key] = seed

    # ---------- the editor's side ----------

    def _text(self, place: tuple[str, str]) -> str:
        return (self.g.text(self.g.inputs(place[0]).get(place[1])) or "").strip()

    def _edit_text(self, node: str, key: str, new: str) -> None:
        """In the editor a linked text stays linked, so the new one goes where the old one was typed."""
        if not self.editor:
            return
        typed = self._typed(node, key)
        if not typed:
            self.editor = None
            return
        longest = max(typed, key=lambda t: len(t[1]))
        for at, old in typed:
            self._edit(at, old, new if (at, old) == longest else "")

    def _typed(self, node: str, key: str) -> list[tuple[str, str]]:
        """(node, text) for each typed text this input is made of. Empty when something on the way may change it."""
        return self._follow(node, key, self.g.inputs(node).get(key), 0)

    def _follow(self, node: str, key: str, value: Any, depth: int) -> list[tuple[str, str]]:
        if isinstance(value, str):
            return [(node, self.api[node]["inputs"][key])] if value.strip() else []
        giver = self.g.link(value)
        if giver is None or depth > 20 or not _PASSES_ON.search(self.g.cls(giver)) or _REWRITES.search(self.g.cls(giver)):
            return []
        ins, raw = self.g.inputs(giver), self.g.raw(giver)
        if "selected" in ins:  # the branch of a switch that was used
            on = "on_true" if ins["selected"] is raw["on_true"] else "on_false"
            return self._follow(giver, on, raw[on], depth + 1)
        if "string_a" in ins and "string_b" in ins:
            return [t for k in ("string_a", "string_b") for t in self._follow(giver, k, ins[k], depth + 1)]
        k = next((k for k in workflow.TEXT_KEYS if k in ins and self.g.text(ins[k])), None)
        return self._follow(giver, k, ins[k], depth + 1) if k else []

    def _edit(self, node: str, old: Any, new: Any) -> None:
        """Changes a node's own field. Its place in the editor's list isn't known, but what was in it is."""
        if not self.editor:
            return
        changed = False
        for n in self._editor_nodes(node):
            values = n.get("widgets_values")
            for at, value in list(enumerate(values) if isinstance(values, list) else values.items() if isinstance(values, dict) else ()):
                if type(value) is type(old) and value == old:
                    values[at], changed = new, True
        if not changed:
            self.editor = None

    def _editor_nodes(self, node: str) -> list[dict]:
        """The node, and the subgraphs around it, which can hold the value instead. "12:3" is node 3 in subgraph node 12."""
        nodes, found = self.editor["nodes"], []
        definitions = self.editor.get("definitions")
        subgraphs = {s.get("id"): s for s in (definitions.get("subgraphs") if isinstance(definitions, dict) else None) or [] if isinstance(s, dict)}
        for part in node.split(":"):
            n = next((n for n in nodes if isinstance(n, dict) and str(n.get("id")) == part), None)
            if n is None:
                return []
            found.append(n)
            inside = subgraphs.get(n.get("type"), {}).get("nodes")
            nodes = inside if isinstance(inside, list) else []
        return found

    def texts(self) -> dict[str, str | None]:
        return {"api": json.dumps(self.api, ensure_ascii=False), "editor": json.dumps(self.editor, ensure_ascii=False) if self.editor else None}


def _is_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)
