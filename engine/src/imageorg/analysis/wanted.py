"""Did the prompt ask for what a rented GPU found artificial? Worked out on this Mac from text alone, in about two seconds
instead of the twelve that another look at the picture takes. It can only drop a complaint, never add one."""
from __future__ import annotations

import re

from . import findings, ollama, prompts

_FIT = "The face does not go with the neck and hair: "
_RULED_OUT = re.compile(r"\b(?:no|not|non|never|without|avoid|isn['’]t|don['’]t|free of|instead of)\b[^.,;:\n]*$", re.I)


def _plain(text) -> str:
    return " ".join(str(text or "").lower().split())


def _in_prompt(words, prompt: str) -> bool:
    """Whether the prompt really holds these words, and not only to rule them out. The model sometimes makes them up."""
    words, prompt = _plain(words).strip(" .,;:\"'“”"), _plain(prompt)
    if not words:
        return False
    starts = [m.start() for m in re.finditer(re.escape(words), prompt)]
    return any(not _RULED_OUT.search(prompt[:at]) for at in starts) and not re.match(r"(?:no|not|never|without|avoid)\b", words)


def verdicts(model: str, prompt: str, remarks: list[str]) -> list[str]:
    """"asked_for", "not_asked_for" or "unclear" for each. Anything unusable is unclear."""
    try:
        answer = ollama.ask(model, prompts.WANTED_SYSTEM, prompts.wanted(prompt, remarks), None, prompts.WANTED_SCHEMA)
    except ollama.BadReply:
        answer = {}
    said: dict[int, list[str]] = {}
    for r in answer.get("remarks") if isinstance(answer.get("remarks"), list) else []:
        if isinstance(r, dict) and isinstance(r.get("number"), int):
            verdict = r.get("verdict")
            if verdict not in ("asked_for", "not_asked_for") or verdict == "asked_for" and not _in_prompt(r.get("words"), prompt):
                verdict = "unclear"
            said.setdefault(r["number"], []).append(verdict)
    return [said[n][0] if len(said.get(n, [])) == 1 else "unclear" for n in range(1, len(remarks) + 1)]


def settle(model: str, prompt: str, record: dict, tell=None) -> bool:
    """Takes the complaints that the prompt asked for out of `record`. False when text can't settle it: then `record` keeps
    its answer, and only another look at the picture helps. What was decided, and what was dropped, stays on record."""
    answer, fit = record["answer"], record["kind"] == "fit"
    usable = lambda raw: findings.parse_issues({"issues": [raw]}, prompts.SCENE_CATEGORIES, "vlm:scene")
    if fit:
        differences = [" ".join(str(d).split())[:80] for d in answer["differences"][:5]]
        remarks = [_FIT + ", ".join(differences)]
    else:
        listed = [(n, found[0]["description"]) for n, raw in enumerate(answer["issues"][:20]) if (found := usable(raw))]
        remarks = [text for _, text in listed]
    if not remarks:
        return True
    said = verdicts(model, prompt, remarks)
    check = {"view": "words", "on": "mac", "sent": False, "verdicts": said}
    record["checks"].append(check)
    if "unclear" in said:
        return False
    count = said.count("asked_for")
    if count and fit:
        check["dropped"], record["answer"] = answer["differences"], {**answer, "differences": []}
    elif count:
        away = {n for (n, _), verdict in zip(listed, said) if verdict == "asked_for"}
        check["dropped"] = [raw for n, raw in enumerate(answer["issues"]) if n in away]
        record["answer"] = {**answer, "issues": [raw for n, raw in enumerate(answer["issues"]) if n not in away]}
    if tell:
        text = ("The prompt didn’t ask for this look, so it counts." if not count else "The prompt asked for this look, so it doesn’t count." if count == len(said)
                else f"The prompt asked for {count} of these {len(said)}, so {'it doesn’t' if count == 1 else 'they don’t'} count.")
        tell(kind="again" if count else "note", text=f"{text} Compared as text on this Mac.")
        if count and not fit:  # "again" also cleared those that stay
            for issue in findings.parse_issues(record["answer"], prompts.SCENE_CATEGORIES, "vlm:scene"):
                tell(kind="found", issue=issue)
    return True
