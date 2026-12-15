"""Offline only. Run with native release FreeDiveBench and m0_adapter paths."""
import json
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile

TASKS = ("grounding", "2048", "mail", "chat", "order", "deletion")
METRICS = {"base_ns", "candidate_ns", "base_bytes", "candidate_bytes"}


def require(condition):
    if not condition:
        raise ValueError("invalid or incomplete fixture evidence")


def validate(rows, seed):
    require(len(rows) == len(TASKS) * 5)
    for n, row in enumerate(rows):
        index, iteration = divmod(n, 5)
        require(set(row) == METRICS | {"seed", "task", "iteration", "candidate_first"})
        require(type(row["seed"]) is int and row["seed"] == seed and row["task"] == TASKS[index])
        require(type(row["iteration"]) is int and row["iteration"] == iteration)
        require(row["candidate_first"] is bool((seed + index + iteration) % 2))
        require(all(type(row[k]) is int and row[k] > 0 for k in METRICS))
        for k in ("base_bytes", "candidate_bytes"):
            require(row[k] == rows[index * 5][k])


def check_rejections(batch):
    for malformed in (batch[:-1], [batch[1], *batch[1:]],
                      *([dict(batch[0], **change), *batch[1:]] for change in (
                          {"base_ns": True}, {"candidate_ns": 0}, {"candidate_first": 0},
                          {"base_bytes": 1}, {"seed": 43}, {"extra": 1}))):
        try:
            validate(malformed, 42)
        except ValueError:
            continue
        raise ValueError("accepted malformed fixture evidence")


def check_wire(bench, flag):
    peer = Path(__file__).resolve().with_name("png_wire.py")
    with tempfile.TemporaryDirectory() as tmp:
        trace = Path(tmp) / "filters.jsonl"
        host = subprocess.check_output([bench, "--session", flag, peer], text=True, timeout=60,
                                       env={"FD_M0_PROVIDER": "mock", "PNG_WIRE_TRACE": str(trace)})
        frames = list(map(json.loads, trace.read_text().splitlines()))
    observed = [r for r in map(json.loads, host.splitlines()) if r["event"]["type"] == "observed"]
    require(tuple(dict.fromkeys(r["task"] for r in observed)) == TASKS)
    require([(run, frame) for run, frame, _ in frames] == [(r["run_id"], r["frame_id"]) for r in observed])
    for row, (_, frame, types) in zip(observed, frames):
        if (types == [0]) != (flag == "--mock-png"):
            raise ValueError(f"{flag} {row['task']} frame {frame} unexpected PNG row filters {types}")


def mock(bench, adapter, flag):
    with tempfile.TemporaryDirectory() as tmp:
        trace = Path(tmp) / "mock.jsonl"
        host = subprocess.check_output([bench, "--session", flag, adapter], text=True, timeout=60,
                                       env={"FD_M0_PROVIDER": "mock", "FD_M0_TRACE": str(trace)})
        events = list(map(json.loads, host.splitlines()))
        side = list(map(json.loads, trace.read_text().splitlines()))
    observed, validated, completed = [], [], []
    runs = {}
    for row in events:
        task, run, event = row["task"], row["run_id"], row["event"]
        require(runs.setdefault(task, run) == run and row["seed"] == 42)
        key = (run, row["frame_id"])
        if event["type"] == "observed":
            observed.append(key)
        elif event["type"] == "tool_validated":
            require(event["action"] == "shortcut")
            validated.append(key)
        elif event["type"] == "dispatched":
            require(task == "2048")
        require(not event["type"].startswith("approval"))
    require(tuple(runs) == TASKS and len(set(runs.values())) == len(TASKS))
    require(any(row["event"]["type"] == "dispatched" for row in events))
    for row in side:
        require(row["task"] == "m0:mock")
        if row["event"]["type"] == "usage":
            require(row["event"]["call"] == "complete")
            completed.append((row["run_id"], row["frame_id"]))
    require(set(runs.values()) == {run for run, _ in observed})
    require(len(set(observed)) == len(observed) and observed == validated == completed)
    return [(r["task"], r["frame_id"], r["event"]) for r in events]


def summarize(label, rows):
    base = [r["base_ns"] / 1e6 for r in rows]
    fast = [r["candidate_ns"] / 1e6 for r in rows]
    delta = [a - b for a, b in zip(base, fast)]
    size = sum(r["candidate_bytes"] for r in rows) / sum(r["base_bytes"] for r in rows)
    print(f"{label:12} {median(base):.3f} -> {median(fast):.3f} ms, paired saving {median(delta):.3f} ms, "
          f"wins {sum(d > 0 for d in delta)}/{len(rows)}, bytes {size:.2%} of baseline")


def main(bench, adapter):
    for flag in ("--adapter", "--mock-png"):
        check_wire(bench, flag)
    print("Wire filters distinguish both encoders on every frame")
    rows = []
    for seed in range(42, 50):
        raw = subprocess.check_output([bench, "--session", "--png-check", "--seed", str(seed)],
                                      env={}, text=True, timeout=60)
        batch = list(map(json.loads, raw.splitlines()))
        validate(batch, seed)
        if seed == 42:
            check_rejections(batch)
        rows.extend(batch)
    require(mock(bench, adapter, "--adapter") == mock(bench, adapter, "--mock-png"))
    print("Both mock sessions matched across all six tasks")
    for label, group in (("first pair", rows[::30]), ("later", [r for i, r in enumerate(rows) if i % 30])):
        summarize(label, group)
        for first in (False, True):
            summarize("  candidate first" if first else "  AppKit first",
                      [r for r in group if r["candidate_first"] == first])
    for task in TASKS:
        summarize(task, [r for r in rows if r["task"] == task])


if __name__ == "__main__":
    main(*(str(Path(arg).resolve()) for arg in sys.argv[1:]))
