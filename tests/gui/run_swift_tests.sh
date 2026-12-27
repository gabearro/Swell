#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bash scripts/generate_app.sh "$work" "$work"
# Use a fresh project so the generator picks up changes to the custom Swift files.
cp "$work"/Swell/App/Generated/*.swift "$work"
sed -i '' '/^#Preview {$/,/^}$/d; /^@main$/d' "$work/GUI.generated.swift"
if [[ ${1:-} == --peer-store || ${1:-} == --download-store || ${1:-} == --transport-store || ${1:-} == --quit-store ]]; then
  # Use the bridge from the release under test, with a separate HOME per run.
  mode=$1
  bridge=${2:?Pass the path to the app bundle}
  shift 2
  export GUI_BRIDGE_DYLIB="$(cd "$bridge/Contents/Frameworks" && pwd)/libgui_bridge_latest.dylib"
  test -f "$GUI_BRIDGE_DYLIB"
  if [[ $mode == --quit-store ]]; then
    xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
      -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/loopback_quit_store.swift -o "$work/quit-store"
    "${PYTHON:-python3}" tests/gui/loopback_quit.py "$work/quit-store" "$@"
    exit
  fi
  if [[ $mode == --transport-store ]]; then
    xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
      -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/loopback_transport_store.swift -o "$work/transport-store"
    "${PYTHON:-python3}" tests/gui/loopback_transport.py --store "$work/transport-store" "$@"
    exit
  fi
  if [[ $mode == --download-store ]]; then
    xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
      -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/loopback_download_store.swift -o "$work/download-store"
    "${PYTHON:-python3}" tests/gui/loopback_priorities.py --store "$work/download-store" "$@"
    exit
  fi
  xcrun swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/loopback_peer_store.swift -o "$work/peer-store"
  delay=(--connect-delay 3)
  for option in "$@"; do
    if [[ $option == --no-incoming ]]; then delay=(); fi
  done
  "${PYTHON:-python3}" tests/gui/loopback_holepunch.py --store "$work/peer-store" "${delay[@]}" "$@"
  "${PYTHON:-python3}" tests/gui/loopback_holepunch.py --store "$work/peer-store" --introduce-first --ipv6 "$@"
  exit
fi
if [[ ${1:-} == --benchmark || ${1:-} == --render ]]; then
  bench=library_decode
  if [[ $1 == --render ]]; then bench=sidebar_render; fi
  xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift "benchmarks/$bench.swift" -o "$work/$bench"
  "$work/$bench"
  exit
fi
nim c --nimcache:"${CPS_CI_NIMCACHE:-$work}/nimcache" --parallelBuild:2 --threads:on --mm:atomicArc --app:lib -d:sessionDir="$work/session" --out:"$work/test.dylib" examples/gui/torrent/bridge.nim
xcrun swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
  -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift tests/gui/test_torrent_{library,menus,activity,composer,drives,playback,sources,connections,inspector,file_table}.swift -o "$work/tests"
"$work/tests" "$work/test.dylib"
