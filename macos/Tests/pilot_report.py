"""Local diagnostic timeline. Never echo untrusted event text or window contents."""
import json
import math
from pathlib import Path

OUTCOMES = {
    "createVerified": "creation verified", "createUncertain": "check app before retry",
    "createRequested": "creation requested, outcome unknown", "createDenied": "automation denied",
    "createShared": "shared folder refused", "drafted": "draft staged", "reviewing": "awaiting review",
    "confirmedInsert": "insert requested, outcome unknown", "insertVerified": "insert verified",
    "simulated": "simulated send", "actionFailed": "action failed", "withheld": "held",
    "prepare": "draft intent only", "stepVerified": "step verified", "bridgeFailed": "intent check failed",
    "failed": "dictation failed", "inputFailed": "mic failed", "denied": "mic denied",
    "planFailed": "planner failed", "planReady": "planner returned", "timedOut": "timeout",
    "expired": "expired", "cancelled": "cancelled", "attached": "connected", "stopped": "stopped",
}
FAULTS = set("window changed permission unavailable boundary unverified notEmpty format copy clock gap limit overflow packet noAudio".split())


def report(lines):
    groups = {}
    previous = -1
    for seq, line in enumerate(lines):
        row = json.loads(line)
        t, ms, event = row["turn"], row["ms"], row["event"]
        if (row["seq"] != seq or type(t) is not int or t < 0 or
                type(ms) not in (int, float) or not math.isfinite(ms) or ms < previous):
            raise ValueError()
        previous = ms
        times, notes = groups.setdefault(t, ({}, []))
        if not times and row.get("target") in ("Sample", "Notes", "TextEdit", "Safari"):
            notes.append(row["target"])
        times.setdefault(event, ms)
        if event in OUTCOMES:
            notes.append(OUTCOMES[event])
        fault = row.get("desktopFault") or row.get("audioFault")
        if fault in FAULTS:
            notes.append(fault)
        if event == "flagged":
            notes.append("FLAGGED")
    for turn, (times, notes) in groups.items():
        if "drafted" in times and "prepare" in times:
            notes.remove(OUTCOMES["prepare"])
        if "createRequested" in times and any(e in times for e in
                ("createVerified", "createDenied", "createShared", "createUncertain")):
            notes.remove(OUTCOMES["createRequested"])
        if "insertVerified" in times and "confirmedInsert" in times:
            notes.remove(OUTCOMES["confirmedInsert"])
        if not notes:
            continue
        for start, end, label in [
            ("released", "recognized", "dictation"), ("released", "drafted", "finish to draft"),
            ("createRequested", "createVerified", "creation"), ("actionStart", "stepVerified", "first step"),
            ("planStart", "planReady", "planner"),
        ]:
            if start in times and end in times and times[end] >= times[start]:
                notes.append(f"{label} {times[end]-times[start]:.1f} ms")
        yield f"Turn {turn} | " + " | ".join(notes)


if __name__ == "__main__":
    try:
        root = Path.home() / "Library/Logs/FreeDive/Pilot"
        latest = max((p for p in root.glob("*.jsonl") if not p.is_symlink()), key=lambda p: p.stat().st_mtime_ns)
        with latest.open() as stream:
            print("\n".join(report(stream)))
    except (OSError, ValueError, TypeError, KeyError, OverflowError):
        raise SystemExit("Pilot log missing or incomplete. No report generated.") from None
