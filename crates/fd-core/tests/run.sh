#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
target=$(rustc -vV | sed -n 's/^host: //p')
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cargo build --locked -p fd-core --target "$target"
arch=${target%%-*}
swiftc -target "${arch/aarch64/arm64}-apple-macosx14.0" -import-objc-header crates/fd-core/include/fd_core.h \
    crates/fd-core/tests/roundtrip.swift "${CARGO_TARGET_DIR:-target}/$target/debug/libfd_core.a" \
    -o "$tmp/contract"
"$tmp/contract"
