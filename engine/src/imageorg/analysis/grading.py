"""The grade: a fixed calculation from the issue list, so equal findings always get equal grades."""
from __future__ import annotations

CLEAN = 98.0

# Points lost for one fully confident issue in a category with weight 1.
_SEVERITY = {1: 3.0, 2: 8.0, 3: 22.0, 4: 40.0, 5: 64.0}
_WEIGHT = {
    "hands": 1.0, "limbs": 1.0, "anatomy": 1.0, "face": 1.0, "likeness": 1.0, "eyes": 0.95, "seam": 0.9, "teeth": 0.8,
    "skin": 0.6, "text": 0.55, "lighting": 0.5, "background": 0.4, "other": 0.4, "blur": 0.35,
}
# Several findings about one thing should not count in full each time.
_GROUP = {
    "hands": "body", "limbs": "body", "anatomy": "body", "face": "head", "eyes": "head", "teeth": "head",
    "skin": "surface", "seam": "surface", "lighting": "surface",
}
_REPEAT = 0.5
_IGNORE_BELOW = 0.25  # confidence
_MINOR = 15.0  # points that remarks of severity 1 and 2 can cost together, however many there are
_CERTAIN = 0.7
_CRITICAL = {"hands", "limbs", "anatomy", "face", "eyes"}


def penalty(issue: dict) -> float:
    confidence = issue["confidence"]
    if confidence < _IGNORE_BELOW:
        return 0.0
    return _SEVERITY[issue["severity"]] * _WEIGHT[issue["category"]] * (0.4 + 0.6 * confidence)


def score(issues: list[dict], fail_below: float, pass_at: float = 80.0) -> float:
    groups: dict[str, list[tuple[float, bool]]] = {}
    for issue in issues:
        groups.setdefault(_GROUP.get(issue["category"], issue["category"]), []).append((penalty(issue), issue["severity"] <= 2))
    lost = [(p * _REPEAT**n, minor) for ps in groups.values() for n, (p, minor) in enumerate(sorted(ps, reverse=True))]
    # Small remarks alone never take a picture below the pass mark, wherever that is.
    small = min(sum(p for p, minor in lost if minor), max(0.0, min(_MINOR, CLEAN - pass_at)))
    grade = max(0.0, CLEAN - small - sum(p for p, minor in lost if not minor))
    if any(i["severity"] == 5 and i["confidence"] >= _CERTAIN and i["category"] in _CRITICAL for i in issues):
        grade = min(grade, max(0.0, fail_below - 1))  # holds wherever the person sets the bar
    return round(grade, 1)


def letter(grade: float) -> str:
    return next((name for name, floor in (("A", 90), ("B", 80), ("C", 70), ("D", 55)) if grade >= floor), "F")


def verdict(grade: float, pass_at: float, fail_below: float, likeness: str) -> str:
    if grade < fail_below:
        return "fail"
    return "pass" if grade >= pass_at and likeness != "fail" else "review"


def summary(issues: list[dict]) -> str:
    counted = sorted((i for i in issues if penalty(i) > 0), key=penalty, reverse=True)
    if not counted:
        return "No obvious problems found."
    main = counted[0]["description"].split(". ")[0].rstrip(" .!")
    others = len(counted) - 1
    return f"{main}, plus {others} other issue{'s' if others > 1 else ''}." if others else f"{main}."


def grade(issues: list[dict], settings: dict, likeness: str) -> dict:
    pass_at, fail_below = float(settings["pass_at"]), float(settings["fail_below"])
    value = score(issues, fail_below, pass_at)
    return {
        "grade": value, "letter": letter(value),
        "verdict": verdict(value, pass_at, fail_below, likeness), "summary": summary(issues),
    }
