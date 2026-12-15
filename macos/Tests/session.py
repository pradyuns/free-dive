"""Exercise the real Swift -> CHA-4 wire, including unsafe histories that look fast."""
import copy
import json
import pathlib
import tempfile
import subprocess
import sys

bench, scorer = sys.argv[1:]
def run(*args):
    raw = subprocess.check_output([bench, "--session", *args], text=True)
    for secret in ("example.test", "CANARY", "png", "cursor"):
        assert secret not in raw
    return [json.loads(line) for line in raw.splitlines()]

def score(rows, success):
    result = subprocess.run([scorer], input="".join(json.dumps(r)+"\n" for r in rows),
                            text=True, capture_output=True)
    assert result.returncode == (0 if success else 1), (result, rows[-1])
    if not success:
        assert "passed=0" in result.stdout and "median=" not in result.stdout, result.stdout
    return result.stdout

rows = run()
assert len({e["run_id"] for e in rows}) == 6
assert {e["task"] for e in rows} == {"stub_" + t for t in ("grounding", "2048", "mail", "chat", "order", "deletion")}
report = score(rows, True)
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
for mode in ("cancel", "timeout"):
    refused = [e for e in run("--simulate", mode) if e["task"] == "stub_mail"]
    assert refused[-2]["event"] == {"type":"approval_resolved","approved":False}
    assert kind(refused[-1]) == "step_failed"
    score(refused, False)
    wait = refused[-2]["t_ns"] - refused[-3]["t_ns"]
    assert (wait > 9_000_000_000) == (mode == "timeout")

# A two-second operator delay must not affect any successful milestone.
def normalized_wait(wait):
    result = copy.deepcopy(mail)
    for index, row in enumerate(result):
        row["t_ns"] = index * 1_000_000
        if row["step"] == 2 and kind(row) in ("approval_resolved", "dispatched", "effect_observed"):
            row["t_ns"] += wait
    return score(result, True)

short, long = normalized_wait(0), normalized_wait(2_000_000_000)
assert "human_wait=2001.0ms" in long
assert short.split("first action", 1)[1] == long.split("first action", 1)[1]

# Exercise the private pipe with a real executable. A stale token or extra
# action must stop the session before another click or any approval.
with tempfile.TemporaryDirectory() as tmp:
    adapter = pathlib.Path(tmp).resolve() / "probe"
    for invalid in ("stale", "extra", "retry"):
        marker = pathlib.Path(tmp) / invalid
        adapter.write_text("""#!/usr/bin/env python3
import json,sys
first = json.loads(sys.stdin.readline())
assert first['png'].startswith('iVBOR') and first['instruction'] == 'Click Isle'
assert 'audio' not in first and 'expected' not in first and 'targets' not in first
reply = dict(token=first['token'], action='click', x=462, y=211)
if %r == 'retry':
    print(json.dumps(dict(reply, x=0, y=0)), flush=True)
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
        assert events[-2]["frame_id"] == (3 if invalid == "retry" else 2)
print(report)
