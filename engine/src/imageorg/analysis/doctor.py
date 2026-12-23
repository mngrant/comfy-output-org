"""Is everything needed for analysis in place, and if not, what should the person do?"""
from __future__ import annotations

from ..common import DEFAULTS, EngineError
from . import facemodels, judge, ollama, vision


def preflight(settings: dict) -> None:
    """Raise EngineError with a plain message when analysis can't start."""
    ollama.require_model(settings.get("vision_model") or DEFAULTS["vision_model"], refresh=True)
    if not facemodels.ready():
        raise EngineError("The face comparison models are not installed. Run setup to download them (about 260 MB).")


def doctor_checks(settings: dict) -> list[dict]:
    model = settings.get("vision_model") or DEFAULTS["vision_model"]
    checks = []

    def add(name: str, ok: bool, detail: str, fix: str = "") -> None:
        checks.append({"name": name, "ok": ok, "detail": detail, "fix": "" if ok else fix})

    try:
        available = [m["name"] for m in ollama.list_vision_models()]
    except (EngineError, ollama.BadReply) as e:
        add("Ollama", False, str(e), "Open the Ollama app, wait a few seconds, then check again.")
        add("Vision model", False, "Can't be checked until Ollama is running.", "Fix Ollama first.")
    else:
        add("Ollama", True, f"Running on this Mac with {len(available)} local vision models.")
        try:
            ollama.require_model(model, refresh=True)
            add("Vision model", True, f"{model} is installed and runs on this Mac.")
        except (EngineError, ollama.BadReply) as e:
            choice = f"In Settings, choose one of: {', '.join(available[:4])}." if available else (
                f"Run in Terminal: ollama pull {DEFAULTS['vision_model']}"
            )
            add("Vision model", False, str(e), choice)
        checker = settings.get("hand_model") or DEFAULTS["hand_model"]
        if checker == judge.OFF:
            add("Hand checker (optional)", True, "Turned off in Settings.")
        elif judge.available(checker):
            add("Hand checker (optional)", True, f"{checker} is installed and gives a second opinion on hands.")
        else:
            add("Hand checker (optional)", True, f"Not installed. Hands are checked by the vision model alone. To add it, run in Terminal: ollama pull {checker}")

    for file in facemodels.MODELS:
        state = facemodels.verify(file)
        add(file.label, state == "ok",
            {"ok": "Installed and verified.", "missing": "Not downloaded yet.", "corrupt": "The file is damaged."}[state],
            "Run setup to download it.")

    problem = vision.self_test()
    add("Apple Vision", problem is None, "Working." if problem is None else problem,
        "Restart the Mac, then check again. If it still fails, install the latest macOS update.")
    return checks
