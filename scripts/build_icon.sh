#!/bin/bash
# Compile all ten standard macOS icon representations from the RGBA master.
set -euo pipefail
cd "$(dirname "$0")/.."
resources=examples/gui/torrent/assets
output=${1:-"$resources/AppIcon.icns"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset" "$(dirname "$output")"
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [[ $scale == 2 ]]; then suffix=@2x; fi
    pixels=$((size * scale))
    sips -z "$pixels" "$pixels" "$resources/AppIcon.png" \
      --out "$iconset/icon_${size}x${size}${suffix}.png" >/dev/null
  done
done
iconutil --convert icns --output "$work/AppIcon.icns" "$iconset"
cp "$work/AppIcon.icns" "$output"
