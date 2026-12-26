#!/bin/bash
# Run only in the serialized, write-enabled publish job, after the Mac tests.
set -euo pipefail
if [[ $GITHUB_EVENT_NAME != push || $GITHUB_REF != refs/heads/master ]]; then
  echo "Only a master push can update the preview." >&2
  exit 1
fi
scripts=$(cd "$(dirname "$0")" && pwd)
cd "${1:?pass the directory containing the tested artifact}"
tag=preview
title="Swell for macOS · Rolling Preview"
archive=Swell-macOS-arm64.zip
legacy_title="CpsTorrent for macOS · Rolling Preview"
legacy_archive=CpsTorrent-macOS-arm64.zip
sha=$(shasum -a 256 "$archive" | cut -d' ' -f1)
if [[ $(cat "$archive.sha256") != "$sha  $archive" ]]; then
  echo "Checksum does not match the tested archive." >&2
  exit 1
fi
xcrun swift "$scripts/verify_preview.swift" "$PWD" "$scripts/sparkle_public_key.txt" "$GITHUB_RUN_NUMBER"
url="$GITHUB_SERVER_URL/$GH_REPO"
cat > notes.md <<EOF
**Apple silicon · macOS 14 or later**

Download **$archive**, unzip it and move **Swell.app** to Applications.
If you’re upgrading from CpsTorrent, quit it before launching Swell. Swell uses your existing library and settings.

After this installation, use **Swell → Check for Updates…** or **Settings → General → Software Update**.
Automatic updates check daily and install on quit. Swell verifies the signed update feed and ZIP before extraction.

This preview is ad hoc signed. It has no Developer ID signature or Apple notarization.
macOS may block it on first launch.

Built from [${GITHUB_SHA:0:12}]($url/commit/$GITHUB_SHA) by [CI run $GITHUB_RUN_NUMBER]($url/actions/runs/$GITHUB_RUN_ID).
Each successful master build updates this prerelease.

SHA-256 · $sha
EOF

preview_title() {
  gh release view "$tag" --json isDraft,isPrerelease,name \
    --jq 'select(.isPrerelease and (.isDraft | not)) | .name'
}

# An older, slower build must never move the preview backwards. Only move
# our own lightweight tag, and only by fast-forwarding an existing preview.
ref="repos/$GH_REPO/git/refs/tags/$tag"
current=$(gh api "repos/$GH_REPO/git/matching-refs/tags/$tag" \
  --jq '.[] | select(.ref == "refs/tags/preview") | .object.sha')
if [[ -z $current ]]; then
  gh release create "$tag" "$archive" "$archive.sha256" --target "$GITHUB_SHA" \
    --prerelease --latest=false --title "$title" --notes-file notes.md
else
  existing=$(preview_title)
  if [[ $existing != "$title" && $existing != "$legacy_title" ]]; then
    echo "Refusing to overwrite an unrelated release." >&2
    exit 1
  fi
  if [[ $current != "$GITHUB_SHA" ]]; then
    state=$(gh api "repos/$GH_REPO/compare/$current...$GITHUB_SHA" --jq .status)
    case $state in
      behind) echo "A newer build is already published."; exit 0 ;;
      ahead) ;;
      *) echo "Unexpected preview history ($state)." >&2; exit 1 ;;
    esac
  fi
  gh release upload "$tag" "$archive" "$archive.sha256" --clobber
fi

# Round-trip both new assets before moving the tag or retiring the old pair.
gh release download "$tag" --pattern "$archive" --pattern "$archive.sha256" --dir check
cmp "$archive.sha256" "check/$archive.sha256"
cmp "$archive" "check/$archive"
# Publish the signed feed last so it never advertises an unverified upload.
gh release upload "$tag" appcast.xml --clobber
gh release download "$tag" --pattern appcast.xml --dir check
cmp appcast.xml check/appcast.xml
xcrun swift "$scripts/verify_preview.swift" "$PWD/check" "$scripts/sparkle_public_key.txt" "$GITHUB_RUN_NUMBER"
if [[ -n $current ]]; then
  if [[ $current != "$GITHUB_SHA" ]]; then
    gh api --method PATCH "$ref" -f sha="$GITHUB_SHA" -F force=false --silent
  fi
  gh release edit "$tag" --target "$GITHUB_SHA" --title "$title" --prerelease --latest=false --notes-file notes.md
fi

published=$(gh api "repos/$GH_REPO/git/ref/tags/$tag" --jq .object.sha)
if [[ $published != "$GITHUB_SHA" || $(preview_title) != "$title" ]]; then
  echo "The preview tag or release does not match this build." >&2
  exit 1
fi
# A retry can find the new title with either legacy asset still present.
# Leave unrelated attachments alone.
assets=$(gh release view "$tag" --json assets --jq '.assets[].name')
for asset in "$legacy_archive" "$legacy_archive.sha256"; do
  if grep -Fqx "$asset" <<<"$assets"; then
    gh release delete-asset "$tag" "$asset" --yes
  fi
done
echo "[Swell macOS preview]($url/releases/tag/$tag) · SHA-256 $sha" >> "$GITHUB_STEP_SUMMARY"
