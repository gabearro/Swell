#!/bin/bash
# Archive a finished release and test the copy customers will extract.
set -euo pipefail
cd "$(dirname "$0")/.."
output=$(cd "${CPS_TORRENT_OUTPUT_DIR:-out}" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
archive="Swell-macOS-$(uname -m).zip"
ditto -c -k --keepParent "$output/Swell.app" "$work/$archive"
ditto -x -k "$work/$archive" "$work/unpacked"
app="$work/unpacked/Swell.app"
bash tests/gui/check_bundle.sh "$app" --portable
bash tests/gui/run_swift_tests.sh --quit-store "$app"
mv "$work/$archive" "$output/$archive"
cd "$output"
shasum -a 256 "$archive" >"$archive.sha256"
shasum -a 256 -c "$archive.sha256"
