#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-debug}
if [[ "$mode" != debug && "$mode" != release ]] || [[ $# -gt 2 || ( $# -eq 2 && "$2" != --ad-hoc ) ]]; then
    echo "Usage: scripts/build-mac-app.sh [debug|release] [--ad-hoc]" >&2
    exit 2
fi
if [[ "${2:-}" == --ad-hoc ]]; then
    signer=-
    out="$PWD/macos/.build/package-test"
else
    signer=$(scripts/setup-dev-cert.sh --resolve)
    out="$PWD/macos/.build/signed"
fi

build=(swift build --package-path macos -c "$mode")
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then
    build=(arch -arm64 "${build[@]}" --scratch-path macos/.build/arm-native)
fi
"${build[@]}" --product FreeDiveMacHost >&2
bin=$("${build[@]}" --show-bin-path)

mkdir -p "$out"
stage=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/FreeDive.app"
mkdir -p "$app/Contents/MacOS"
install -m 644 macos/App/Info.plist "$app/Contents/Info.plist"
install -m 755 "$bin/FreeDiveMacHost" "$app/Contents/MacOS/FreeDiveMacHost"
codesign --force --sign "$signer" --timestamp=none --options runtime \
    --entitlements macos/App/FreeDive.entitlements "$app" >&2
codesign --verify --strict --verbose=2 "$app" >&2

# Keep the previous build in place until the replacement verifies.
dest="$out/FreeDive.app"
if [[ -e "$dest" ]]; then mv "$dest" "$stage/previous.app"; fi
if ! mv "$app" "$dest"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest"; fi
    exit 1
fi
printf '%s\n' "$dest"
