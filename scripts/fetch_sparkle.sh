#!/bin/bash
# Use the same verified release for linking and signing, in separate jobs.
set -euo pipefail
version=2.11.1
checksum=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
url="https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz"
destination=${1:?Pass a new directory for the Sparkle distribution}
mkdir "$destination"
cd "$destination"
curl --proto '=https' --proto-redir '=https' --fail --silent --show-error \
  --location --retry 3 "$url" -o Sparkle.tar.xz
echo "$checksum  Sparkle.tar.xz" | shasum -a 256 -c -
tar -xf Sparkle.tar.xz ./Sparkle.framework ./bin ./LICENSE
codesign --verify --deep --strict Sparkle.framework
test -x bin/generate_appcast
test -x bin/sign_update
