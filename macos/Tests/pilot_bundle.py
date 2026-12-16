"""Check a packaged pilot without starting an interactive session or using live inputs."""
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def output(*args):
    return subprocess.check_output(args, text=True).strip()


app = Path(sys.argv[1]).resolve()
contents = app / "Contents"
bin_dir = contents / "MacOS"
main = bin_dir / "FreeDiveLocal"
helper = bin_dir / "spoken_intent"
plist = contents / "Info.plist"
seal = contents / "_CodeSignature"
expected = {contents, plist, bin_dir, main, helper, seal, seal / "CodeResources"}
if set(app.rglob("*")) != expected or any(path.is_symlink() for path in expected):
    sys.exit("Unexpected bundle layout")

subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True, timeout=30)

info = plistlib.loads(plist.read_bytes())
for key, value in {
    "CFBundleExecutable": main.name,
    "CFBundleIdentifier": "app.freedive.localpilot",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "0.1.0",
    "CFBundleVersion": "1",
    "FreeDiveRevision": output("git", "rev-parse", "HEAD"),
    "LSMinimumSystemVersion": "14.0",
}.items():
    if info.get(key) != value:
        sys.exit(f"Incorrect {key}")
for key in ("NSMicrophoneUsageDescription", "NSAppleEventsUsageDescription"):
    if not info.get(key, "").strip():
        sys.exit(f"Missing {key}")

arm = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.optional.arm64"],
                     capture_output=True, text=True).stdout.strip() == "1"
for binary in (main, helper):
    if output("/usr/bin/lipo", "-archs", binary) != ("arm64" if arm else "x86_64"):
        sys.exit(f"Wrong architecture for {binary.name}")
    commands = output("/usr/bin/vtool", "-show-build", binary)
    if not re.search(r"(?m)^\s*minos\s+14\.0(?:\.0)?$", commands):
        sys.exit(f"Wrong deployment target for {binary.name}")

# Exercise the embedded helper both explicitly and via Bundle.main lookup.
subprocess.run([main, "transcript", helper], check=True, timeout=60)
subprocess.run([main, "pilot-window-check"], check=True, timeout=30)
subprocess.run([main, "pilot-offline-check"], check=True, timeout=90)
