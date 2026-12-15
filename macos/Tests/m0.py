"""CHA-10 offline checks: the candidate adapter on the real host wire in mock mode, and
the split report. No keys, network, microphone or biometric prompt."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile

bench, scorer, adapter = map(os.path.abspath, sys.argv[1:])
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

def report(rows, side, *args, stops=None):
    with tempfile.TemporaryDirectory() as tmp:
        trace = pathlib.Path(tmp) / "adapter.jsonl"
        trace.write_text("".join(json.dumps(e) + "\n" for e in side))
        if stops is not None:
            pathlib.Path(f"{trace}.stops.jsonl").write_text("".join(json.dumps(e) + "\n" for e in stops))
        args = [a if a != "USAGE" else str(trace) for a in args]
        return subprocess.run([scorer, *args], input="".join(json.dumps(e) + "\n" for e in rows),
                              text=True, capture_output=True)

HO = ("--split", "held-out-text", "--usage", "USAGE")
full = [e for seed in (48271, 60917, 73406, 81655, 95032) for e in suite(seed)]
ok = report(full, usage(full), *HO)
assert ok.returncode == 0, ok
for part in ("split=held-out-text suites=5 provider=m0:anthropic/claude-haiku-5-5",
             "trials=30 run=30 passed=30 missing_seeds=none",
             "first_try_trials=30 first_try_steps=90/90 prep_prompts=0 final_prompts=20 interference=0 "
             "invalid_dispatches=0 unapproved_effects=0 verified_steps=90",
             "frame_age n=90", "cost_micro_usd=30000 per_trial=1000 calls=30", "first_try_successes=90"):
    assert part in ok.stdout, (part, ok.stdout)
# A left-out batch stays in the denominators.
held = suite(48271) + suite(60917)
some = report(held, usage(held), *HO)
assert some.returncode == 1 and "trials=30 run=12 passed=12 missing_seeds=73406,81655,95032" in some.stdout, some
assert "first_try_steps=36/90" in some.stdout, some.stdout

# The host ends a batch at the first silent step. The suite is still scored, unrun tasks as failures.
def cut(rows, last):
    keep = []
    for e in rows:
        keep.append(e)
        if e["task"] == last and kind(e) == "observed":
            return keep + [dict(e, event={"type": "step_failed", "reason": "safety_blocked"})]
crashed = suite(48271) + cut(suite(60917), "mail")
partial = report(crashed, usage(crashed), *HO)
assert partial.returncode == 1 and "trials=30 run=9 passed=8" in partial.stdout, partial
assert "first_try_steps=24/90" in partial.stdout and "median=" in partial.stdout, partial.stdout

# Classifying an adapter block must leave the score and spend unchanged.
def without_blocks(result):
    return [line for line in result.stdout.splitlines() if not line.startswith("adapter_blocks ")]

side = usage(crashed)
block = dict(side[-1], frame_id=2, t_ns=2, event={"type": "step_failed", "reason": "safety_blocked"})
stop = dict(run_id=block["run_id"], frame_id=block["frame_id"], t_ns=block["t_ns"], reason="budget_reached")
for stops, classified in (([stop], 1), ([dict(stop, frame_id=3)], 0), (None, 0)):
    result = report(crashed, side + [block], *HO, stops=stops)
    expected = (f"adapter_blocks unknown_cost=0 budget_reached={classified} invalid_png=0 "
                f"invalid_scale=0 other=0 unclassified={1 - classified}")
    assert result.returncode == partial.returncode and expected in result.stdout.splitlines(), result
    assert without_blocks(result) == without_blocks(partial), result

# Gate counts cover failed trials too.
denied = [dict(e, event={"type": "approval_resolved", "approved": False})
          if kind(e) == "approval_resolved" and e["task"] == "mail" and e["seed"] == 60917 else e for e in held]
gate = report(denied, usage(denied), *HO)
assert gate.returncode == 1 and "invalid_dispatches=1" in gate.stdout, gate.stdout

spoken = suite(48271) + suite(27118)
refused = [
    report(suite(48271) + suite(11001), usage(suite(48271) + suite(11001)), *HO),
    report(spoken, usage(spoken), *HO),
    report(suite(11001), usage(suite(11001)), *HO),
    report(held, usage(held), "--split", "dev-text", "--usage", "USAGE"),
    report(held, usage(held, label="m0:mock"), *HO),
    report(held, usage(held)[1:], *HO),
    report(held, usage(held) + usage(suite(73406)), *HO),
    report([dict(e, seed=48271) for e in stub], usage(stub), *HO),
    *(report(rows, usage(rows), *HO) for rows in (
        suite(48271) + [e for e in suite(60917) if e["task"] in ("grounding", "2048", "mail")],
        suite(48271) + [e for e in suite(60917) if e["task"] != "2048"])),
    report(held, usage(held), "--split", "held-out-text"),
    report(held, usage(held)),
]
for result in refused:
    assert result.returncode == 1 and "median=" not in result.stdout, result

unknown = report(full, usage(full)[:-1] + usage(full, cost=None)[-1:], *HO)
assert unknown.returncode == 0 and "cost=unknown (1 of 30 calls)" in unknown.stdout, unknown
assert "cost_micro_usd" not in unknown.stdout

dev = [e for seed in (11001, 11002, 11003, 11004, 11005) for e in suite(seed)]
assert report(dev, usage(dev), "--split", "dev-text", "--usage", "USAGE").returncode == 0
print(ok.stdout)
