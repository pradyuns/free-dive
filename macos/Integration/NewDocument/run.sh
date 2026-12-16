#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -warnings-as-errors -DFD_LIVE_FIXTURES \
    ../../Sources/SpokenActions/{NewDocument,TrialCleanup}.swift Checks.swift -o "$tmp/check"
if [[ "${1:-}" == --benchmark ]]; then
    "$tmp/check" --benchmark
    exit
fi
# Compile against dictionary-only bundles with no executable or real app ID.
for app in Notes TextEdit; do
    bundle="$tmp/Synthetic$app.app"
    mkdir -p "$bundle/Contents/Resources"
    plist="$bundle/Contents/Info.plist"
    plutil -create xml1 "$plist"
    plutil -insert CFBundleIdentifier -string "test.synthetic.$app" "$plist"
    plutil -insert CFBundlePackageType -string "APPL" "$plist"
    plutil -insert CFBundleName -string "Synthetic$app" "$plist"
    plutil -insert NSAppleScriptEnabled -bool YES "$plist"
    if [[ "$app" == Notes ]]; then
        cp /System/Applications/Notes.app/Contents/Resources/Notes.sdef "$bundle/Contents/Resources/"
        plutil -insert OSAScriptingDefinition -string Notes.sdef "$plist"
    else
        cp /System/Applications/TextEdit.app/Contents/Resources/TextEdit.script* "$bundle/Contents/Resources/"
    fi
    "$tmp/check" "$app" "$bundle" > "$tmp/$app.applescript"
    osacompile -o "$tmp/$app.scpt" "$tmp/$app.applescript"
    if [[ "$app" == Notes ]]; then
        "$tmp/check" "$app" "$bundle" --trial > "$tmp/cleanup.applescript"
        osacompile -o "$tmp/cleanup.scpt" "$tmp/cleanup.applescript"
    fi
done
"$tmp/check"
