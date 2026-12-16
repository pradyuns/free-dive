"""Local diagnostic timeline. Never echo untrusted event text or window contents."""
import json
from pathlib import Path

OUTCOMES = {
    "createVerified": "creation verified", "createUncertain": "check app before retry",
    "createDenied": "automation denied",
    "createShared": "shared folder refused", "drafted": "draft staged", "reviewing": "awaiting review",
    "insertVerified": "insert verified",
    "simulated": "simulated send", "actionFailed": "action failed", "withheld": "held",
    "bridgeFailed": "intent check failed",
    "failed": "dictation failed", "inputFailed": "mic failed", "denied": "mic denied",
    "planFailed": "planner failed", "planReady": "planner returned", "timedOut": "timeout",
    "expired": "expired", "cancelled": "cancelled", "attached": "connected", "stopped": "stopped",
    "draftReady": "composer draft ready", "composerRequested": "composer requested, unverified",
    "composerUnavailable": "composer unavailable", "previewOnly": "preview only",
    "clarified": "clarification needed", "autoEndpoint": "automatic endpoint",
    "shortcutStart": "shortcut started", "shortcutRelease": "shortcut released",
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
VOICE_RESULTS = {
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


def summarize(rows, following):
    notes = []
    times = {}
    target = None
    voice_start = release = action = last_step = creation = insertion = None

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
        if event in OUTCOMES:
            notes.append(OUTCOMES[event])
        if event in INTERRUPTIONS:
            notes.append("interruption " + INTERRUPTIONS[event])
        if fault:
            notes.append(fault)

        if event in ("shortcutRelease", "released") and release is None:
            voice_start = release = ms
        if release is not None and event in VOICE_RESULTS:
            latency("release to outcome", ms - release)
            release = None

        if event == "actionStart":
            if action is not None:
                notes.append("action completion missing")
            action, last_step = ms, None
        elif event == "stepVerified":
            notes.append("step verified")
            if action is not None:
                if last_step is None:
                    latency("first step", ms - action)
                    if voice_start is not None:
                        latency("release to first step", ms - voice_start)
                else:
                    latency("later step", ms - last_step)
                    latency("from action start", ms - action)
                last_step = ms
        elif event == "actionComplete":
            if action is not None and last_step is not None:
                notes.append("action complete")
                latency("action duration", ms - action)
            else:
                notes.append("action completion without verification")
            action = last_step = None
        elif event in INTERRUPTIONS or event in {"actionFailed", "stopped", "timedOut"}:
            action = last_step = None

        if event == "createRequested":
            creation = ms
        elif event in {"createVerified", "createDenied", "createShared", "createUncertain"}:
            if creation is not None and event == "createVerified":
                latency("creation", ms - creation)
            creation = None
        elif event == "confirmedInsert":
            insertion = ms
        elif event == "insertVerified" and insertion is not None:
            latency("insert", ms - insertion)
            insertion = None

    if creation is not None:
        notes.append("creation requested, outcome unknown")
    if insertion is not None:
        notes.append("insert requested, outcome unknown")
    if "prepare" in times and times.keys().isdisjoint({"drafted", "draftReady"}):
        notes.append("draft intent only")
    if action is not None:
        if last_step is None:
            notes.append("no verified step")
        notes.append("action completion missing")
    if "listening" in times and times.keys().isdisjoint(VOICE_RESULTS | {"released", "shortcutRelease"}):
        if not following or following[0] not in INVALIDATED:
            notes.append("voice release missing")
    if release is not None:
        if following and following[0] in INVALIDATED:
            event, ms, _, _ = following
            notes.append(OUTCOMES[event])
            latency("release to outcome", ms - release)
        else:
            notes.append("voice outcome missing")
    if "shortcutStart" in times and times.keys().isdisjoint(VOICE_RESULTS | {"shortcutRelease", "released"}):
        if not following or following[0] not in INVALIDATED:
            notes.append("shortcut release missing")
    for start, end, label in [
        ("released", "recognized", "dictation"), ("released", "drafted", "finish to draft"),
        ("planStart", "planReady", "planner"),
    ]:
        if start in times and end in times and times[end] >= times[start]:
            latency(label, times[end] - times[start])
    return notes


def report(lines):
    try:
        groups = read_turns(lines)
    except (ValueError, TypeError, KeyError, OverflowError, RecursionError, OSError):
        raise ValueError("Invalid pilot log") from None
    turns = list(groups.items())
    for index, (turn, rows) in enumerate(turns):
        following = None
        if index + 1 < len(turns) and turns[index + 1][0] == turn + 1:
            following = turns[index + 1][1][0]
        notes = summarize(rows, following)
        if notes:
            yield f"Turn {turn} | " + " | ".join(notes)


def main():
    try:
        root = Path.home() / "Library/Logs/FreeDive/Pilot"
        latest = max((p for p in root.glob("*.jsonl") if not p.is_symlink()), key=lambda p: p.stat().st_mtime_ns)
        with latest.open() as stream:
            print("\n".join(report(stream)))
    except (OSError, ValueError, RuntimeError):
        raise SystemExit("Pilot log missing or incomplete. No report generated.") from None


if __name__ == "__main__":
    main()
