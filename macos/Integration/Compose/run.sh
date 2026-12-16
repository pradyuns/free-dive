#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -warnings-as-errors ../../Sources/SpokenActions/Compose*.swift Checks.swift -o "$tmp/check"
"$tmp/check"
swiftc -swift-version 6 -warnings-as-errors ../../Sources/SpokenActions/ComposeDraft.swift RecipientChecks.swift -o "$tmp/recipient-check"
"$tmp/recipient-check"
