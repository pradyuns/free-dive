#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
sources=${LISTENING_SOURCES:-macos/Sources/FreeDiveMacCore}
bridge=macos/Integration/ListeningBridge
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=$(rustc -vV | sed -n 's/^host: //p')
arch=${target%%-*}
flags=(-swift-version 6 -warnings-as-errors -package-name FreeDiveMac -target "${arch/aarch64/arm64}-apple-macosx14.0")
# The full core module imports the CGPoint Equatable conformance elsewhere.
echo 'import CoreGraphics' > "$tmp/Geometry.swift"
swiftc "${flags[@]}" "$tmp/Geometry.swift" -emit-module -emit-library -static -module-name FreeDiveMacCore \
    -emit-module-path "$tmp/FreeDiveMacCore.swiftmodule" "$sources"/Listening*.swift \
    -o "$tmp/libFreeDiveMacCore.a"
cargo build --offline --locked -p fd-core --target "$target"
swiftc "${flags[@]}" -D BRIDGE_CHECKS -I "$tmp" -import-objc-header crates/fd-core/include/fd_core.h \
    "$bridge/MockListeningSink.swift" "$bridge/Checks.swift" "$tmp/libFreeDiveMacCore.a" \
    "${CARGO_TARGET_DIR:-target}/$target/debug/libfd_core.a" -o "$tmp/check"
"$tmp/check"
