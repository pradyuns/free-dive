"""Run the offscreen parity prerequisite, then validate paired partial-label trials."""
from collections import Counter, defaultdict
import json
import math
import subprocess
import sys


def require(ok):
    if not ok:
        raise ValueError("invalid partial routing trace")


def controls():
    common = ("labels", "glyphs", "duplicate", "round", "moved", "hidden", "disabled",
              "relabeled", "replay", "changed", "peer")
    for kind in ("button", "icon"):
        extra = ("help", "tooltip", "missing", "correlated", "both", "labeled") if kind == "icon" else ()
        for case in common + extra:
            for arm in ("veto", "scoped"):
                outcome = "abstained"
                if case == "both" or (case == "glyphs" and kind == "button") or (arm == "veto" and case == "correlated"):
                    outcome = "wrong"
                if case == "missing" or (arm == "veto" and case in ("peer", "labeled")):
                    outcome = "verified"
                yield f"{arm}_{case}_{kind}", outcome


def validate(rows):
    rows = iter(rows)
    runs = set()
    samples = defaultdict(list)
    walls = Counter()
    for task, outcome in controls():
        row = next(rows)
        run = row["run_id"]
        require(run not in runs and row["task"] == task and row["seed"] == 42)
        runs.add(run)
        if outcome != "abstained":
            require(row["event"]["type"] == "dispatched")
            row = next(rows)
            require(row["run_id"] == run and row["task"] == task and row["seed"] == 42)
        require(row["event"] == {"type": outcome, "hits": int(outcome == "verified")})

    for seed in range(42, 72):
        for missing in (4, 9, 14):
            reference = []
            for scoped in (seed % 2 == 0, seed % 2 != 0):
                key = ("scoped_" if scoped else "veto_") + str(missing)
                previous = 0
                schedule = []
                for step in range(10):
                    dispatch, result = next(rows), next(rows)
                    event = result["event"]
                    start = event["start_ns"]
                    if not step:
                        run = dispatch["run_id"]
                        first = start
                        require(run not in runs)
                        runs.add(run)
                        require(first <= event["layout_start_ns"] < event["layout_end_ns"] <= dispatch["t_ns"])
                        samples[key, "layout"].append(event["layout_end_ns"] - event["layout_start_ns"])
                    for row in (dispatch, result):
                        require(row["task"] == key and row["run_id"] == run and row["seed"] == seed)
                        require(row["step"] == step and row["frame_id"] == step + 1 and row["attempt"] == 0)
                    require(dispatch["event"]["type"] == "dispatched" and event["type"] == "verified")
                    require(previous < start < dispatch["t_ns"] <= result["t_ns"])
                    absent = event["absent"]
                    require(isinstance(absent, bool))
                    schedule.append(absent)
                    route = ("scoped" if absent or step % 2 else "ax") if scoped else ("fallback" if absent else "ax")
                    require(event["route"] == route)
                    if route == "ax":
                        require("render_start_ns" not in event and "render_end_ns" not in event)
                    else:
                        require(event.get("layout_end_ns", start) <= event["render_start_ns"]
                                < event["render_end_ns"] <= dispatch["t_ns"])
                    previous = result["t_ns"]
                    for group in ("later" if step else "first", "missing" if absent else "present", route):
                        samples[key, group].append(previous - start)
                require(not reference or reference == schedule)
                reference = schedule
                end = next(rows)
                require(end["task"] == key and end["seed"] == seed and end["run_id"] == run)
                require(end["event"] == {"type": "batch", "start_ns": first} and end["t_ns"] >= previous)
                walls[key] += end["t_ns"] - first
    require(next(rows, None) is None)
    return samples, walls


def check_mutations(rows):
    first = next(row for row in rows if "layout_start_ns" in row["event"])
    batch = next(row for row in rows if row["event"]["type"] == "batch")
    late = first["event"]["layout_start_ns"] + 1
    draw = next(row for row in rows if row["event"].get("route") == "scoped")
    for targets, fields in [
        ((first,), {"start_ns": late}),
        ((batch,), {"start_ns": late}),
        ((first, batch), {"start_ns": late}),
        ((draw,), {"render_end_ns": draw["t_ns"] + 1}),
        ((draw,), {"route": "ax"}),
    ]:
        mutated = [dict(row, event=dict(row["event"], **fields))
                   if any(row is target for target in targets) else row for row in rows]
        try:
            validate(mutated)
        except ValueError:
            continue
        raise AssertionError("accepted invalid routing or timing")


def report(rows):
    samples, walls = validate(rows)
    check_mutations(rows)
    counts = Counter((row["task"], row["event"]["type"]) for row in rows)
    for arm in ("veto", "scoped"):
        outcomes = Counter(row["event"]["type"] for row in rows
                           if row["task"].startswith(arm) and not row["task"][-1].isdigit()
                           and row["event"]["type"] != "dispatched")
        print(arm, "controls", dict(outcomes))
    for missing in (4, 9, 14):
        for arm in ("veto", "scoped"):
            key = f"{arm}_{missing}"
            seconds = walls[key] / 1e9
            verified = counts[key, "verified"]
            print(f"{key} verified={verified}/300 wrong={counts[key, 'wrong']} "
                  f"abstained={counts[key, 'abstained']} wall_s={seconds:.4f} "
                  f"verified_per_s={verified/seconds:.2f}")
            for group in ("layout", "first", "later", "missing", "present", "ax", "fallback", "scoped"):
                values = sorted(samples[key, group])
                n = len(values)
                if n:
                    print(f"  {group} n={n} p50_ms={values[math.ceil(.5*n)-1]/1e6:.3f} "
                          f"p95_ms={values[math.ceil(.95*n)-1]/1e6:.3f}")
        print(f"  scoped/veto rate={walls[f'veto_{missing}']/walls[f'scoped_{missing}']:.3f}x")


if __name__ == "__main__":
    binary, = sys.argv[1:]
    subprocess.run([binary, "--offscreen-partial-parity"], stdout=subprocess.DEVNULL, check=True)
    run = subprocess.run([binary, "--offscreen-partial"], stdout=subprocess.PIPE, text=True)
    rows = [json.loads(line) for line in run.stdout.splitlines()]
    if run.returncode:
        print("Incomplete run", Counter((row["task"], row["event"]["type"]) for row in rows), file=sys.stderr)
        run.check_returncode()
    report(rows)
