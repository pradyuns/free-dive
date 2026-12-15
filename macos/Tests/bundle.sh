#!/bin/bash
# Packaging tests run without a signing certificate or privacy grants.
set -euo pipefail
cd "$(dirname "$0")/../.."
export FREE_DIVE_SIGNING_IDENTITY=0000000000000000000000000000000000000000
if scripts/build-mac-app.sh debug; then
    echo "Missing identity must never fall back to ad hoc signing" >&2
    exit 1
fi
for mode in debug release; do
    app=$(scripts/build-mac-app.sh "$mode" --ad-hoc)
    [[ "$app" == "$PWD/macos/.build/package-test/FreeDive.app" ]]
    info="$app/Contents/Info.plist"
    plutil -lint "$info"
    [[ $(plutil -extract CFBundleIdentifier raw "$info") == org.freedive.FreeDive ]]
    [[ $(plutil -extract CFBundleExecutable raw "$info") == FreeDiveMacHost ]]
    plutil -extract NSMicrophoneUsageDescription raw "$info" >/dev/null
    codesign --verify --strict --verbose=2 "$app"
    codesign -d -vv "$app" 2>&1 | grep '^Identifier=org\.freedive\.FreeDive$'
    codesign -d --entitlements - --xml "$app" 2>/dev/null |
        python3 -c 'import plistlib, sys
assert plistlib.loads(sys.stdin.buffer.read()) == {"com.apple.security.device.audio-input": True}'
    "$app/Contents/MacOS/FreeDiveMacHost" --smoke-check
done
