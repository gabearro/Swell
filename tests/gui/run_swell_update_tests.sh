#!/bin/bash
# Run the real Sparkle controller without opening Swell or checking a live feed.
set -euo pipefail
cd "$(dirname "$0")/../.."
sparkle=$(cd "${SWELL_SPARKLE_DIR:?Set SWELL_SPARKLE_DIR to the directory containing Sparkle.framework}" && pwd)
test -d "$sparkle/Sparkle.framework"
work=$(mktemp -d /tmp/swell-update-probe.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export XDG_CACHE_HOME="$HOME/.cache"
bundle="$work/SwellUpdateProbe.app/Contents"
mkdir -p "$HOME" "$TMPDIR" "$bundle/MacOS"
export SWELL_PROBE_ID="local.swell.updateprobe.$(uuidgen)"

# The feed and key are inert placeholders. Simulate an existing choice to
# disable checks before the updater sees this bundle's shipping defaults.
cat > "$bundle/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>SwellUpdateProbe</string>
  <key>CFBundleIdentifier</key><string>$SWELL_PROBE_ID</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>SwellUpdateProbe</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>91</string>
  <key>CPSBuildCommit</key><string>80fbb716afa0af8c64677eb44b28cc663ec2b1fe</string>
  <key>LSBackgroundOnly</key><true/>
  <key>SUFeedURL</key><string>https://127.0.0.1:1/unused.xml</string>
  <key>SUPublicEDKey</key><string>AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=</string>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>
  <key>SUEnableSystemProfiling</key><false/>
</dict></plist>
PLIST

xcrun swiftc -swift-version 6 -parse-as-library -j 1 -target "$(uname -m)-apple-macosx14.0" \
  -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker "$sparkle" \
  examples/gui/torrent/swift/SwellUpdates.swift tests/gui/test_swell_updates.swift \
  -o "$bundle/MacOS/SwellUpdateProbe"
"$bundle/MacOS/SwellUpdateProbe"
