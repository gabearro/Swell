#!/bin/bash
# Only the protected master publish job needs the EdDSA private key.
set +x
set -euo pipefail
key=${SWELL_SPARKLE_PRIVATE_KEY:?A preview signing key is required}
unset SWELL_SPARKLE_PRIVATE_KEY
scripts=$(cd "$(dirname "$0")" && pwd)
directory=$(cd "${1:?Pass the directory containing the tested artifact}" && pwd)
archive=Swell-macOS-arm64.zip
base=https://github.com/gabearro/Swell/releases
signer="${SWELL_SPARKLE_DIR:?Fetch the pinned Sparkle release first}/bin/generate_appcast"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Give Sparkle one exact archive, with no existing appcast or other inputs.
cp "$directory/$archive" "$work/"
test "$(cd "$work" && shasum -a 256 "$archive")" = "$(cat "$directory/$archive.sha256")"
printf '%s\n' "$key" | "$signer" --ed-key-file - --maximum-deltas 0 \
  --download-url-prefix "$base/download/preview/" --link "$base/tag/preview" "$work"
unset key
xcrun swift "$scripts/verify_preview.swift" "$work" "$scripts/sparkle_public_key.txt" "$GITHUB_RUN_NUMBER"
cmp "$work/$archive" "$directory/$archive"
cp "$work/appcast.xml" "$directory/appcast.xml"
