#!/bin/bash

# Semantic Release Hook - Update version in script.sh and the skill's install pin
# This script is called by semantic-release to update the VERSION in script.sh,
# then pin the skill's checksum-verified install to the new tag: the release
# commit holds both, and the tag points to it, so the pinned URL serves exactly
# the script.sh whose SHA-256 is written in SKILL.md.
#
# Any step that fails, or changes nothing, fails the release.

set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Error: Version number required" >&2
  exit 1
fi

NEW_VERSION="$1"
SKILL="skills/web-watcher/SKILL.md"

# Update VERSION in script.sh
sed -i.bak "s/^VERSION=\".*\"/VERSION=\"$NEW_VERSION\"/" script.sh
rm script.sh.bak
if ! grep -qxF "VERSION=\"$NEW_VERSION\"" script.sh; then
  echo "Error: VERSION not found in script.sh" >&2
  exit 1
fi

echo "Updated script.sh to version $NEW_VERSION"

if command -v sha256sum > /dev/null 2>&1; then
  SHA=$(sha256sum script.sh | cut -d ' ' -f 1)
else
  SHA=$(shasum -a 256 script.sh | cut -d ' ' -f 1)
fi

if ! [[ "$SHA" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Error: could not compute the SHA-256 of script.sh (got '$SHA')" >&2
  exit 1
fi

URL="https://raw.githubusercontent.com/maxgfr/web-watcher/v$NEW_VERSION/script.sh"
sed -i.bak \
  -e "s#^\( *\)ww_url='https://raw.githubusercontent.com/maxgfr/web-watcher/v[^/']*/script.sh'#\1ww_url='$URL'#" \
  -e "s#^\( *\)ww_sha256='[0-9a-f]*'#\1ww_sha256='$SHA'#" \
  "$SKILL"
rm "$SKILL.bak"

# Fail the release rather than ship a pin that silently drifted.
if ! grep -qF "ww_url='$URL'" "$SKILL" || ! grep -qF "ww_sha256='$SHA'" "$SKILL"; then
  echo "Error: install pin not found in $SKILL" >&2
  exit 1
fi

echo "Pinned $SKILL install to v$NEW_VERSION ($SHA)"
