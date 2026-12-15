"""CHA-10 offline checks: the candidate adapter on the real host wire in mock mode, and
the split report. No keys, network, microphone or biometric prompt."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile

bench, scorer, adapter = sys.argv[1:]
kind = lambda e: e["event"]["type"]

with tempfile.TemporaryDirectory() as tmp:
    # Mock replies are left arrows only, so no form commitment and no Touch ID prompt can occur.
    trace = pathlib.Path(tmp) / "mock.adapter.jsonl"
    env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")}
    env.update(FD_M0_PROVIDER="mock", FD_M0_TRACE=str(trace))
    raw = subprocess.run([bench, "--session", "--adapter", adapter], env=env,
                         capture_output=True, text=True, timeout=120).stdout
    host = [json.loads(line) for line in raw.splitlines()]
    runs = {e["run_id"] for e in host}
    assert len(runs) == 6 and not any(kind(e) == "approval_requested" for e in host), host
    for run in runs:
        validated = [e for e in host if e["run_id"] == run and kind(e) == "tool_validated"]
        assert validated and validated[0]["event"]["action"] == "shortcut", run
    assert any(kind(e) == "dispatched" and e["task"] == "2048" for e in host)
    side = [json.loads(line) for line in trace.read_text().splitlines()]
    assert {e["run_id"] for e in side} == runs and {e["task"] for e in side} == {"m0:mock"}
    observed = sum(kind(e) == "observed" for e in host)
    assert sum(kind(e) == "usage" and e["event"]["call"] == "complete" for e in side) == observed
    # The batch's trace file is never reused.
    again = subprocess.run([adapter], env=env, input="", capture_output=True, text=True)
    assert again.returncode == 1 and again.stdout == ""

stub = [json.loads(line) for line in subprocess.check_output([bench, "--session"], text=True).splitlines()]

def suite(seed):
    ids = {}
    return [dict(e, seed=seed, task=e["task"][5:],
                 run_id=ids.setdefault(e["run_id"], f"{seed:016x}{len(ids):016x}")) for e in stub]

def usage(rows, cost=1000, label="m0:anthropic/claude-haiku-5-5+stt:openai/whisper-large-v3-turbo@groq"):
    return [{"run_id": r, "seed": 0, "task": label, "step": 0, "attempt": 0, "frame_id": 1, "t_ns": 1,
             "event": {"type": "usage", "call": "complete", "input_tokens": 1, "output_tokens": 1,
                       "cache_write_tokens": 0, "cache_read_tokens": 0, "cost_micro_usd": cost}}
            for r in sorted({e["run_id"] for e in rows})]

def report(rows, side, *args):
    with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
        f.write("".join(json.dumps(e) + "\n" for e in side))
        f.flush()
        args = [a if a != "USAGE" else f.name for a in args]
        return subprocess.run([scorer, *args], input="".join(json.dumps(e) + "\n" for e in rows),
                              text=True, capture_output=True)

held = suite(48271) + suite(60917)
ok = report(held, usage(held), "--split", "held-out", "--usage", "USAGE")
assert ok.returncode == 0, ok
for part in ("split=held-out suites=2 provider=m0:anthropic/claude-haiku-5-5", "trials=12 passed=12",
             "first_try_trials=12 prep_prompts=0 final_prompts=8 interference=0 verified_steps=36",
             "frame_age n=36", "cost_micro_usd=12000 per_trial=1000 calls=12", "first_try_successes=36"):
    assert part in ok.stdout, (part, ok.stdout)

refused = [
    report(suite(48271) + suite(11001), usage(suite(48271) + suite(11001)), "--split", "held-out", "--usage", "USAGE"),
    report(suite(11001), usage(suite(11001)), "--split", "held-out", "--usage", "USAGE"),
    report(held, usage(held), "--split", "dev", "--usage", "USAGE"),
    report(held, usage(held, label="m0:mock"), "--split", "held-out", "--usage", "USAGE"),
    report(held, usage(held)[1:], "--split", "held-out", "--usage", "USAGE"),
    report(held, usage(held) + usage(suite(73406)), "--split", "held-out", "--usage", "USAGE"),
    report([dict(e, seed=48271) for e in stub], usage(stub), "--split", "held-out", "--usage", "USAGE"),
    report(held, usage(held), "--split", "held-out"),
    report(held, usage(held)),
]
for result in refused:
    assert result.returncode == 1 and "median=" not in result.stdout, result

unknown = report(held, usage(held)[:-1] + usage(held, cost=None)[-1:], "--split", "held-out", "--usage", "USAGE")
assert unknown.returncode == 0 and "cost=unknown (1 of 12 calls)" in unknown.stdout, unknown
assert "cost_micro_usd" not in unknown.stdout

dev = suite(11001)
assert report(dev, usage(dev), "--split", "dev", "--usage", "USAGE").returncode == 0
print(ok.stdout)
