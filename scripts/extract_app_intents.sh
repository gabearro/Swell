#!/bin/bash
# Called by build_macos.sh after compilation. Xcode project builds already
# include an ExtractAppIntentsMetadata build phase.
set -euo pipefail
swift=${1:?generated Swift directory}
work=${2:?temporary directory}
app=${3:?Swell.app}
triple=${4:?deployment triple}
processor=$(xcrun --find appintentsmetadataprocessor)
version=$(xcrun xcodebuild -version | awk '$1 == "Build" {print $3}')
printf '%s\n' "$swift"/*.swift > "$work/swift-files"
printf '%s\n' "$work/Swell.swiftconstvalues" > "$work/const-files"
args=(
  --output "$app/Contents/Resources"
  --toolchain-dir "${processor%/usr/bin/*}"
  --module-name Swell
  --sdk-root "$(xcrun --sdk macosx --show-sdk-path)"
  --xcode-version "$version"
  --platform-family macOS --deployment-target 14.0 --target-triple "$triple"
  --source-file-list "$work/swift-files"
  --swift-const-vals-list "$work/const-files"
)
# Xcode 27 dropped the binary and bundle arguments. Older toolchains
# require them to link Swift types to the executable.
usage=$("$processor" --help 2>&1 || true)
if [[ $usage == *--binary-file* ]]; then args+=(--binary-file "$app/Contents/MacOS/Swell"); fi
if [[ $usage == *--bundle-identifier* ]]; then args+=(--bundle-identifier dev.cps.cpstorrent); fi
if [[ $usage == *--compile-time-extraction* ]]; then args+=(--compile-time-extraction); fi
"$processor" "${args[@]}"
test -s "$app/Contents/Resources/Metadata.appintents/extract.actionsdata"
