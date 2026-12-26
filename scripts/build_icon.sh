#!/bin/bash
# Compile Swell's icon family from the original RGBA master.
set -euo pipefail
cd "$(dirname "$0")/.."
resources=examples/gui/torrent/assets
output=${1:-"$resources/AppIcon.icns"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset" "$(dirname "$output")"
xcrun swift scripts/render_icon.swift "$resources/AppIcon.png" "$iconset"
iconutil --convert icns --output "$work/AppIcon.icns" "$iconset"
cp "$work/AppIcon.icns" "$output"
