#!/usr/bin/env bash
# Release the plugin to npm.
#
# Refuses unless the current main is pushed, CI's "Build Package" checks passed
# on it, and scripts/smoke-test.sh recorded a passing smoke test for it. Then it
# bumps the version (a commit that changes nothing else), and after you confirm,
# pushes the commit and tag and creates the GitHub release. The release starts
# the CI job that publishes to npm.
#
# Usage: scripts/release.sh [patch|minor|major|<version>]   (default: patch)

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
BUMP=${1:-patch}
STATUS_CONTEXT=smoke-test

die() { printf '\033[31mError: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(git branch --show-current)" = main ] || die "switch to main first."
[ -z "$(git status --porcelain)" ] || die "the working tree has changes."
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || die "main is not the same as origin/main. Pull or push first."

REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner)
SHA=$(git rev-parse HEAD)
SHORT=${SHA:0:7}

smoke=$(gh api "repos/$REPO/commits/$SHA/status" \
  -q ".statuses[] | select(.context == \"$STATUS_CONTEXT\") | .state" | head -1)
[ "$smoke" = success ] || die "$SHORT has no passing smoke test (${smoke:-none}). Run scripts/smoke-test.sh first."

builds=$(gh api "repos/$REPO/commits/$SHA/check-runs" \
  -q '.check_runs[] | select(.name | startswith("Build Package")) | .conclusion')
[ -n "$builds" ] || die "CI hasn't run on $SHORT yet."
if grep -vqx success <<<"$builds"; then
  die "CI's Build Package checks on $SHORT haven't all passed: $(tr '\n' ' ' <<<"$builds")"
fi

OLD=$(jq -r .version package.json)
npm version "$BUMP" -m "%s" >/dev/null
NEW=$(jq -r .version package.json)
TAG="v$NEW"

undo() { git tag -d "$TAG" >/dev/null; git reset -q --keep HEAD~1; }

# The release commit must only change the version, so it ships what was tested.
changed=$(git diff --name-only HEAD~1 HEAD | sort | tr '\n' ' ')
other=$(git diff -U0 HEAD~1 HEAD | grep -E '^[-+][^-+]' | grep -vE '^[-+]\s*"version": ' || true)
if [ "$changed" != "package-lock.json package.json " ] || [ -n "$other" ]; then
  undo
  die "the version commit changed more than the version: $changed"
fi

echo "Ready to release $OLD -> $NEW (tested commit $SHORT):"
echo "  git push --follow-tags origin main"
echo "  gh release create $TAG --generate-notes --title $TAG"
read -r -p "Go ahead? [y/N] " answer
if [[ ! "$answer" =~ ^[Yy] ]]; then
  undo
  echo "Cancelled. The version commit and tag were removed."
  exit 1
fi

git push --follow-tags origin main
gh release create "$TAG" --generate-notes --title "$TAG"
echo "Released $TAG. CI publishes it to npm: gh run watch, or npm view homebridge-abode-lights version"
