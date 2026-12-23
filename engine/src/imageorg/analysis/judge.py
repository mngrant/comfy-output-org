"""A second opinion on hands from a decision model (Clef 2), on this Mac.

It writes nothing. It gives a probability for each of a few fixed questions, which takes about a third of the time of a
written answer and, on public samples, told damaged hands from good ones better than the vision model did. It can't say
what is wrong or where, so the vision model still does that. Optional: without it, hands are judged by the vision model alone.
"""
from __future__ import annotations

import base64
import math

from ..common import EngineError
from . import ollama
from .images import View, jpeg

OFF = "off"
_STATE = "A close-up cut from a picture made by an image generator."
_BROKEN = {
    "malformed": "Is a hand in this image malformed?",
    "melted": "Have fingers melted or fused together, or into what the hand touches, so that their outlines are lost?",
    "bent": "Is a finger bent or shaped in a way that is impossible for a human hand?",
    "repair": "Would a professional retoucher have to repair the hand in this image before it is published?",
}
_FINE = {
    "real": "Could this be a photo of a normal, healthy human hand, with every visible finger well formed?",
    "structure": "Does the hand have clear knuckles, separate fingers and fingertips?",
}
_WHAT = {
    "missing": "Is a finger missing or cut short where the hand is in plain view?",
    "extra": "Does a hand here have more than five fingers, or a doubled finger?",
}
BROKEN = 0.6  # from this doubt on, a hand counts as broken

# Ollama keeps every picture this model has seen: about 0.2 GB each, 88 GB after a long run. Starting afresh takes 3 seconds.
_FRESH_AFTER = 40

_missing: set[str] = set()
_looks = 0


def available(model: str) -> bool:
    """Whether this decision model is installed here and can look at pictures. Never raises."""
    if not model or model == OFF or model in _missing:
        return False
    try:
        ollama.require_model(model, needs=("decision", "vision"))
    except (EngineError, ollama.BadReply):
        _missing.add(model)  # asked once per run
        return False
    return True


def look(model: str, view: View) -> dict[str, float] | None:
    """The probability of a yes for each question, or None when there is no usable answer."""
    if not available(model):
        return None
    global _looks
    _looks += 1
    picture, unload = jpeg(view.part), _looks % _FRESH_AFTER == 0

    def ask(questions: dict[str, str]) -> dict[str, float] | None:
        try:
            reply = ollama.decide(model, _STATE, picture, {k: {"type": "noul", "instructions": q} for k, q in questions.items()}, unload)
            found = {k: float(reply["answers"][k]["noul"]) for k in questions}
        except (ollama.BadReply, EngineError, LookupError, TypeError, ValueError):
            return None
        return {k: round(p, 4) for k, p in found.items()} if all(math.isfinite(p) and 0 <= p <= 1 for p in found.values()) else None

    # The levels fit exactly these six questions. Asking more of them at once shifts every answer.
    answer = ask({**_BROKEN, **_FINE})
    if answer and doubt(answer) >= BROKEN:
        answer |= ask(_WHAT) or {}
    return answer


def doubt(answer: dict) -> float | None:
    """0 for a hand that is surely fine, 1 for one that is surely broken."""
    try:
        parts = [float(answer[k]) for k in _BROKEN] + [1 - float(answer[k]) for k in _FINE]
    except (LookupError, TypeError, ValueError):
        return None
    return sum(parts) / len(parts)


def describe(answer: dict) -> str:
    missing, extra = float(answer.get("missing") or 0), float(answer.get("extra") or 0)
    if max(missing, extra) >= 0.55:
        return "A finger looks missing or cut short." if missing >= extra else "This hand looks like it has a finger too many."
    return "This hand looks malformed."
