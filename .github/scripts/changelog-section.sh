#!/bin/sh
# Print the body of the CHANGELOG.md section for a version (without its
# heading). Fails if the section is missing or empty.
#   changelog-section.sh 0.1.0 [CHANGELOG.md]
set -eu
version=$1
file=${2:-CHANGELOG.md}
body=$(awk -v v="$version" '
  /^## \[/ {
    if (found) exit
    if (index($0, "## [" v "]") == 1) { found = 1; next }
  }
  found { print }
' "$file" | sed -e '/./,$!d')
# Drop trailing blank lines.
body=$(printf '%s\n' "$body" | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')
if [ -z "$body" ]; then
  echo "error: no entry for [$version] in $file" >&2
  exit 1
fi
printf '%s\n' "$body"
