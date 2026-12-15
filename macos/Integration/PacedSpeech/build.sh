#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
tmp=$1
flags=(-swift-version 6 -warnings-as-errors -package-name FreeDiveMac -O)
swiftc "${flags[@]}" -emit-library -static -emit-module -module-name FreeDiveMacCore \
  -emit-module-path "$tmp/FreeDiveMacCore.swiftmodule" Sources/FreeDiveMacCore/LocalSpeech.swift -o "$tmp/libFreeDiveMacCore.a"
swiftc "${flags[@]}" -parse-as-library -I "$tmp" Integration/PacedSpeech/Trial.swift "$tmp/libFreeDiveMacCore.a" -o "$tmp/trial"
