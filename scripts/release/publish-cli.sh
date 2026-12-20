#!/usr/bin/env bash
# Called only after the versioned archive has a build attestation.
set -euo pipefail

cd dist
versioned="dynocap-$RELEASE_TAG-darwin-arm64.tar.gz"
stable="dynocap-darwin-arm64.tar.gz"
shasum -a 256 -c "$versioned.sha256"
shasum -a 256 -c "$stable.sha256"
cmp "$versioned" "$stable"
assets=("$versioned" "$versioned.sha256" "$stable" "$stable.sha256")

case "$GITHUB_EVENT_NAME" in
  pull_request)
    # gh creates a draft, uploads all four assets, then publishes it.
    # Never let an existing tag redirect publication to a different revision.
    refs="$(gh api "repos/$GITHUB_REPOSITORY/git/matching-refs/tags/$RELEASE_TAG")"
    if ! jq -e --arg ref "refs/tags/$RELEASE_TAG" 'type == "array" and all(.[]; .ref != $ref)' <<< "$refs" >/dev/null; then
      echo "::error::Unable to confirm that tag $RELEASE_TAG is unused." >&2
      exit 1
    fi
    gh release create "$RELEASE_TAG" --target "$RELEASE_SHA" --title "$RELEASE_TAG" \
      --generate-notes "${assets[@]}"
    ;;
  release)
    # A manually published release already exists. Never replace its assets.
    test "$(gh api "repos/$GITHUB_REPOSITORY/commits/$RELEASE_TAG" --jq .sha)" = "$RELEASE_SHA"
    gh release upload "$RELEASE_TAG" "${assets[@]}"
    ;;
  *) exit 1 ;;
esac
