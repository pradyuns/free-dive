"""Run and validate the entire opt-in fixture comparison before reporting either arm."""
import json
import math
import subprocess
import sys


def require(condition):
    if not condition:
        raise ValueError("invalid offscreen target trace")


def summarize(binary):
    output = subprocess.check_output([binary, "--offscreen-targets"], text=True)
    rows = iter(map(json.loads, output.splitlines()))
    control = next(rows)
    require(control["task"] == "controls" and control["event"]["type"] == "rejections_verified")
    runs = {control["run_id"]}
    samples = {"ax": [], "render_ax": []}
    validation = dict.fromkeys(samples, 0)
    wall = dict.fromkeys(samples, 0)
    for seed in range(42, 72):
        for arm in (("ax", "render_ax") if seed % 2 else ("render_ax", "ax")):
            batch = []
            previous_end = 0
            for step in range(10):
                dispatch, verified = next(rows), next(rows)
                if step == 0:
                    run = dispatch["run_id"]
                    require(run not in runs)
                    runs.add(run)
                for row in (dispatch, verified):
                    require(row["task"] == arm and row["seed"] == seed and row["run_id"] == run)
                    require(row["step"] == step and row["frame_id"] == step + 1 and row["attempt"] == 0)
                require(dispatch["event"]["type"] == "dispatched" and verified["event"]["type"] == "verified")
                event = verified["event"]
                elapsed = event["elapsed_ns"]
                start = event["start_ns"]
                require(previous_end < start < dispatch["t_ns"] <= verified["t_ns"])
                if arm == "render_ax":
                    require(start <= event["render_start_ns"] <= event["render_end_ns"] <= dispatch["t_ns"])
                else:
                    require("render_start_ns" not in event and "render_end_ns" not in event)
                require(elapsed == verified["t_ns"] - start)
                previous_end = verified["t_ns"]
                batch.append(elapsed)
            end = next(rows)
            require(end["run_id"] == run and end["event"]["type"] == "batch")
            overhead = end["event"]["validation_ns"]
            require(overhead > 0 if arm == "render_ax" else overhead == 0)
            require(end["event"]["wall_ns"] >= sum(batch) + overhead)
            validation[arm] += overhead
            wall[arm] += end["event"]["wall_ns"]
            samples[arm].extend(batch)
    require(next(rows, None) is None)

    for arm, values in samples.items():
        seconds = wall[arm] / 1e9
        print(f"{arm} verified={len(values)}/300 "
              f"pixel_validation_s={validation[arm]/1e9:.6f} "
              f"wall_s={seconds:.6f} verified_per_s={len(values)/seconds:.2f}")
        for name, group in (("first", values[::10]), ("later", [v for i, v in enumerate(values) if i % 10])):
            group.sort()
            n = len(group)
            print(f"  {name} n={n} p50_ms={group[math.ceil(n*.50)-1]/1e6:.3f} "
                  f"p95_ms={group[math.ceil(n*.95)-1]/1e6:.3f}")


if __name__ == "__main__":
    summarize(sys.argv[1])
