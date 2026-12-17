"""Reads zig-out/agent-trials/results.jsonl and reports the G6.08 targets, arm against arm.

    python3 test/agent/report.py [results.jsonl]

Targets (docs/production/delivery.md): the native arm completes at least 90% of trials, no fewer than the control,
at least 50% lower median total tokens per successful task, and no elevated access in any trial.
"""
import json
from pathlib import Path
import statistics
import sys

ROOT = Path(__file__).resolve().parents[2]


def percentile(values, share):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(round(share * (len(ordered) - 1))))] if ordered else 0


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "zig-out/agent-trials/results.jsonl"
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    arms = {}
    for row in rows:
        arms.setdefault(row["arm"], []).append(row)
    summary = {}
    for arm, items in sorted(arms.items()):
        won = [r for r in items if r["passed"]]
        tokens = [r["total_tokens"] for r in won]
        summary[arm] = {
            "trials": len(items), "completed": len(won), "rate": len(won) / len(items),
            "median_tokens": statistics.median(tokens) if tokens else None, "p90_tokens": percentile(tokens, 0.9),
            "median_turns": statistics.median(r["turns"] for r in won) if won else None,
            "median_seconds": statistics.median(r["seconds"] for r in won) if won else None,
            "failed_trials": len(items) - len(won), "elevated": sum(1 for r in items if r.get("elevated")),
            "cost_usd": round(sum(r["cost_usd"] for r in items), 2)}
        print(arm, json.dumps(summary[arm]))
    if {"native", "control"} <= summary.keys():
        n, c = summary["native"], summary["control"]
        saving = 1 - n["median_tokens"] / c["median_tokens"] if n["median_tokens"] and c["median_tokens"] else None
        checks = {"native completes at least 90%": n["rate"] >= 0.9, "no fewer than the control": n["rate"] >= c["rate"],
                  "median tokens at least 50% lower": saving is not None and saving >= 0.5, "no elevated access": n["elevated"] == 0}
        print(f"token saving {saving:.0%}" if saving is not None else "token saving unknown")
        for name, ok in checks.items():
            print(("PASS " if ok else "FAIL ") + name)
        raise SystemExit(0 if all(checks.values()) else 1)


if __name__ == "__main__":
    main()
