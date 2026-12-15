"""Measure ten process-local scripted interruptions per signal."""
import statistics
import subprocess
import sys

samples = {"takeover": [], "escape": []}
for _ in range(10):
    output = subprocess.check_output([sys.argv[1], "--input-live"], text=True)
    seen = set()
    for line in output.splitlines():
        if not line.startswith("scripted "):
            continue
        _, signal, metric, value = line.split()
        assert metric == "receiptToLastPostNS" and signal not in seen
        seen.add(signal)
        samples[signal].append(int(value))
    assert seen == set(samples)

# With ten observations the nearest-rank 95th percentile is the maximum.
for signal, values in samples.items():
    print(f"{signal} N={len(values)} median={statistics.median(values)/1000:.3f} µs "
          f"p95={max(values)/1000:.3f} µs")
