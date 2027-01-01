#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bash scripts/generate_app.sh "$work" "$work"
# Use a fresh project so the generator picks up changes to the custom Swift files.
cp "$work"/Swell/App/Generated/*.swift "$work"
sed -i '' '/^#Preview {$/,/^}$/d; /^@main$/d' "$work/GUI.generated.swift"
if [[ ${1:-} == --peer-store || ${1:-} == --download-store || ${1:-} == --transport-store ||
      ${1:-} == --seeding-store || ${1:-} == --quit-store || ${1:-} == --queue-store || ${1:-} == --playback-store ]]; then
  # Use the bridge from the release under test, with a separate HOME per run.
  mode=$1
  bridge=${2:?Pass the path to the app bundle}
  shift 2
  export GUI_BRIDGE_DYLIB="$(cd "$bridge/Contents/Frameworks" && pwd)/libgui_bridge_latest.dylib"
  test -f "$GUI_BRIDGE_DYLIB"
  if [[ $mode == --seeding-store || $mode == --quit-store || $mode == --queue-store || $mode == --playback-store ]]; then
    test_name=${mode#--}
    test_name=${test_name%-store}
    xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
      -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift "tests/gui/loopback_${test_name}_store.swift" -o "$work/$test_name-store"
    "${PYTHON:-python3}" "tests/gui/loopback_${test_name}.py" "$work/$test_name-store" "$@"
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
  if [[ $1 == --benchmark ]]; then
    nim c -r -d:release --nimcache:"${CPS_CI_NIMCACHE:-$work}/rowbench" --parallelBuild:2 \
      --threads:on --mm:atomicArc --out:"$work/rows" tests/gui/bridge_row_fixtures.nim "$work"
  fi
  xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift "benchmarks/$bench.swift" -o "$work/$bench"
  "$work/$bench" "$work"
  exit
fi
nim c --nimcache:"${CPS_CI_NIMCACHE:-$work}/nimcache" --parallelBuild:2 --threads:on --mm:atomicArc --app:lib -d:sessionDir="$work/session" --out:"$work/test.dylib" tests/gui/bridge_row_fixtures.nim
# Exercise the exact patch transaction and request encoding in the generated
# runtime. No test hooks are exposed in a normal build.
cat >> "$work/GUIRuntime.generated.swift" <<'SWIFT'

extension GUIRuntime {
    func deliverFixture(_ data: Data) { applyBridgeStatePatch(data) }
    func pollFixture(_ snapshot: GUIState) -> Data {
        makeBridgePayload(actionTag: guiActionTag(.poll), state: snapshot)
    }
}
SWIFT
xcrun swiftc -swift-version 6 -parse-as-library -whole-module-optimization \
  -target "$(uname -m)-apple-macosx14.0" "$work"/*.swift \
  tests/gui/test_torrent_{library,menus,activity,composer,drives,playback,sources,connections,inspector,file_table}.swift \
  tests/gui/test_torrent_{activity_archive,backup,collections,discovery,edits,inputs,native,profiles,rows,seeding}.swift -o "$work/tests"
"$work/tests" "$work/test.dylib"
