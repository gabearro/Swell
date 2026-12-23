#!/bin/bash
# Compile only the generated Swift UI and a synthetic loopback fixture.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/cps-remote.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
bash scripts/generate_app.sh "$work" "$work"
cp "$work"/CpsTorrent/App/Generated/*.swift "$work"
cp tests/gui/test_torrent_remote{,_web}.swift "$work"
sed -i '' '/^#Preview {$/,/^}$/d; /^@main$/d' "$work/GUI.generated.swift"
xcrun swiftc -j 1 -module-cache-path "${SWIFT_MODULECACHE_PATH:-$work/modules}" -swift-version 6 -parse-as-library -whole-module-optimization \
  -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift -o "$work/tests"
"$work/tests" "$@"
