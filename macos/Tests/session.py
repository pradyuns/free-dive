"""Exercise the real Swift -> CHA-4 wire, including unsafe histories that look fast."""
import copy
import json
import os
import pathlib
import tempfile
import subprocess
import sys
import time

bench, scorer = sys.argv[1:]
def run(*args):
    raw = subprocess.check_output([bench, "--session", *args], text=True)
    for secret in ("example.test", "CANARY", "png", "cursor"):
        assert secret not in raw
    return [json.loads(line) for line in raw.splitlines()]

def suite_score(rows, success, invalid_suite=False):
    result = subprocess.run([scorer], input="".join(json.dumps(r)+"\n" for r in rows),
                            text=True, capture_output=True)
    assert result.returncode == (0 if success else 1), (result, rows[-1])
    if invalid_suite:
        assert "median=" not in result.stdout
    elif not success:
        assert "passed=5" in result.stdout and "first action effect_observed n=5 " in result.stdout, result.stdout
    return result.stdout

rows = run()
assert len({e["run_id"] for e in rows}) == 6
assert {e["task"] for e in rows} == {"stub_" + t for t in ("grounding", "2048", "mail", "chat", "order", "deletion")}
suite_score([e for e in rows if e["task"] in ("stub_grounding", "stub_2048", "stub_mail")], False, True)
suite_score([dict(e, task="mail") if e["task"] == "stub_mail" else e for e in rows], False, True)
suite_score([dict(e, task="stub_mail") if e["task"] == "stub_chat" else e for e in rows], False, True)
suite_score([dict(e, task=e["task"][5:]) for e in rows], True)
report = suite_score(rows, True)

def score(trial, success):
    rest = [e for e in rows if e["task"] != trial[0]["task"]]
    return suite_score(rest + trial, success)

assert "passed=6" in report and "first_try_successes=18" in report and "prompts=4" in report
mail = [e for e in rows if e["task"] == "stub_mail"]
board = [e for e in rows if e["task"] == "stub_2048"]
def kind(e):
    return e["event"]["type"]

for event in ("approval_requested", "approval_resolved", "dispatched"):
    score([e for e in mail if not (e["step"] == 2 and kind(e) == event)], False)
step = [e for e in mail if e["step"] == 2]
def retry(events):
    return [dict(e, attempt=1, frame_id=e["frame_id"]+1, t_ns=e["t_ns"]+1_000_000_000) for e in events]
wrong = dict(step[-1], event={"type":"step_failed", "reason":"content_mismatch"})
score(mail[:-1]+[wrong]+retry(step), False)
score(mail+retry(step), False)
score(mail[:-1]+[step[-2], step[-1]], False)
score([dict(e, frame_id=1) for e in board], False)
score(board[:-1], False)
denied = [dict(e, event={"type":"approval_resolved","approved":False})
          if kind(e) == "approval_resolved" else e for e in mail]
score(denied + retry(step), False)
# A harmless pre-dispatch retry retains its elapsed time.
prefix = [e for e in step if kind(e) in ("observed", "tool_validated")]
failed = dict(prefix[-1], event={"type":"step_failed","reason":"target_miss"})
assert "retries=1" in score(mail[:-len(step)] + prefix + [failed] + retry(step), True)
score(mail[:-len(step)] + prefix + [failed] + retry(prefix + [failed]) +
      [dict(e, attempt=2, frame_id=e["frame_id"]+2, t_ns=e["t_ns"]+2_000_000_000) for e in step], False)
for mode in ("cancel", "timeout"):
    refused = [e for e in run("--simulate", mode) if e["task"] == "stub_mail"]
    assert refused[-2]["event"] == {"type":"approval_resolved","approved":False}
    assert kind(refused[-1]) == "step_failed"
    score(refused, False)
    wait = refused[-2]["t_ns"] - refused[-3]["t_ns"]
    assert (wait > 9_000_000_000) == (mode == "timeout")

# A two-second operator delay must not affect any successful milestone.
def normalized_wait(wait):
    result = copy.deepcopy(rows)
    for index, row in enumerate(result):
        row["t_ns"] = index * 1_000_000
        if row["task"] == "stub_mail" and row["step"] == 2 and kind(row) in ("approval_resolved", "dispatched", "effect_observed"):
            row["t_ns"] += wait
    return suite_score(result, True)

short, long = normalized_wait(0), normalized_wait(2_000_000_000)
assert "human_wait=2004.0ms" in long
assert short.split("first action", 1)[1] == long.split("first action", 1)[1]

# Exercise the private pipe with a real executable. A stale token or extra
# action must stop the session before another click or any approval.
with tempfile.TemporaryDirectory() as tmp:
    adapter = pathlib.Path(tmp).resolve() / "probe"
    for invalid in ("stale", "extra", "retry", "caption"):
        marker = pathlib.Path(tmp) / invalid
        adapter.write_text("""#!/usr/bin/env python3
import json,sys
first = json.loads(sys.stdin.readline())
assert first['png'].startswith('iVBOR') and first['instruction'] == 'Click Isle'
assert 'audio' not in first and 'expected' not in first and 'targets' not in first
reply = dict(token=first['token'], action='click', x=462, y=211)
case = %r
if case in ('retry', 'caption'):
    x, y = (95, 472) if case == 'caption' else (0, 0)
    print(json.dumps(dict(reply, x=x, y=y)), flush=True)
    fresh = json.loads(sys.stdin.readline())
    assert fresh['state_id'] == first['state_id'] and fresh['frame_id'] > first['frame_id']
    reply['token'] = fresh['token']
print(json.dumps(reply), flush=True)
second = json.loads(sys.stdin.readline())
assert second['state_id'] != first['state_id'] and second['instruction'] == 'Click Bolt'
assert second['cursor']['x'] == 462 and second['frame_id'] > first['frame_id']
open(%r, 'w').close()
if %r == 'extra':
    reply.update(token=second['token'], x=244, y=468, actions=['send'])
print(json.dumps(reply), flush=True)
""" % (invalid, str(marker), invalid))
        adapter.chmod(0o700)
        result = subprocess.run([bench, "--session", "--adapter", str(adapter)],
                                capture_output=True, text=True, timeout=25)
        assert result.returncode == 1 and marker.exists(), result
        events = [json.loads(line) for line in result.stdout.splitlines()]
        assert [kind(e) for e in events].count("effect_observed") == 1, events
        assert kind(events[-1]) == "step_failed" and events[-1]["step"] == 1
        assert sum(kind(e) == "dispatched" for e in events) == 1
        assert events[-2]["frame_id"] == (3 if invalid in ("retry", "caption") else 2)
    # Reset and a form field are controls. Neither may earn a retry.
    adapter.write_text("""#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    frame = json.loads(line)
    x, y = (750, 44) if frame["task"] == "grounding" else (120, 212)
    print(json.dumps(dict(token=frame["token"], action="click", x=x, y=y)), flush=True)
""")
    events = run("--adapter", str(adapter))
    assert all(e["attempt"] == 0 for e in events)
    assert not any(kind(e) in ("dispatched", "approval_requested") for e in events)
    assert sum(kind(e) == "step_failed" for e in events) == 6
    # Seed 42 requests Isle in the top-right slot. Hit the top-left button.
    adapter.write_text(adapter.read_text().replace("(750, 44)", "(135, 219)"))
    wrong_click = [e for e in run("--adapter", str(adapter)) if e["task"] == "grounding"]
    assert kind(wrong_click[-2]) == "dispatched"
    assert wrong_click[-1]["event"] == {"type": "step_failed", "reason": "content_mismatch"}
    assert wrong_click[-1]["attempt"] == 0

# Use a request larger than the socket buffer even when the PNG encoder changes.
with tempfile.TemporaryDirectory() as tmp:
    tests = pathlib.Path(__file__).resolve().parent
    source = tests.parent / "Sources" / "FreeDiveBench"
    probe = pathlib.Path(tmp) / "candidate"
    subprocess.run(["swiftc", source / "Candidate.swift", source / "Fixture.swift",
                    tests / "CandidateProbe.swift", "-o", probe], check=True)
    adapter = pathlib.Path(tmp).resolve() / "peer"
    for mode in ("slow", "broken", "stalled"):
        adapter.write_text("""#!/usr/bin/env python3
import json, sys, time
mode = %r
if mode == "stalled":
    time.sleep(35)
elif mode == "slow":
    time.sleep(0.2)
    frame = json.loads(sys.stdin.readline())
    assert frame["png"] == "A" * (4 * 1024 * 1024)
    print(json.dumps(dict(token=frame["token"], action="arrow", direction="left")), flush=True)
""" % mode)
        adapter.chmod(0o700)
        result = subprocess.check_output([probe, adapter], text=True, timeout=30).strip()
        if mode == "slow":
            assert result == "reply", result
        elif mode == "broken":
            assert float(result) < 10, result
        else:
            assert 14 <= float(result) < 20, result

# The final reply can reach the host before the adapter flushes its trace.
# Left arrows exercise all six fixtures without requesting approval.
with tempfile.TemporaryDirectory() as tmp:
    adapter = pathlib.Path(tmp).resolve() / "shutdown"
    for stuck in (False, True):
        adapter.write_text("""#!/usr/bin/env python3
import json, os, pathlib, signal, sys, time
root = pathlib.Path(__file__).parent
stuck = %r
if stuck:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
(root / "pid").write_text(str(os.getpid()))
for line in sys.stdin:
    frame = json.loads(line)
    print(json.dumps(dict(token=frame["token"], action="arrow", direction="left")), flush=True)
if stuck:
    (root / "eof").write_text(str(time.clock_gettime(time.CLOCK_MONOTONIC)))
    time.sleep(35)
time.sleep(0.1)
(root / "complete").write_text(frame["run_id"])
""" % stuck)
        adapter.chmod(0o700)
        raw = subprocess.check_output([bench, "--session", "--adapter", str(adapter)],
                                      text=True, timeout=60)
        if stuck:
            # Bound teardown alone, independent of fixture rendering on slow CI.
            # On macOS Python 3.9, time.monotonic() has a process-specific origin.
            # Read CLOCK_MONOTONIC directly in both processes to share an origin.
            finished = time.clock_gettime(time.CLOCK_MONOTONIC)
            elapsed = finished - float((adapter.parent / "eof").read_text())
            assert 0 <= elapsed < 5, elapsed
        events = [json.loads(line) for line in raw.splitlines()]
        assert events[-1]["task"] == "deletion"
        if not stuck:
            assert (adapter.parent / "complete").read_text() == events[-1]["run_id"]
        pid = int((adapter.parent / "pid").read_text())
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError(f"adapter {pid} survived host exit")

print(report)
