#!/bin/bash
# The app, generated project and Nimble release share one marketing version.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(sed -nE 's/^version = "([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' cps_torrent_app.nimble)
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected a single release version in cps_torrent_app.nimble" >&2
  exit 1
fi
printf '%s\n' "$version"
