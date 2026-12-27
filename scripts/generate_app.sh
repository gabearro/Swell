#!/bin/bash
# Called from the project root by the bundle builder and Swift test harness.
# Keep both on the same DSL compiler, including in adjacent source checkouts.
set -euo pipefail
work=${1:?pass the build directory}
out=${2:?pass a fresh project directory}
shift 2
gui=${GUI_CLI:-}
if [[ -z "$gui" ]]; then
  if [[ -f ../cps-native-gui/src/cps/gui/cli.nim || -f nimble.paths ]]; then
    gui="$work/gui"
    nim c -d:release --parallelBuild:2 --out:"$gui" --nimcache:"$work/generator" scripts/generate_gui.nim
  else
    gui=gui
  fi
fi
"$gui" generate examples/gui/torrent/app.gui --out "$out" "$@"
# The generator derives the bundle ID from the app name. Keep Xcode builds
# in the same defaults domain as existing installations and packaged builds.
project="$out/Swell/Swell.xcodeproj/project.pbxproj"
version=$(bash scripts/swell_version.sh)
sed -e 's/PRODUCT_BUNDLE_IDENTIFIER = "dev\.cps\.swell";/PRODUCT_BUNDLE_IDENTIFIER = "dev.cps.cpstorrent";/' \
  -e "s/MARKETING_VERSION = [0-9.]*;/MARKETING_VERSION = $version;/" \
  "$project" > "$project.tmp"
mv "$project.tmp" "$project"
if [[ $(grep -Fc "MARKETING_VERSION = $version;" "$project") -ne 2 ]]; then
  echo "Expected the Swell release version in Debug and Release." >&2
  exit 1
fi
if [[ $(grep -Fc 'PRODUCT_BUNDLE_IDENTIFIER = "dev.cps.cpstorrent";' "$project") -ne 2 ]]; then
  echo "Expected the original bundle identifier in Debug and Release." >&2
  exit 1
fi
swift="$out/Swell/App/Generated"
# Match the standalone builder’s document handlers, privacy declarations
# and Finder Services when the generated project is built by Xcode.
/usr/libexec/PlistBuddy -c 'Merge examples/gui/torrent/assets/OpenHandlers.plist' "$swift/AppIcon.plist"
if ! grep -q 'previewResultEvents' "$swift/GUIRuntime.generated.swift" ||
   ! grep -q 'connectionRepliesEvents' "$swift/GUIRuntime.generated.swift"; then
  echo "This generator lacks multiple binary message channels. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
if ! grep -q 'store.fieldChanges.changed_pieceMapData' "$swift/GUI.generated.swift"; then
  echo "This generator lacks field observation. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
if ! grep -Fq '.commands { TorrentMenuCommands(store: store) }' "$swift/GUI.generated.swift"; then
  echo "This generator lacks scene commands. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
if ! grep -Fq 'sender.hide(nil)' "$swift/GUI.generated.swift"; then
  echo "This generator lacks scene.hideOnQuit. Rebuild GUI_CLI from the matching cps-native-gui checkout." >&2
  exit 1
fi
# The runtime can wait for disk and network work after entering a nested
# termination loop. Tell native clients as soon as dispatch has stopped.
runtime="$swift/GUIRuntime.generated.swift"
if [[ $(grep -Ec '^[[:space:]]*isShuttingDown = true$' "$runtime") -ne 1 ]]; then
  echo "Expected a single GUI runtime shutdown transition." >&2
  exit 1
fi
if ! grep -Fq 'SwellStoreLifetime.close(store)' "$runtime"; then
  sed -i '' '/^[[:space:]]*isShuttingDown = true$/a\
    if let store { SwellStoreLifetime.close(store) }
' "$runtime"
fi
# Opt into compact row updates only after installing the matching decoder.
SWELL_GUI_SWIFT="$swift" nim e --hints:off scripts/generate_rows.nims
SWELL_GUI_SWIFT="$swift" nim e --hints:off scripts/generate_inputs.nims
