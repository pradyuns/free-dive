"""Check only aggregate results. No image or AX payload belongs on stdout."""
import json
import subprocess
import sys

binary = sys.argv[1]
mode = sys.argv[2] if len(sys.argv) > 2 else "--capture-check"
seeds = (42, 7) if mode == "--capture-live" else (42, 7, 0, 1, 3, 99, 12345, 2**64 - 1)
for seed in seeds:
    output = subprocess.check_output([binary, mode, "--seed", str(seed)], text=True)
    assert "CANARY" not in output and "example.test" not in output
    report = json.loads(output)
    assert report["seed"] == str(seed)
    assert report["source"] == ("ScreenCaptureKit" if mode == "--capture-live" else "AppKit")
    assert report["captureNS"] > 0 and report["preparationNS"] > 0
    assert report["scale"] > 0
    if mode == "--capture-check":
        assert report["scale"] == 2 and report["overviewWidth"] == 1024
    assert report["maskedPreparationNS"] > 0
    assert set(report["verified"]) == {
        "vault", "moved", "protectedTab", "secureFocus", "stale", "uncertain", "negativeOrigin"
    }
    assert set(report["paths"]) == {"overview", "crop", "ax"}
    for name, row in report["paths"].items():
        assert row["buttons"] == row["icons"] == 9
        assert row["elapsedNS"] > 0
        assert row["misses"] == 0, (seed, name, row["misses"])
    print(output.strip())
