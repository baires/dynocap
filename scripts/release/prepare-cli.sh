#!/usr/bin/env bash
# Run in the exact revision that will be packaged.
set -euo pipefail

test "$(git rev-parse HEAD)" = "$RELEASE_SHA"
version="$(sed -n 's/.*public static let version = "\([^"]*\)".*/\1/p' Sources/DynoCapCore/Support.swift)"
tag="v$version"
if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::Expected a stable DynoCapInfo.version." >&2
  exit 1
fi

case "$GITHUB_EVENT_NAME" in
  pull_request)
    if [[ "$RELEASE_TITLE" != "chore: release $tag" ]]; then
      echo "::error::Release PR title does not match $tag." >&2
      exit 1
    fi
    ;;
  release)
    if [[ "$GITHUB_REF_NAME" != "$tag" ]]; then
      echo "::error::Release tag does not match $tag." >&2
      exit 1
    fi
    ;;
  *) exit 1 ;;
esac
echo "tag=$tag" >> "$GITHUB_OUTPUT"

# The current release can already exist when a maintainer publishes manually.
# Choose the highest earlier stable version, never a draft or a newer release.
previous="$(gh release list --exclude-drafts --exclude-pre-releases --json tagName |
  jq -r --arg tag "$tag" '
    def version: ltrimstr("v") | split(".") | map(tonumber);
    [.[] | .tagName | select(test("^v[0-9]+[.][0-9]+[.][0-9]+$"))
      | select(version < ($tag | version))] | max_by(version) // empty')"
if [[ -z "$previous" ]]; then
  echo "No earlier stable release. Fetching Alpine inputs from upstream."
  exit 0
fi

name="dynocap-$previous-darwin-arm64.tar.gz"
gh release download "$previous" --pattern "$name" --dir "$RUNNER_TEMP"
archive="$RUNNER_TEMP/$name"
gh attestation verify "$archive" --repo "$GITHUB_REPOSITORY" \
  --signer-workflow "$GITHUB_REPOSITORY/.github/workflows/release.yml"
echo "archive=$archive" >> "$GITHUB_OUTPUT"
