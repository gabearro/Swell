#!/bin/bash
# Exercise the exact signing and verification tools without a release key,
# real installation, production appcast, login keychain or GitHub credentials.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
mkdir -p "$work/tools" "$work/release"
cp scripts/{sign_preview.sh,verify_preview.swift} "$work/tools/"
ditto "${1:?Pass the path to the tested Swell.app}" "$work/Swell.app"
cd "$work"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
mkdir -p "$HOME" "$TMPDIR"
plist=Swell.app/Contents/Info.plist
archive=Swell-macOS-arm64.zip
export GITHUB_RUN_NUMBER=$(plutil -extract CFBundleVersion raw "$plist")
key=$(xcrun swift - <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.publicKey.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: "tools/sparkle_public_key.txt"))
print(key.rawRepresentation.base64EncodedString())
SWIFT
)
plutil -replace SUPublicEDKey -string "$(cat tools/sparkle_public_key.txt)" "$plist"
codesign --force --sign - Swell.app
ditto -c -k --keepParent Swell.app "release/$archive"
(cd release && shasum -a 256 "$archive" >"$archive.sha256")
SWELL_SPARKLE_PRIVATE_KEY="$key" bash tools/sign_preview.sh release
unset key

reject() {
  if xcrun swift tools/verify_preview.swift release tools/sparkle_public_key.txt "$1"; then
    echo "Unexpected acceptance of $2" >&2
    exit 1
  fi
}
reject "$((GITHUB_RUN_NUMBER + 1))" "wrong build"
cp release/appcast.xml valid.xml
sed -i '' 's/<title>Swell/<title>Other/' release/appcast.xml
reject "$GITHUB_RUN_NUMBER" "altered appcast"
mv valid.xml release/appcast.xml
# Change bytes without changing the advertised length.
printf 'XX' | dd of="release/$archive" bs=1 conv=notrunc 2>/dev/null
reject "$GITHUB_RUN_NUMBER" "altered ZIP"
echo "PASS: verified signing and rejection of an incorrect build, feed or ZIP"
