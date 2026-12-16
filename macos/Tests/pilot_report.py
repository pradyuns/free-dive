"""Local diagnostic timeline. Never echo untrusted event text or window contents."""
from collections import Counter
import json
from pathlib import Path
import sys

OUTCOMES = {
    "typed": "typed", "listening": "listening", "createUncertain": "check app before retry",
    "createDenied": "automation denied",
    "createShared": "shared folder refused", "drafted": "draft staged", "reviewing": "awaiting review",
    "simulated": "simulated send", "actionFailed": "action failed", "withheld": "held",
    "bridgeFailed": "intent check failed",
    "failed": "dictation failed", "inputFailed": "mic failed", "denied": "mic denied",
    "planFailed": "planner failed", "planReady": "planner returned", "timedOut": "timeout",
    "expired": "expired", "cancelled": "cancelled", "attached": "connected", "stopped": "stopped",
    "draftReady": "composer draft ready", "composerRequested": "composer requested, unverified",
    "composerUnavailable": "composer unavailable", "previewOnly": "preview only",
    "clarified": "clarification needed", "autoEndpoint": "automatic endpoint",
    "shortcutStart": "shortcut started", "shortcutRelease": "shortcut released",
    "shortcutPinned": "shortcut window pinned", "shortcutReturnRequested": "focus return requested, unverified",
    "proposalAccepted": "proposal accepted", "recipientResolved": "recipient resolved",
    "reviewInvalidated": "review invalidated",
    "shortcutUnavailable": "shortcut unavailable", "permissionMissing": "permission missing",
    "preflight": "preflight", "awaitingRecipient": "awaiting recipient", "editedDraft": "draft edited",
    "bridgeUnavailable": "bridge unavailable", "unavailable": "dictation unavailable",
    "mismatch": "verification mismatch", "stale": "stale", "flagged": "FLAGGED",
    "visualSearch": "visual search", "visualMatch": "visual match", "visualMiss": "visual miss",
    "visualAmbiguous": "visual ambiguous", "visualLost": "visual lost",
}
INTERRUPTIONS = {
    "focusLost": "focus lost", "editing": "editing", "selectedTarget": "target selected",
    "targetChanged": "target changed", "shortcutAbandoned": "shortcut abandoned",
    "speechGap": "speech gap", "activationLost": "activation lost",
}
TARGETS = {"Home", "Sample", "Notes", "TextEdit", "Safari", "Compose"}
FAULTS = set("window changed permission unavailable boundary unverified notEmpty format copy clock gap limit overflow packet noAudio".split())


# These events can be recorded immediately after Pilot.invalidate increments the turn.
INVALIDATED = {"failed", "inputFailed", "unavailable", "timedOut", "expired", "stopped"}
REQUEST_RESULTS = {
    "drafted", "draftReady", "reviewing", "previewOnly", "clarified", "awaitingRecipient",
    "withheld", "cancelled", "mismatch", "actionComplete", "actionFailed", "bridgeFailed",
    "bridgeUnavailable", "denied", "permissionMissing", "shortcutUnavailable", "composerUnavailable",
    "composerRequested", "createVerified", "createDenied", "createShared", "createUncertain",
    "insertVerified", "simulated",
} | INVALIDATED | INTERRUPTIONS.keys()


def read_turns(lines):
    groups = {}
    previous = previous_turn = -1
    for seq, line in enumerate(lines):
        row = json.loads(line)
        turn, ms, event = row["turn"], row["ms"], row["event"]
        if (type(row["seq"]) is not int or row["seq"] != seq or
                type(turn) is not int or not 0 <= turn <= 2**63 - 1 or
                type(ms) not in (int, float) or not 0 <= ms <= 2**63 - 1 or
                ms < previous or turn < previous_turn or not isinstance(event, str)):
            raise ValueError()
        previous, previous_turn = ms, turn
        target = row.get("target")
        fault = row.get("desktopFault") or row.get("audioFault")
        groups.setdefault(turn, []).append((
            event, ms, target if isinstance(target, str) and target in TARGETS else None,
            fault if isinstance(fault, str) and fault in FAULTS else None,
        ))
    return groups


def summarize(rows, following, counts):
    notes = []
    times = {}
    target = None
    voice_start = release = action = last_step = creation = insertion = None
    incomplete = False

    def missing(label):
        nonlocal incomplete
        incomplete = True
        notes.append(label)

    def latency(label, elapsed):
        notes.append(f"{label} {elapsed:.1f} ms")

    for event, ms, destination, fault in rows:
        if event == "routed":
            notes.append(f"routed {target or 'unknown'} to {destination or 'unknown'}")
            target = destination
        elif destination and target is None:
            notes.append(destination)
            target = destination
        times.setdefault(event, ms)
        # An unbound origin at key-down still lets the user dictate a note.
        # The same event after recognition refuses a navigation request.
        blocked = event == "shortcutUnbound" and "recognized" in times
        if event == "shortcutUnbound":
            notes.append("shortcut navigation blocked" if blocked else "no shortcut window")
        elif event in OUTCOMES:
            notes.append(OUTCOMES[event])
        if event in INTERRUPTIONS:
            notes.append("interruption " + INTERRUPTIONS[event])
        if fault:
            notes.append(fault)

        if event in ("shortcutRelease", "released") and release is None:
            voice_start = release = ms
        if release is not None and (event in REQUEST_RESULTS or blocked):
            latency("release to outcome", ms - release)
            release = None

        if event == "actionStart":
            if action is not None:
                missing("action completion missing")
            action, last_step = ms, None
        elif event == "stepVerified":
            if action is not None:
                counts["verified steps"] += 1
                notes.append("step verified")
                if last_step is None:
                    latency("first step", ms - action)
                    if voice_start is not None:
                        latency("release to first step", ms - voice_start)
                    if "proposalAccepted" in times:
                        latency("acceptance to first step", ms - times["proposalAccepted"])
                else:
                    latency("later step", ms - last_step)
                    latency("from action start", ms - action)
                last_step = ms
            else:
                missing("step without action start")
        elif event == "actionComplete":
            if action is not None and last_step is not None:
                counts["navigation completed"] += 1
                notes.append("action complete")
                latency("action duration", ms - action)
            else:
                missing("action completion without verification")
            action = last_step = None
        elif event in INTERRUPTIONS or event in {"actionFailed", "stopped", "timedOut"}:
            action = last_step = None

        if event == "createRequested":
            if creation is not None:
                missing("creation requested, outcome unknown")
            creation = ms
        elif event in {"createVerified", "createDenied", "createShared", "createUncertain"}:
            if creation is not None and event == "createVerified":
                counts["creations verified"] += 1
                notes.append("creation verified")
                latency("creation", ms - creation)
            elif event == "createVerified":
                missing("creation readback without request")
            creation = None
        elif event == "confirmedInsert":
            if insertion is not None:
                missing("insert requested, outcome unknown")
            insertion = ms
        elif event == "insertVerified":
            if insertion is not None:
                counts["inserts verified"] += 1
                notes.append("insert verified")
                latency("insert", ms - insertion)
            else:
                missing("insert readback without request")
            insertion = None
        elif event == "composerRequested":
            counts["composer requests (unverified)"] += 1
        elif event == "reviewInvalidated":
            counts["reviews invalidated"] += 1

    if creation is not None:
        missing("creation requested, outcome unknown")
    if insertion is not None:
        missing("insert requested, outcome unknown")
    if "prepare" in times and times.keys().isdisjoint({"drafted", "draftReady", "awaitingRecipient"}):
        notes.append("draft intent only")
    if "recipientResolved" in times and "draftReady" not in times:
        missing("draft review missing")
    invalidated = following and following[0] in INVALIDATED
    if not invalidated and times.keys().isdisjoint(REQUEST_RESULTS):
        if "actionStart" not in times:
            if "typed" in times:
                missing("typed outcome missing")
            if "proposalAccepted" in times:
                missing("proposal outcome missing")
        if "planStart" in times and times.keys().isdisjoint({"planReady", "planFailed"}):
            missing("planner outcome missing")
        if times.keys().isdisjoint({"released", "shortcutRelease"}):
            if "listening" in times:
                missing("voice release missing")
            elif "permission" in times:
                missing("voice startup incomplete")
            if "shortcutStart" in times:
                missing("shortcut release missing")
    if action is not None:
        if last_step is None:
            notes.append("no verified step")
        missing("action completion missing")
    if release is not None:
        if invalidated:
            event, ms, _, _ = following
            notes.append(OUTCOMES[event])
            latency("release to outcome", ms - release)
        else:
            missing("voice outcome missing")
    for start, end, label in [
        ("shortcutStart", "listening", "press to listening"), ("starting", "listening", "mic start"),
        ("released", "recognized", "dictation"), ("released", "drafted", "finish to draft"),
        ("recognized", "actionStart", "recognition to action start"),
        ("awaitingRecipient", "recipientResolved", "recipient wait"),
        ("draftReady", "composerRequested", "review to composer request"),
        ("drafted", "createRequested", "review to creation request"),
        ("drafted", "confirmedInsert", "review to insert request"),
        ("planStart", "planReady", "planner"),
    ]:
        if start in times and end in times and times[end] >= times[start]:
            latency(label, times[end] - times[start])
    counts["typed"] += "typed" in times
    counts["voice"] += not times.keys().isdisjoint({"shortcutStart", "permission", "listening", "released"})
    counts["incomplete turns"] += incomplete
    return notes


def report(lines, *, totals=False):
    try:
        groups = read_turns(lines)
    except (ValueError, TypeError, KeyError, OverflowError, RecursionError, OSError):
        raise ValueError("Invalid pilot log") from None
    turns = list(groups.items())
    counts = Counter()
    for index, (turn, rows) in enumerate(turns):
        following = None
        if index + 1 < len(turns) and turns[index + 1][0] == turn + 1:
            following = turns[index + 1][1][0]
        notes = summarize(rows, following, counts)
        if notes:
            yield f"Turn {turn} | " + " | ".join(notes)
    if totals:
        if not turns:
            raise ValueError("Invalid pilot log")
        labels = ("typed", "voice", "verified steps", "navigation completed", "creations verified",
                  "inserts verified", "reviews invalidated", "composer requests (unverified)", "incomplete turns")
        yield "Session totals | " + " | ".join(f"{label} {counts[label]}" for label in labels)


def main(args=()):
    if args and list(args) != ["--tests"]:
        raise SystemExit("Usage: pilot_report.py [--tests]")
    try:
        root = Path.home() / "Library/Logs/FreeDive" / ("PilotTests" if args else "Pilot")
        if root.is_symlink():
            raise ValueError()
        latest = max((p for p in root.glob("*.jsonl") if not p.is_symlink() and p.is_file()),
                     key=lambda p: p.stat().st_mtime_ns)
        with latest.open() as stream:
            print("\n".join(report(stream, totals=True)))
    except (OSError, ValueError, RuntimeError):
        raise SystemExit("Pilot log missing or incomplete. No report generated.") from None


if __name__ == "__main__":
    main(sys.argv[1:])
