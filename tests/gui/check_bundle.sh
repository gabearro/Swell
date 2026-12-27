#!/bin/bash
# Check the finished local bundle without launching a client or loading a session.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=${1:-out/Swell.app}
contents="$app/Contents"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
codesign --verify --deep --strict "$app"
plutil -lint "$contents/Info.plist"
version=$(bash scripts/swell_version.sh)
test "$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")" = "$version"
test -n "$(plutil -extract NSLocalNetworkUsageDescription raw "$contents/Info.plist")"
test -n "$(plutil -extract NSRemovableVolumesUsageDescription raw "$contents/Info.plist")"
test -n "$(plutil -extract NSDownloadsFolderUsageDescription raw "$contents/Info.plist")"
test "$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist")" = dev.cps.cpstorrent
for key in CFBundleDisplayName CFBundleName CFBundleExecutable; do
  test "$(plutil -extract "$key" raw "$contents/Info.plist")" = Swell
done
test -x "$contents/MacOS/Swell"
test -f "$contents/Frameworks/libgui_bridge_latest.dylib"
# Test the shipped bridge too. A build that skips the app's Nim configuration
# would otherwise silently fall back to the library's handshake identity.
LC_ALL=C grep -aFq "Swell/$version" "$contents/Frameworks/libgui_bridge_latest.dylib" || {
  echo "Missing Swell/$version in the BitTorrent bridge" >&2
  exit 1
}
test "$(plutil -extract CFBundleIconFile raw "$contents/Info.plist")" = AppIcon.icns
test "$(plutil -extract CFBundleDocumentTypes.0.LSHandlerRank raw "$contents/Info.plist")" = Alternate
test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLName raw "$contents/Info.plist")" = dev.cps.cpstorrent.magnet
test "$(plutil -extract CFBundleURLTypes.0.LSHandlerRank raw "$contents/Info.plist")" = Alternate
test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$contents/Info.plist")" = magnet
test "$(/usr/libexec/PlistBuddy -c 'Print :UTImportedTypeDeclarations:0:UTTypeTagSpecification:public.filename-extension:0' "$contents/Info.plist")" = torrent
messages=(swellAdd swellLocate swellInspect)
file_types=(org.bittorrent.torrent public.item public.item)
for index in 0 1 2; do
  test "$(plutil -extract "NSServices.$index.NSMessage" raw "$contents/Info.plist")" = "${messages[$index]}"
  test "$(plutil -extract "NSServices.$index.NSPortName" raw "$contents/Info.plist")" = Swell
  test "$(plutil -extract "NSServices.$index.NSRequiredContext.NSApplicationIdentifier" raw "$contents/Info.plist")" = com.apple.finder
  test "$(plutil -extract "NSServices.$index.NSSendFileTypes.0" raw "$contents/Info.plist")" = "${file_types[$index]}"
done
metadata="$contents/Resources/Metadata.appintents/extract.actionsdata"
if [[ -f $metadata ]] || { xcrun --find appintentsmetadataprocessor >/dev/null 2>&1 &&
                             xcrun xcodebuild -version >/dev/null 2>&1; }; then
  test -s "$metadata"
  for intent in SwellPauseIntent SwellResumeIntent SwellStatusIntent SwellProfileIntent SwellMagnetIntent; do
    test "$(plutil -extract "actions.$intent.identifier" raw "$metadata")" = "$intent"
  done
  shortcuts=(SwellStatusIntent SwellPauseIntent SwellResumeIntent)
  for index in 0 1 2; do
    test "$(plutil -extract "autoShortcuts.$index.actionIdentifier" raw "$metadata")" = "${shortcuts[$index]}"
    test -n "$(plutil -extract "autoShortcuts.$index.phraseTemplates.0.key" raw "$metadata")"
  done
  echo "PASS: Shortcuts actions and shortcut phrases"
fi
icon="$contents/Resources/AppIcon.icns"
cmp "$icon" examples/gui/torrent/assets/AppIcon.icns
iconutil --convert iconset -o "$work/check.iconset" "$icon"
xcrun swift tests/gui/check_app_icon.swift "$app" "$work/check.iconset"
echo "PASS: app signature, bridge, torrent and magnet handlers"
framework="$contents/Frameworks/Sparkle.framework"
sparkle_lib=@rpath/Sparkle.framework/Versions/B/Sparkle
plist="$contents/Info.plist"
if [[ -n ${SWELL_SPARKLE_DIR:-} || -d "$framework" ]]; then
  test -s "$contents/Resources/Sparkle-LICENSE.txt"
  codesign --verify --deep --strict "$framework"
  lipo "$framework/Sparkle" -verify_arch "$(uname -m)"
  otool -L "$contents/MacOS/Swell" | awk '{print $1}' | grep -Fx "$sparkle_lib" >/dev/null
  otool -l "$contents/MacOS/Swell" | grep -F 'path @executable_path/../Frameworks (offset' >/dev/null
  test "$(plutil -extract SUFeedURL raw "$plist")" = https://github.com/gabearro/Swell/releases/download/preview/appcast.xml
  test "$(plutil -extract SUPublicEDKey raw "$plist")" = "$(cat scripts/sparkle_public_key.txt)"
  test "$(plutil -extract SUSignedFeedFailureExpirationInterval raw "$plist")" = 0
  test "$(plutil -extract SUEnableSystemProfiling raw "$plist")" = false
  for option in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier \
                SUEnableAutomaticChecks SUAutomaticallyUpdate; do
    test "$(plutil -extract "$option" raw "$plist")" = true
  done
  if [[ -n ${GITHUB_RUN_NUMBER:-} ]]; then
    test "$(plutil -extract CFBundleVersion raw "$plist")" = "$GITHUB_RUN_NUMBER"
  fi
  echo "PASS: embedded Sparkle, signed feed and archive verification, automatic updates"
else
  ! plutil -extract SUFeedURL raw "$plist" >/dev/null 2>&1 || exit 1
fi
if [[ ${2:-} == --portable ]]; then
  cmp LICENSE "$contents/Resources/LICENSE.txt"
  test -s "$contents/Resources/OpenSSL-LICENSE.txt"
  for file in "$contents/MacOS/Swell" "$contents/Frameworks/libgui_bridge_latest.dylib"; do
    lipo "$file" -verify_arch "$(uname -m)"
    xcrun vtool -show-build "$file" > "$work/version"
    grep -Eq 'minos 14\.0(\.0)?$' "$work/version"
    # Ignore the dylib's own install name, which is not an external dependency.
    otool -L "$file" | tail -n +2 | awk '{print $1}' >"$work/libraries"
    while IFS= read -r library; do
      case "$library" in
        /usr/lib/*|/System/Library/*|@rpath/libgui_bridge_latest.dylib) ;;
        "$sparkle_lib") test -d "$framework" && test "$file" = "$contents/MacOS/Swell" || exit 1 ;;
        *) echo "Unexpected dependency $library in $file" >&2; exit 1 ;;
      esac
    done < "$work/libraries"
  done
  if [[ -n ${GITHUB_SHA:-} ]]; then
    test "$(plutil -extract CPSBuildCommit raw "$contents/Info.plist")" = "$GITHUB_SHA"
  fi
  echo "PASS: portable $(uname -m) bundle, deployment target, licenses and dependencies"
fi
