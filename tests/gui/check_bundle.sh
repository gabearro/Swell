#!/bin/bash
# Check the finished local bundle without launching a client or loading a session.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=${1:-out/CpsTorrent.app}
contents="$app/Contents"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
codesign --verify --deep --strict "$app"
plutil -lint "$contents/Info.plist"
test -n "$(plutil -extract NSLocalNetworkUsageDescription raw "$contents/Info.plist")"
test -n "$(plutil -extract NSRemovableVolumesUsageDescription raw "$contents/Info.plist")"
test -x "$contents/MacOS/$(plutil -extract CFBundleExecutable raw "$contents/Info.plist")"
test -f "$contents/Frameworks/libgui_bridge_latest.dylib"
test "$(plutil -extract CFBundleIconFile raw "$contents/Info.plist")" = AppIcon.icns
test "$(plutil -extract CFBundleDocumentTypes.0.LSHandlerRank raw "$contents/Info.plist")" = Alternate
test "$(plutil -extract CFBundleURLTypes.0.LSHandlerRank raw "$contents/Info.plist")" = Alternate
test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$contents/Info.plist")" = magnet
test "$(/usr/libexec/PlistBuddy -c 'Print :UTImportedTypeDeclarations:0:UTTypeTagSpecification:public.filename-extension:0' "$contents/Info.plist")" = torrent
icon="$contents/Resources/AppIcon.icns"
cmp "$icon" examples/gui/torrent/assets/AppIcon.icns
iconutil --convert iconset -o "$work/check.iconset" "$icon"
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [[ $scale == 2 ]]; then suffix=@2x; fi
    properties=$(sips -g pixelWidth -g pixelHeight -g hasAlpha \
      "$work/check.iconset/icon_${size}x${size}${suffix}.png")
    pixels=$((size * scale))
    grep -Eq "pixelWidth: $pixels$" <<<"$properties"
    grep -Eq "pixelHeight: $pixels$" <<<"$properties"
    grep -q "hasAlpha: yes" <<<"$properties"
  done
done
echo "PASS: app signature, bridge, torrent and magnet handlers, and ten icon representations"
