#!/bin/bash
# Pin a public certificate fingerprint. The key stays in the user's Keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
pin=macos/.build/dev-signing-identity
case "${1:-}" in
    --list) exec /usr/bin/security find-identity -v -p codesigning ;;
    --resolve)
        fingerprint=${FREE_DIVE_SIGNING_IDENTITY:-}
        if [[ -z "$fingerprint" && -f "$pin" ]]; then fingerprint=$(cat "$pin"); fi
        ;;
    *) fingerprint=${1:-} ;;
esac
if ! [[ "$fingerprint" =~ ^[a-fA-F0-9]{40}$ ]]; then
    echo "Select a certificate with scripts/setup-dev-cert.sh SHA1. See macos/SIGNING.md." >&2
    exit 2
fi
fingerprint=$(printf '%s' "$fingerprint" | tr 'a-f' 'A-F')
if ! /usr/bin/security find-identity -v -p codesigning |
      awk -v wanted="$fingerprint" '$2 == wanted {found=1} END {exit !found}'; then
    echo "The selected signing identity is unavailable. Check scripts/setup-dev-cert.sh --list." >&2
    exit 1
fi
if [[ "$1" == --resolve ]]; then
    printf '%s\n' "$fingerprint"
else
    mkdir -p macos/.build
    printf '%s\n' "$fingerprint" > "$pin"
    echo "Selected a local signing identity for this checkout."
fi
