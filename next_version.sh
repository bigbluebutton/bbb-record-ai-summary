#!/bin/bash
set -euo pipefail

# Works out the tag of the next release.
#
# Usage: ./next_version.sh patch|minor|major|<version>
#   <version> is X.Y.Z, or X.Y.Z-alpha.N / -beta.N / -rc.N for a pre-release.
#
# Bumps start from the highest X.Y.Z tag in the history of HEAD. Pre-release tags
# are not counted: after v1.0.0-rc.1, "major" still gives v1.0.0.
#
# Outputs: PREVIOUS_TAG=<latest X.Y.Z tag, empty if none>
#          NEW_TAG=<tag to create>

REQUEST="${1:?usage: $0 patch|minor|major|<version>}"

fail() { echo "$0: $*" >&2; exit 1; }

PREVIOUS_TAG=$(git tag --merged HEAD --list 'v*' | sed -nE '/^v[0-9]+\.[0-9]+\.[0-9]+$/p' | sort -V | tail -n 1)
PREVIOUS="${PREVIOUS_TAG#v}"
PREVIOUS="${PREVIOUS:-0.0.0}"
IFS=. read -r MAJOR MINOR PATCH <<< "$PREVIOUS"

case "$REQUEST" in
    major) VERSION="$((MAJOR + 1)).0.0" ;;
    minor) VERSION="${MAJOR}.$((MINOR + 1)).0" ;;
    patch) VERSION="${MAJOR}.${MINOR}.$((PATCH + 1))" ;;
    *)     VERSION="${REQUEST#v}" ;;
esac

NUM='(0|[1-9][0-9]*)'
[[ "$VERSION" =~ ^$NUM\.$NUM\.$NUM(-(alpha|beta|rc)\.$NUM)?$ ]] ||
    fail "'$REQUEST' is not patch, minor, major, X.Y.Z or X.Y.Z-(alpha|beta|rc).N"

# X.Y.Z must be above the latest release, so that servers see an upgrade.
BASE="${VERSION%%-*}"
if [[ "$BASE" == "$PREVIOUS" || "$(printf '%s\n' "$BASE" "$PREVIOUS" | sort -V | tail -n 1)" != "$BASE" ]]; then
    fail "$VERSION is not above the latest release, $PREVIOUS"
fi

NEW_TAG="v${VERSION}"
if git rev-parse -q --verify "refs/tags/${NEW_TAG}" > /dev/null; then
    fail "tag $NEW_TAG already exists"
fi

echo "PREVIOUS_TAG=${PREVIOUS_TAG}"
echo "NEW_TAG=${NEW_TAG}"
