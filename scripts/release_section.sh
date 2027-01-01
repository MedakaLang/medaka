#!/bin/sh
# scripts/release_section.sh VERSION [CHANGELOG] -- prints what CHANGELOG.md says of a release.
#
# The section scripts/release_notes.mdk wrote, without its heading. Fails when there is
# none, or nothing in it. The job that publishes has no medaka, so this is a shell script.
set -eu
version="$1"
changelog="${2:-$(dirname "$0")/../CHANGELOG.md}"
section="$(awk -v heading="## $version (" '
  index($0, heading) == 1 { inside = 1; next }
  /^## / { inside = 0 }
  inside { print }
' "$changelog")"
[ -n "$section" ] || {
  echo "$changelog has no section for $version: a release commit gathers changes/ into it first (docs/ops/RELEASING.md)" >&2
  exit 1
}
printf '%s\n' "$section" | sed '/./,$!d'
