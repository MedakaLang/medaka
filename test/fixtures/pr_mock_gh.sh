#!/bin/sh
# Mock `gh` for pr.sh tests. Replaces the real gh binary so the tests exercise
# command construction and state interpretation WITHOUT touching a real
# repository. Responses are driven entirely by env vars (see test body); every
# invocation is logged to $MOCK_LOG so tests can assert the exact argv that was
# constructed.

: "${MOCK_LOG:=/dev/null}"
echo "MOCK $*" >>"$MOCK_LOG"

# --- body: PATCH write ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q -- ' -X PATCH '; then
  case "${MOCK_PATCH_FAIL:-}" in
    yes) exit 1 ;;
  esac
  exit 0
fi

# --- body: read back (--template, no added trailing newline) ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q '{{.body}}'; then
  if [ -n "${MOCK_READBACK_FILE:-}" ]; then
    cat "$MOCK_READBACK_FILE"          # byte-exact, trailing newlines preserved
  else
    printf '%s' "${MOCK_READBACK:-}"
  fi
  exit 0
fi

# --- watch/land: one whole-PR snapshot per poll (already post-jq TSV) ---
# $MOCK_SNAPS is a file of snapshots separated by `--` lines; each call pops
# one, and the last one repeats. Unset or empty means a failed read.
if [ "$1" = api ] && printf '%s' "$*" | grep -q statusCheckRollup; then
  f="${MOCK_SNAPS:-}"
  [ -n "$f" ] && [ -s "$f" ] || exit 1
  if grep -q '^--$' "$f"; then
    sed '/^--$/q' "$f" | sed '/^--$/d'
    sed '1,/^--$/d' "$f" >"$f.rest"
    mv "$f.rest" "$f"
  else
    cat "$f"
  fi
  exit 0
fi

# --- watch/land: required contexts from rulesets ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'rulesets/'; then
  [ -n "${MOCK_REQUIRED:-}" ] && printf '%s\n' "$MOCK_REQUIRED" | tr ',' '\n'
  exit 0
fi
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'rulesets'; then
  [ -n "${MOCK_RULESET_IDS:-}" ] && printf '%s\n' "$MOCK_RULESET_IDS"
  exit 0
fi

# --- land: this PR's latest merge_group run (ID STATUS CONCLUSION) ---
# $MOCK_QUEUE_RUNS is a file of them, one a line, popped like $MOCK_SNAPS.
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'event=merge_group'; then
  if [ -n "${MOCK_QUEUE_RUNS:-}" ]; then
    head -1 "$MOCK_QUEUE_RUNS"
    if [ "$(wc -l <"$MOCK_QUEUE_RUNS")" -gt 1 ]; then
      tail -n +2 "$MOCK_QUEUE_RUNS" >"$MOCK_QUEUE_RUNS.rest"
      mv "$MOCK_QUEUE_RUNS.rest" "$MOCK_QUEUE_RUNS"
    fi
    exit 0
  fi
  [ -n "${MOCK_QUEUE_RUN:-}" ] && printf '%s\n' "$MOCK_QUEUE_RUN"
  exit 0
fi

# --- overlap, land: the open PRs with their files (already post-jq TSV) ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'states:OPEN'; then
  [ -n "${MOCK_OPEN_PRS:-}" ] || exit 1
  printf '%s\n' "$MOCK_OPEN_PRS"
  exit 0
fi

# --- overlap: the files of one PR, by itself ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'pulls/[0-9]*/files'; then
  [ -n "${MOCK_PR_FILES:-}" ] || exit 1
  printf '%s\n' "$MOCK_PR_FILES"
  exit 0
fi

# --- watch/land: the newest full CI run of the branch (ID SHA STATUS CONCLUSION) ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'event=workflow_dispatch'; then
  [ -z "${MOCK_FULL_RUN_FAIL:-}" ] || exit 1
  [ -z "${MOCK_FULL_RUN:-}" ] || printf '%s\n' "$MOCK_FULL_RUN"
  exit 0
fi

# --- enqueue: GraphQL queue/state ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q graphql; then
  printf '%s\n' "${MOCK_GRAPHQL:-{\"isInMergeQueue\":true,\"state\":\"OPEN\"}}"
  exit 0
fi

# --- watch: check-runs TSV (already post-jq) ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'check-runs'; then
  # Optional per-poll queue: each call pops one snapshot from the file, so the
  # helper sees genuine state transitions across polls.
  if [ -n "${MOCK_CHECKRUNS_QUEUE:-}" ] && [ -s "$MOCK_CHECKRUNS_QUEUE" ]; then
    line="$(head -1 "$MOCK_CHECKRUNS_QUEUE")"
    rest="$(tail -n +2 "$MOCK_CHECKRUNS_QUEUE")"
    printf '%s\n' "$rest" >"$MOCK_CHECKRUNS_QUEUE"
    printf '%s\n' "$line"
    exit 0
  fi
  # Zero bytes when no snapshot given — never a spurious blank "check".
  [ -n "${MOCK_CHECKRUNS:-}" ] && printf '%s\n' "$MOCK_CHECKRUNS"
  exit 0
fi

# --- receipt: workflow metadata and jobs TSV (already post-jq) ---
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'actions/runs/.*/jobs'; then
  [ -n "${MOCK_JOBS:-}" ] && printf '%s\n' "$MOCK_JOBS"
  exit 0
fi
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'actions/runs/[0-9]* --jq .status$'; then
  printf '%s\n' "${MOCK_RUN_STATUS:-completed}"
  exit 0
fi
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'actions/jobs/.*/logs'; then
  [ -n "${MOCK_JOB_LOG:-}" ] || exit 1
  # As the real one: a log with terminal escapes is refused unless they are allowed.
  case "$MOCK_JOB_LOG" in
    *"$(printf '\033')"*) case "$*" in *--allow-escape-sequences*) ;; *) exit 1 ;; esac ;;
  esac
  printf '%s\n' "$MOCK_JOB_LOG"
  exit 0
fi
if [ "$1" = issue ] && [ "$2" = list ]; then
  [ -n "${MOCK_KNOWN_RED:-}" ] && printf '%s\n' "$MOCK_KNOWN_RED"
  exit 0
fi
if [ "$1" = api ] && printf '%s' "$*" | grep -q 'actions/runs/'; then
  printf '%s\n' "${MOCK_RUN_META:-deadbeef	pull_request	completed	success}"
  exit 0
fi

# --- complete: resolve clone URL for $REPO ---
if [ "$1" = repo ] && [ "$2" = view ]; then
  printf '%s' "${MOCK_REPO_URL:-}"
  exit 0
fi

# --- pr view ... state ---
if [ "$1" = pr ] && [ "$2" = view ] && printf '%s' "$*" | grep -q ' --json state '; then
  printf '%s\n' "${MOCK_STATE:-MERGED}"
  exit 0
fi

# --- pr view ... headRefOid ---
if [ "$1" = pr ] && [ "$2" = view ] && printf '%s' "$*" | grep -q headRefOid; then
  printf '%s\n' "${MOCK_HEAD:-deadbeef}"
  exit 0
fi

# --- pr view ... mergeCommit ---
if [ "$1" = pr ] && [ "$2" = view ] && printf '%s' "$*" | grep -q mergeCommit; then
  printf '%s\n' "${MOCK_MERGED_SHA:-}"
  exit 0
fi

# --- enqueue: pr merge (exit code deliberately ignored by helper) ---
if [ "$1" = pr ] && [ "$2" = merge ]; then
  exit 0
fi

echo "MOCK: unhandled invocation: $*" >&2
exit 1
