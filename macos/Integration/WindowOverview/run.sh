#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
fixture=macos/Integration/WindowOverview
core=macos/Sources/FreeDiveMacCore
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

swiftc -swift-version 6 -warnings-as-errors -package-name FreeDiveMac \
    "$core/WindowCaptureGate.swift" "$core/CaptureRaster.swift" "$fixture/Producer.swift" -o "$tmp/producer"
cargo build --offline --locked -p fd-protocol --target-dir "$tmp/target"
deps="$tmp/target/debug/deps"
json=("$deps"/libserde_json-*.rlib)
rustc --edition=2024 -D warnings -L "dependency=$deps" \
    --extern fd_protocol="$tmp/target/debug/libfd_protocol.rlib" --extern serde_json="${json[0]}" \
    "$fixture/reader.rs" -o "$tmp/reader"
"$tmp/producer" | "$tmp/reader"
