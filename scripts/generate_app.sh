#!/bin/bash
# Called from the project root by the bundle builder and Swift test harness.
# Keep both on the same DSL compiler, including in adjacent source checkouts.
set -euo pipefail
work=${1:?pass the build directory}
out=${2:?pass a fresh project directory}
shift 2
gui=${GUI_CLI:-}
if [[ -z "$gui" ]]; then
  src=../cps-native-gui/src
  if [[ ! -f "$src/cps/gui/cli.nim" ]]; then
    src=$(nimble path cps_native_gui 2>/dev/null | head -n 1 || true)
    if [[ -f "$src/src/cps/gui/cli.nim" ]]; then src="$src/src"; fi
  fi
  if [[ -f "$src/cps/gui/cli.nim" ]]; then
    gui="$work/gui"
    nim c -d:release --parallelBuild:2 --out:"$gui" --nimcache:"$work/generator" "$src/cps/gui/cli.nim"
  else
    gui=gui
  fi
fi
"$gui" generate examples/gui/torrent/app.gui --out "$out" "$@"
if ! grep -q 'previewResultEvents' "$out/CpsTorrent/App/Generated/GUIRuntime.generated.swift" ||
   ! grep -q 'connectionRepliesEvents' "$out/CpsTorrent/App/Generated/GUIRuntime.generated.swift"; then
  echo "This generator lacks multiple binary message channels. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
if ! grep -q 'store.fieldChanges.changed_pieceMapData' "$out/CpsTorrent/App/Generated/GUI.generated.swift"; then
  echo "This generator lacks field observation. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
