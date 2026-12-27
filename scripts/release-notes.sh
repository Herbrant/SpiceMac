#!/usr/bin/env bash
# Prints the notes of a version: its section of CHANGELOG.md, without the heading.
# Fails when the section is missing or empty. A pre-release has the notes of its final version.
# Usage: scripts/release-notes.sh 1.2.3
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -eq 1 ] || { sed -n '2,4s/^# \{0,1\}//p' "$0" >&2; exit 64; }
version=${1%%-*}

section=$(awk -v heading="## [$version]" '
    index($0, "## [") == 1 { if (found) exit; found = index($0, heading) == 1; next }
    found && !/^\[[^]]*\]: / { print }
' CHANGELOG.md)

# GitHub shows each line break of a release, unlike those of a Markdown file: join wrapped lines.
notes=$(printf '%s\n' "$section" | awk '
    function flush() { if (line != "") print line; line = "" }
    /^[[:space:]]*$/ { flush(); if (started) print ""; next }
    { started = 1 }
    line != "" && !/^[[:space:]]*(#|[-*+] |[0-9]+\. |\|)/ { sub(/^[[:space:]]+/, ""); line = line " " $0; next }
    { flush(); line = $0 }
    END { flush() }
')
[ -n "$notes" ] || { echo "CHANGELOG.md has no notes for $version." >&2; exit 1; }
printf '%s\n' "$notes"
