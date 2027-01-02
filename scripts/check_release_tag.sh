#!/bin/sh
# scripts/check_release_tag.sh TAG -- TAG is `v` and the version ./medaka reports, and
# CHANGELOG.md says what that release holds.
#
# A release commit does both first (docs/ops/RELEASING.md); release.yml
# refuses any other tag before it packages anything.
set -eu
cd "$(dirname "$0")/.."
reported="v$(./medaka --version | awk '{print $2}')"
[ "$reported" = "$1" ] || {
  echo "tag $1, but this commit's medaka --version reports $reported: a release commit sets medakaVersion first (docs/ops/RELEASING.md)" >&2
  exit 1
}
sh scripts/release_section.sh "${1#v}" > /dev/null
