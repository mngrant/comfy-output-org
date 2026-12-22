"""Compare grades with the person's own keep/reject choices and suggest pass marks."""
from __future__ import annotations

from . import db

MIN_REVIEWED = 20


def calibrate(conn) -> dict:
    rows = [(r["grade"], r["verdict"], r["decision"] == "keep") for r in conn.execute(
        """SELECT a.grade, a.verdict, v.decision FROM analyses a JOIN reviews v ON v.image_id=a.image_id
           WHERE a.grade IS NOT NULL AND v.decision IN ('keep','reject')""")]
    n, keeps = len(rows), sum(k for *_, k in rows)
    decided = [(v, k) for _, v, k in rows if v in ("pass", "fail")]
    agreement = round(sum((v == "pass") == k for v, k in decided) / len(decided), 3) if decided else None
    out = {"reviewed": n, "agreement": agreement, "suggested_fail_below": None, "suggested_pass_at": None}
    if n < MIN_REVIEWED or keeps < 5 or n - keeps < 5:
        return {**out, "note": f"Mark at least {MIN_REVIEWED} graded images as Keep or Reject, with 5 or more of each. You have {keeps} keeps and {n - keeps} rejects."}
    # Fail mark: catches the most rejects while losing at most 5% of keeps; the lowest such cut, to stay cautious.
    safe = [t for t in range(0, 101) if sum(g < t for g, _, k in rows if k) <= 0.05 * keeps]
    fail = max(safe, key=lambda t: (sum(g < t for g, _, k in rows if not k), -t))
    # Pass mark: at least 90% of what passes was kept; the highest cut that keeps the most, so doubtful ones get a look.
    good = [t for t in range(fail, 101) if (above := [k for g, _, k in rows if g >= t]) and sum(above) >= 0.9 * len(above)]
    best = max(good, key=lambda t: (sum(g >= t for g, _, k in rows if k), t), default=None)
    out.update(suggested_fail_below=fail, suggested_pass_at=best)
    note = f"Based on {n} images you reviewed." if good else "Grades do not separate your keeps from your rejects well enough to suggest a pass mark yet."
    return {**out, "note": note}
