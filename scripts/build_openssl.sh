#!/bin/bash
# Build the release bridge's dependencies for the same macOS as the Swift app.
set -euo pipefail
dest=${1:?pass a fresh output directory}
version=3.5.10
# https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz.sha256
sha=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
archive=openssl-$version.tar.gz
case $(uname -m) in
  arm64) target=darwin64-arm64-cc ;;
  x86_64) target=darwin64-x86_64-cc ;;
  *) echo "Unsupported Mac architecture" >&2; exit 1 ;;
esac
mkdir -p "$(dirname "$dest")"
mkdir "$dest"
dest=$(cd "$dest" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
curl --fail --location --silent --show-error --retry 3 \
  "https://github.com/openssl/openssl/releases/download/openssl-$version/$archive" -o "$archive"
echo "$sha  $archive" | shasum -a 256 -c -
tar -xzf "$archive"
cd "openssl-$version"
export MACOSX_DEPLOYMENT_TARGET=14.0
./Configure "$target" no-shared no-module no-tests --openssldir=/etc/ssl
make -s -j"${CPS_BUILD_JOBS:-3}" build_libs
cp libssl.a libcrypto.a LICENSE.txt "$dest/"
