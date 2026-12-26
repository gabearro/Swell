#!/bin/bash
# Run only in the serialized, write-enabled publish job, after the Mac tests.
set -euo pipefail
if [[ $GITHUB_EVENT_NAME != push || $GITHUB_REF != refs/heads/master ]]; then
  echo "Only a master push can update the preview." >&2
  exit 1
fi
cd "${1:?pass the directory containing the tested artifact}"
tag=preview
title="CpsTorrent for macOS · Rolling Preview"
archive=CpsTorrent-macOS-arm64.zip
sha=$(sha256sum "$archive" | cut -d' ' -f1)
if [[ $(cat "$archive.sha256") != "$sha  $archive" ]]; then
  echo "Checksum does not match the tested archive." >&2
  exit 1
fi
url="$GITHUB_SERVER_URL/$GH_REPO"
cat > notes.md <<EOF
**Apple silicon · macOS 14 or later**

Download **$archive**, unzip it and move CpsTorrent.app to Applications.
This preview is ad hoc signed. It has no Developer ID signature or Apple notarization.
macOS may block it on first launch.

Built from [${GITHUB_SHA:0:12}]($url/commit/$GITHUB_SHA) by [CI run $GITHUB_RUN_NUMBER]($url/actions/runs/$GITHUB_RUN_ID).
Each successful master build updates this prerelease.

SHA-256 · $sha
EOF

# An older, slower build must never move the preview backwards. Only move
# our own lightweight tag, and only by fast-forwarding an existing preview.
ref="repos/$GH_REPO/git/refs/tags/$tag"
current=$(gh api "repos/$GH_REPO/git/matching-refs/tags/$tag" \
  --jq '.[] | select(.ref == "refs/tags/preview") | .object.sha')
if [[ -z $current ]]; then
  gh release create "$tag" "$archive" "$archive.sha256" --target "$GITHUB_SHA" \
    --prerelease --latest=false --title "$title" --notes-file notes.md
else
  existing=$(gh release view "$tag" --json isDraft,isPrerelease,name \
    --jq 'select(.isPrerelease and (.isDraft | not)) | .name')
  if [[ $existing != "$title" ]]; then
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
  if [[ $current != "$GITHUB_SHA" ]]; then
    gh api --method PATCH "$ref" -f sha="$GITHUB_SHA" -F force=false --silent
  fi
  gh release edit "$tag" --target "$GITHUB_SHA" --prerelease --latest=false --notes-file notes.md
fi

published=$(gh api "repos/$GH_REPO/git/ref/tags/$tag" --jq .object.sha)
if [[ $published != "$GITHUB_SHA" ]]; then
  echo "The preview tag does not match this build." >&2
  exit 1
fi
gh release download "$tag" --pattern "$archive*" --dir check
cmp "$archive.sha256" "check/$archive.sha256"
cmp "$archive" "check/$archive"
echo "[CpsTorrent macOS preview]($url/releases/tag/$tag) · SHA-256 $sha" >> "$GITHUB_STEP_SUMMARY"
