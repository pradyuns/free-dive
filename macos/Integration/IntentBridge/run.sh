#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
clang -Wall -Wextra -Werror Helper.c -o "$tmp/helper"
swiftc -swift-version 6 -warnings-as-errors ../../Sources/SpokenActions/IntentBridge.swift Checks.swift PilotChecks.swift -o "$tmp/check"
"$tmp/check" "$tmp" "$@"
