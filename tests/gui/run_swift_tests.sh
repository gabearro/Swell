#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bash scripts/generate_app.sh "$work" "$work"
# Use a fresh project so the generator picks up changes to the custom Swift files.
cp "$work"/CpsTorrent/App/Generated/*.swift "$work"
sed -i '' '/^#Preview {$/,/^}$/d; /^@main$/d' "$work/GUI.generated.swift"
if [[ ${1:-} == --benchmark || ${1:-} == --render ]]; then
  bench=library_decode
  if [[ $1 == --render ]]; then bench=sidebar_render; fi
  xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift "benchmarks/$bench.swift" -o "$work/$bench"
  "$work/$bench"
  exit
fi
nim c --nimcache:"$work/nimcache" --parallelBuild:2 --threads:on --mm:atomicArc --app:lib -d:sessionDir="$work/session" --out:"$work/test.dylib" examples/gui/torrent/bridge.nim
xcrun swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
  -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/test_torrent_{library,activity,composer,drives,playback,sources,connections,inspector}.swift -o "$work/tests"
"$work/tests" "$work/test.dylib"
