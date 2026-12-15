"""Validate the complete offscreen routing run before comparing wall rates."""
from collections import Counter, defaultdict
import json
import math
import subprocess
import sys


def require(ok):
    if not ok:
        raise ValueError("invalid offscreen routing trace")


def summarize(rows):
    counts = Counter((row["task"], row["event"]["type"]) for row in rows)
    rows = iter(rows)
    runs = set()
    for kind in ("button", "icon"):
        for route in ("ax", "fallback"):
            dispatch, wrong = next(rows), next(rows)
            require(dispatch["run_id"] == wrong["run_id"] and dispatch["run_id"] not in runs)
            runs.add(dispatch["run_id"])
            require(dispatch["task"] == wrong["task"] == f"swapped_{route}_{kind}")
            require(dispatch["event"]["type"] == "dispatched" and wrong["event"]["type"] == "wrong")
    control = next(rows)
    require(control["task"] == "routing_controls" and
            control["event"] == {"type": "rejections_verified", "count": 66})
    require(control["run_id"] not in runs)
    runs.add(control["run_id"])
    samples = defaultdict(list)
    walls = Counter()
    for seed in range(42, 72):
        for missing in (0, 50, 100):
            for hybrid in (seed % 2 == 0, seed % 2 != 0):
                key = ("hybrid" if hybrid else "visual") + f"_{missing}"
                previous = 0
                for step in range(10):
                    dispatch, result = next(rows), next(rows)
                    if step == 0:
                        run = dispatch["run_id"]
                        require(run not in runs)
                        runs.add(run)
                        first = result["event"]["start_ns"]
                        require(first <= result["event"]["layout_start_ns"] < dispatch["t_ns"])
                    for row in (dispatch, result):
                        require(row["run_id"] == run and row["task"] == key and row["seed"] == seed)
                        require(row["step"] == step and row["frame_id"] == step + 1 and row["attempt"] == 0)
                    event = result["event"]
                    require(dispatch["event"]["type"] == "dispatched" and event["type"] == "verified")
                    clear = missing == 100 or (missing == 50 and (seed + step // 2 + step % 2) % 2 == 0)
                    route = ("fallback" if clear else "ax") if hybrid else "visual"
                    require(event["clear"] is clear and event["route"] == route)
                    start = event["start_ns"]
                    require(previous < start < dispatch["t_ns"] <= result["t_ns"])
                    if route == "ax":
                        require("render_start_ns" not in event and "render_end_ns" not in event)
                    else:
                        require(start <= event["render_start_ns"] <= event["render_end_ns"] <= dispatch["t_ns"])
                    previous = result["t_ns"]
                    samples[key].append((step, route, (previous - start) / 1e6))
                end = next(rows)
                require(end["run_id"] == run and end["task"] == key and end["seed"] == seed)
                require(end["event"]["type"] == "batch" and end["event"]["start_ns"] == first)
                require(end["t_ns"] >= previous)
                walls[key] += end["t_ns"] - end["event"]["start_ns"]
    require(next(rows, None) is None)

    print("66 rejections without dispatch, 4 deliberate swaps confirmed wrong clicks")
    for missing in (0, 50, 100):
        for arm in ("visual", "hybrid"):
            key = f"{arm}_{missing}"
            values = samples[key]
            seconds = walls[key] / 1e9
            print(f"{key} verified={counts[key, 'verified']}/300 "
                  f"wrong={counts[key, 'wrong']} abstained={counts[key, 'abstained']} "
                  f"wall_s={seconds:.4f} verified_per_s={len(values)/seconds:.2f}")
            for group in ("first", "later", "ax", "fallback"):
                times = sorted(ms for step, route, ms in values
                               if group in (route, "later" if step else "first"))
                if times:
                    n = len(times)
                    print(f"  {group} n={n} p50_ms={times[math.ceil(.5*n)-1]:.3f} "
                          f"p95_ms={times[math.ceil(.95*n)-1]:.3f}")
        print(f"  hybrid/visual rate={walls[f'visual_{missing}']/walls[f'hybrid_{missing}']:.3f}x")


def check_timer_mutations(rows):
    # Moving either timer past layout must invalidate an otherwise valid trace.
    first = next(row for row in rows if row["event"]["type"] == "verified")
    batch = next(row for row in rows if row["event"]["type"] == "batch")
    late = first["event"]["layout_start_ns"] + 1
    for targets in ((first,), (batch,), (first, batch)):
        mutated = [dict(row, event=dict(row["event"], start_ns=late))
                   if any(row is target for target in targets) else row for row in rows]
        try:
            summarize(mutated)
        except ValueError:
            continue
        raise AssertionError("accepted timer starting after layout")


if __name__ == "__main__":
    run = subprocess.run([sys.argv[1], "--offscreen-routing"], stdout=subprocess.PIPE, text=True)
    rows = [json.loads(line) for line in run.stdout.splitlines()]
    if run.returncode:
        print("Incomplete run", Counter((row["task"], row["event"]["type"]) for row in rows), file=sys.stderr)
        run.check_returncode()
    summarize(rows)
    check_timer_mutations(rows)
