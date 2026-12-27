#!/bin/bash
# Build the native app with the macOS Command Line Tools, without opening Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

app="$work/Swell.app"
bridge="$app/Contents/Frameworks/libgui_bridge_latest.dylib"
bridge_flags=(-d:release)
case ${CPS_WEBTORRENT:-1} in
  1) bridge_flags+=(-d:cpsWebRtc -d:cpsWebTorrent) ;;
  0) ;;
  *) echo "CPS_WEBTORRENT must be 0 or 1" >&2; exit 1 ;;
esac
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp examples/gui/torrent/assets/AppIcon.icns "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/LICENSE.txt"
if [[ -n ${CPS_OPENSSL_STATIC_DIR:-} ]]; then
  export MACOSX_DEPLOYMENT_TARGET=14.0
  cp "$CPS_OPENSSL_STATIC_DIR/LICENSE.txt" "$app/Contents/Resources/OpenSSL-LICENSE.txt"
fi
bash scripts/generate_app.sh "$work" "$work/generated" --configuration Release
swift="$work/generated/Swell/App/Generated"
# The standalone compiler doesn't have Xcode's SwiftUI preview plug-in.
sed -i '' '/^#Preview {$/,/^}$/d' "$swift/GUI.generated.swift"
triple="$(uname -m)-apple-macosx14.0"
flags=(-target "$triple" -module-name Swell)
# App Intents need Swift's constant metadata as well as a linked executable.
# The standalone Command Line Tools may lack Xcode's extraction tool.
intents=0
if xcrun --find appintentsmetadataprocessor >/dev/null 2>&1 && xcrun xcodebuild -version >/dev/null 2>&1; then
  intents=1
  echo '["AppIntent", "AppEnum", "AppShortcutsProvider"]' > "$work/intent-protocols.json"
  # Swift 6.3 and 6.4 both accept the file option. The list alias requires 6.4.
  flags+=(-Xfrontend -const-gather-protocols-file -Xfrontend "$work/intent-protocols.json"
          -emit-const-values-path "$work/Swell.swiftconstvalues")
else
  echo "Xcode's metadata processor is unavailable. This build omits Shortcuts integration." >&2
fi
if [[ -n ${SWELL_SPARKLE_DIR:-} ]]; then
  # A local source build must never silently replace itself with a preview.
  [[ ${GITHUB_RUN_NUMBER:-} =~ ^[1-9][0-9]*$ && ${GITHUB_SHA:-} =~ ^[0-9a-f]{40}$ ]] || {
    echo "Sparkle requires a release build number and commit." >&2
    exit 1
  }
  ditto "$SWELL_SPARKLE_DIR/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
  cp "$SWELL_SPARKLE_DIR/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
  flags+=(-F "$SWELL_SPARKLE_DIR" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
fi
xcrun swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
  "${flags[@]}" -o "$app/Contents/MacOS/Swell" "$swift"/*.swift
if [[ $intents == 1 ]]; then
  bash scripts/extract_app_intents.sh "$swift" "$work" "$app" "$triple"
fi
nim c "${bridge_flags[@]}" --parallelBuild:2 --threads:on --mm:atomicArc --app:lib \
  --passL:-Wl,-install_name,@rpath/libgui_bridge_latest.dylib \
  --nimcache:"${CPS_CI_NIMCACHE:-$work}/bridge" --out:"$bridge" examples/gui/torrent/bridge.nim

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key><string>Swell</string>
  <key>CFBundleExecutable</key><string>Swell</string>
  <key>CFBundleIdentifier</key><string>dev.cps.cpstorrent</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundleName</key><string>Swell</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -insert CFBundleShortVersionString -string "$(bash scripts/swell_version.sh)" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Merge examples/gui/torrent/assets/OpenHandlers.plist' "$app/Contents/Info.plist"
if [[ -n ${GITHUB_RUN_NUMBER:-} ]]; then
  plutil -replace CFBundleVersion -string "$GITHUB_RUN_NUMBER" "$app/Contents/Info.plist"
  plutil -insert CPSBuildCommit -string "$GITHUB_SHA" "$app/Contents/Info.plist"
fi
if [[ -n ${SWELL_SPARKLE_DIR:-} ]]; then
  plist="$app/Contents/Info.plist"
  plutil -insert SUFeedURL -string https://github.com/gabearro/Swell/releases/download/preview/appcast.xml "$plist"
  plutil -insert SUPublicEDKey -string "$(cat scripts/sparkle_public_key.txt)" "$plist"
  for option in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier \
                SUEnableAutomaticChecks SUAutomaticallyUpdate; do
    plutil -insert "$option" -bool YES "$plist"
  done
  plutil -insert SUEnableSystemProfiling -bool NO "$plist"
  # Ad hoc app signatures do not establish developer identity. Do not fall
  # back to unsigned feeds or a replacement update key after a timeout.
  plutil -insert SUSignedFeedFailureExpirationInterval -integer 0 "$plist"
fi
# Use a persistent developer identity for both binaries when configured.
# The default ad hoc build works with just Command Line Tools.
identity=${CPS_SIGN_IDENTITY:--}
codesign --force --sign "$identity" "$bridge"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
output=${CPS_TORRENT_OUTPUT_DIR:-out}
mkdir -p "$output"
output=$(cd "$output" && pwd)
destination="$output/Swell.app"
# A running copy can still have the Swift executable and its Nim bridge
# mapped. Stage both under the same parent and publish the bundle at once.
stage=$(mktemp -d "$output/.Swell.XXXXXXXX")
trap 'rm -rf "$stage" "$work"' EXIT
staged="$stage/Swell.app"
ditto "$app" "$staged"
touch "$staged"
codesign --verify --deep --strict "$staged"
mode=create
if [[ -L "$destination" ]]; then
  echo "Refusing to replace a symlink at $destination" >&2
  exit 1
elif [[ -e "$destination" ]]; then
  if [[ ! -d "$destination" || $(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist") != dev.cps.cpstorrent ]]; then
    echo "Expected a Swell build at $destination" >&2
    exit 1
  fi
  mode=swap
fi
xcrun swift - "$staged" "$destination" "$mode" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
let flags = args[3] == "swap" ? RENAME_SWAP : RENAME_EXCL
if renamex_np(args[1], args[2], UInt32(flags)) != 0 {
    perror("Could not publish Swell. Choose a new CPS_TORRENT_OUTPUT_DIR on a local volume")
    exit(EXIT_FAILURE)
}
SWIFT
codesign --verify --deep --strict "$destination"
echo "Built $destination"
