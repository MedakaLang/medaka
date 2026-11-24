#!/bin/sh
# Mock `curl` for test/mr_helper_test.sh (scripts/mr.sh talks to GitLab through $MR_CURL).
#
# The LAST argument is the URL. The URL is reduced to a KEY: scheme, host, and a leading
# /api/v4/projects/<id> or /api are dropped, every non-alphanumeric byte becomes `_`
# (so /merge_requests/7/pipelines -> _merge_requests_7_pipelines). Responses are files in
# $MR_MOCK_DIR named <KEY>.<N>: the N-th call for that key returns <KEY>.<N>, and the last
# file repeats once the sequence runs out. A key with no file answers like `curl -f` on an
# HTTP error (exit 22). Every call's argv is appended to $MR_MOCK_LOG.

set -u
dir="${MR_MOCK_DIR:?}"
log="${MR_MOCK_LOG:-/dev/null}"

printf '%s\n' "$*" >> "$log"

for last in "$@"; do :; done
url="$last"

key="$(printf '%s' "$url" \
  | sed -e 's|^[a-z]*://[^/]*||' -e 's|^/api/v4/projects/[^/]*||' -e 's|^/api||' \
  | tr -c 'A-Za-z0-9\n' '_')"

counter="$dir/.n.$key"
n=0
[ ! -f "$counter" ] || n="$(cat "$counter")"
n=$((n + 1))
printf '%s' "$n" > "$counter"

if [ -f "$dir/$key.$n" ]; then
  cat "$dir/$key.$n"
  exit 0
fi

# Past the end of the sequence: repeat the highest-numbered file.
best=""
for f in "$dir/$key".[0-9]*; do
  [ -f "$f" ] && best="$f"
done
if [ -n "$best" ]; then
  cat "$best"
  exit 0
fi

echo "curl: (22) The requested URL returned error: 404 (mock has no response for $key)" >&2
exit 22
