#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
flags=(-swift-version 6 -warnings-as-errors -package-name FreeDiveMac)
case "$1" in
    check) flags+=(-D SPEECH_PACKET_CHECKS); program=Checks ;;
    trial) flags+=(-O); program=Trial ;;
    *) exit 64 ;;
esac
swiftc "${flags[@]}" -emit-library -static -emit-module -module-name FreeDiveMacCore \
  -emit-module-path "$tmp/FreeDiveMacCore.swiftmodule" Sources/FreeDiveMacCore/LocalSpeech.swift -o "$tmp/libFreeDiveMacCore.a"
swiftc "${flags[@]}" -parse-as-library -I "$tmp" "Integration/PacedSpeech/$program.swift" "$tmp/libFreeDiveMacCore.a" -o "$tmp/run"
if [ "$program" = Checks ]; then
    "$tmp/run"
else
    cp "$tmp/run" "$2/trial"
fi
