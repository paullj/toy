#!/bin/sh
# Print the CHANGELOG.md section of tag $1 (from its heading to the next one).
# Fails when the section is missing or empty, so a release always has notes.
set -eu
tag=$1
notes=$(awk -v tag="$tag" '
	/^## \[/ { if (on) exit; if (index($0, "## [" tag "]") == 1) { on = 1; next } }
	on
' CHANGELOG.md | sed '/./,$!d')
if [ -z "$notes" ]; then
	echo "CHANGELOG.md has no section for $tag; run 'mise run release:prepare ${tag#v}' first" >&2
	exit 1
fi
printf '%s\n' "$notes"
