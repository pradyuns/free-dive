#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
flags=(-swift-version 6 -warnings-as-errors -package-name FreeDiveMac)
swiftc "${flags[@]}" -emit-library -static -emit-module -module-name FreeDiveMacCore \
  -emit-module-path "$tmp/FreeDiveMacCore.swiftmodule" Sources/FreeDiveMacCore/LocalSpeech*.swift -o "$tmp/libFreeDiveMacCore.a"
swiftc "${flags[@]}" -parse-as-library -I "$tmp" Integration/PacedSpeech/Checks.swift "$tmp/libFreeDiveMacCore.a" -o "$tmp/check"
"$tmp/check"
