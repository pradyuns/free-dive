#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macosx14.0" \
    Sources/SpokenActions/QuickShortcut*.swift Integration/QuickShortcut/Checks.swift -o "$tmp/check"
"$tmp/check"
