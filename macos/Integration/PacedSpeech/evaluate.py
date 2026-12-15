"""Local synthetic speech only. Run with an installed en-US dictation model and both voices."""
import argparse
import contextlib
import math
from pathlib import Path
import statistics
import struct
import subprocess
import tempfile
import wave

HERE = Path(__file__).resolve().parent
CASES = (HERE / "commands.txt").read_text().splitlines()
MODES = ("silence", "release")


def synthesize(work):
    for i, case in enumerate(CASES):
        voice, text = case.split(" ", 1)
        if voice == "Eddy":
            voice = "Eddy (English (US))"
        subprocess.run(["say", "-v", voice, "-o", "source.wav",
                        "--data-format=LEI16@16000", text], cwd=work, check=True)
        with wave.open(str(work / "source.wav")) as f:
            if (f.getframerate(), f.getnchannels(), f.getsampwidth()) != (16000, 1, 2):
                raise ValueError("expected mono 16 kHz Int16")
            data = f.readframes(f.getnframes())
        last = max(j for j, (v,) in enumerate(struct.iter_unpack("<h", data)) if abs(v) > 330)
        (work / f"{i}.pcm").write_bytes(bytes(6400) + data[:2 * (last + 1)])


def sequence(modes=MODES):
    return [(i, mode) for i in range(len(CASES)) for mode in modes[::(-1)**i]]


def score(lines, modes=MODES):
    baseline, candidate = modes
    if not lines or lines[0] != "cancelled 0" or len(lines) != 1 + len(sequence(modes)):
        raise ValueError("missing cancellation or incomplete run")
    labels = set("Atlas Beacon Cove Drift Echo Foam Gale Harbor Isle Star Heart Moon Flag Bell Bolt Cloud Leaf Bookmark".split())
    expected = {}
    # Only these rows are positive commands. The runner never receives the answer key.
    for i, case in enumerate(CASES):
        words = case.split()[1:]
        if len(words) == 2 and words[0] == "Click" and words[1] in labels:
            expected[i] = words[1]
    times = {mode: {} for mode in modes}
    errors = {mode: [] for mode in modes}
    totals = {mode: 0 for mode in modes}
    for (i, mode), line in zip(sequence(modes), lines[1:]):
        index, arm, wait, decode, elapsed, hit = line.split("\t")
        wait, decode, elapsed = int(wait), int(decode), int(elapsed)
        if (int(index), arm) != (i, mode) or wait < {"silence": 1000, "release": 140, "flush": 0}[mode] or (
                decode < 0 or elapsed < wait + decode):
            raise ValueError(f"invalid timing or order at {i} {mode}")
        if elapsed > 5000:
            print("Slow post-speech result (ms)", i, mode, elapsed)
        totals[mode] += elapsed
        if hit == "-":
            continue
        if hit == expected.get(i):
            times[mode][i] = elapsed
        else:
            errors[mode].append((i, hit))
    for mode in modes:
        hits = times[mode]
        wrong = errors[mode]
        false_actions = sum(i not in expected for i, _ in wrong)
        print(mode, f"correct={len(hits)}/{len(expected)} wrong={len(wrong)}",
              f"negatives withheld={len(CASES)-len(expected)-false_actions}/{len(CASES)-len(expected)}",
              f"total post-speech wait={totals[mode]} ms")
        if hits:
            ordered = sorted(hits.values())
            print("first case ms", hits.get(0), "later median ms",
                  statistics.median(t for i, t in hits.items() if i) if len(hits) > 1 else None,
                  "overall p50/p95 ms", statistics.median(ordered), ordered[math.ceil(.95*len(hits))-1])
        if wrong:
            print("Wrong synthetic actions (case, hit)", wrong)
    paired = times[baseline].keys() & times[candidate].keys()
    if paired:
        print("Paired correct cases", len(paired), "median savings ms",
              statistics.median(times[baseline][i]-times[candidate][i] for i in paired))
    return not any(errors.values()) and all(len(hits) == len(expected) for hits in times.values())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--replay", type=Path, help="score an existing TSV without running speech")
    parser.add_argument("--output", type=Path, help="write raw result rows to a new file")
    parser.add_argument("--flush", action="store_true", help="compare timed and immediate padding after release")
    args = parser.parse_args()
    modes = ("release", "flush") if args.flush else MODES
    if args.replay:
        return score(args.replay.read_text().splitlines(), modes)
    with contextlib.ExitStack() as stack:
        output = stack.enter_context(args.output.open("x+")) if args.output else subprocess.PIPE
        scratch = stack.enter_context(tempfile.TemporaryDirectory())
        work = Path(scratch)
        subprocess.run(["bash", str(HERE / "build.sh"), "trial", str(work)], check=True)
        synthesize(work)
        run = subprocess.run([str(work / "trial"), "0:cancel", "23:truncate", "0:task-cancel",
                              *(f"{i}:{m}" for i, m in sequence(modes))], cwd=work,
                             check=True, stdout=output, text=True, timeout=900)
        if args.output:
            output.seek(0)
            return score(output.read().splitlines(), modes)
        return score(run.stdout.splitlines(), modes)


if __name__ == "__main__":
    raise SystemExit(0 if main() else 1)
