#!/bin/sh
# mr.sh — non-interactive GitLab merge-request helper for the interim GitLab host (see AGENTS.md
# [W-GITLAB-INTERIM] and docs/ops/MR-HELPER.md). The GitLab twin of scripts/pr.sh: the same verdict
# names, exit codes and `verdict:` / `next:` output, so a caller reads both alike.
#
# Reads need no token: the project is public. Opening and landing go through git push options, which
# need only the SSH remote. A token is used ONLY if $GITLAB_TOKEN_FILE names a file; it is never
# read from anywhere by default, and it is sent as a header file, never on the command line.
#
# POSIX sh (Linux and macOS). Needs git, curl and python3 (JSON) on PATH.
#
# Usage:
#   mr.sh open    --title T [--branch B] [--target main] [--description ONE-LINE] [--land] [--remote R]
#   mr.sh watch   --iid N [WAIT OPTIONS]   # until the MR's pipeline is green on its current head
#   mr.sh land    --iid N [WAIT OPTIONS]   # until MERGED and the head is on main (arms it if it can)
#   mr.sh status  --iid N                  # one read, no waiting (watch --timeout 0)
#   mr.sh jobs    --pipeline ID            # failed first: status, seconds, name, job id
#   mr.sh log     --job ID [--tail N] [--grep RE]   # a job's trace, colour and timestamps stripped
#
#   WAIT OPTIONS: [--interval S] [--timeout S] [--no-pipeline-grace S] [--sha SHA]
#   Every subcommand: [--project GROUP/PROJECT]  (default $GL_PROJECT, else the `gitlab` remote)
#
# watch and land exit on the first actionable event and print one `verdict:` line plus `next:` hints:
#   0 GREEN/MERGED  1 RED  2 CONFLICT  3 QUEUE_FAILED  4 HEAD_MOVED
#   5 CLOSED  6 STUCK  7 TIMEOUT  8 NOT_ON_MAIN  9 ERROR
#
# Test seams: $MR_CURL (default curl), $MR_API (full API base URL), $MR_GIT_URL (clone URL used to
# fetch main), $MR_RAW_BASE (where `log` fetches job traces).

set -u

die() {
  echo "mr.sh: $*" >&2
  exit "${DIE_CODE:-1}"
}

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
  exit 64
}

: "${MR_CURL:=curl}"
: "${GL_HOST:=gitlab.com}"
: "${MR_REMOTE:=gitlab}"
TAB="$(printf '\t')"

wdir="$(mktemp -d "${TMPDIR:-/tmp}/mr-sh.XXXXXX")" || die "cannot create a temp dir"
trap 'rm -rf "$wdir"' EXIT

short() { printf '%s' "$1" | cut -c1-7; }

# ---------------------------------------------------------------------------
# Project, API and auth plumbing
# ---------------------------------------------------------------------------

# GROUP/PROJECT from --project, $GL_PROJECT, or a git remote. Accepts git@host:G/P.git and https://host/G/P.git.
derive_project() {
  if [ -n "${PROJECT_FLAG:-}" ]; then PROJECT="$PROJECT_FLAG"; return 0; fi
  if [ -n "${GL_PROJECT:-}" ]; then PROJECT="$GL_PROJECT"; return 0; fi
  for r in "$MR_REMOTE" origin; do
    url="$(git config --get "remote.$r.url" 2>/dev/null || true)"
    case "$url" in
      *"$GL_HOST":*) PROJECT="${url##*"$GL_HOST":}"; PROJECT="${PROJECT%.git}"; return 0 ;;
      *"$GL_HOST"/*) PROJECT="${url##*"$GL_HOST"/}"; PROJECT="${PROJECT%.git}"; return 0 ;;
    esac
  done
  die "cannot derive GROUP/PROJECT (no --project, \$GL_PROJECT, or a $GL_HOST remote); set --project"
}

setup_api() {
  derive_project
  enc="$(printf '%s' "$PROJECT" | sed 's|/|%2F|g')"
  API="${MR_API:-https://$GL_HOST/api/v4/projects/$enc}"
  GIT_URL="${MR_GIT_URL:-https://$GL_HOST/$PROJECT.git}"
  AUTH=""
  if [ -n "${GITLAB_TOKEN_FILE:-}" ]; then
    [ -r "$GITLAB_TOKEN_FILE" ] || die "GITLAB_TOKEN_FILE=$GITLAB_TOKEN_FILE is not readable"
    ( umask 077; printf 'PRIVATE-TOKEN: %s\n' "$(cat "$GITLAB_TOKEN_FILE")" > "$wdir/hdr" )
    AUTH="@$wdir/hdr"
  fi
}

# api GET|PUT PATH [curl args...]: the body on stdout; nonzero on any HTTP or transport failure.
api() {
  method="$1"; path="$2"; shift 2
  if [ -n "$AUTH" ]; then
    "$MR_CURL" -fsS --max-time 30 -X "$method" -H "$AUTH" "$@" "$API$path"
  else
    "$MR_CURL" -fsS --max-time 30 -X "$method" "$@" "$API$path"
  fi
}

have_token() { [ -n "$AUTH" ]; }

# ---------------------------------------------------------------------------
# One snapshot: the MR and its newest pipeline, as shell assignments (values shell-quoted).
# ---------------------------------------------------------------------------

PY_SNAP="$(cat <<'PY'
import json, shlex, sys
mr = json.load(open(sys.argv[1]))
pls = json.load(open(sys.argv[2]))
def out(k, v):
    print("%s=%s" % (k, shlex.quote("" if v is None else str(v))))
def flag(v):
    return "true" if v else "false"
out("MR_STATE", mr.get("state"))
out("MR_SHA", mr.get("sha"))
out("MR_STATUS", mr.get("detailed_merge_status"))
out("MR_CONFLICT", flag(mr.get("has_conflicts")))
out("MR_DRAFT", flag(mr.get("draft")))
out("MR_ARMED", flag(mr.get("merge_when_pipeline_succeeds")))
out("MR_MERGE_SHA", mr.get("merge_commit_sha"))
p = max(pls, key=lambda x: x["id"]) if pls else {}
out("PL_ID", p.get("id"))
out("PL_STATUS", p.get("status"))
out("PL_SHA", p.get("sha"))
out("PL_REF", p.get("ref"))
PY
)"

snapshot() {
  api GET "/merge_requests/$IID" > "$wdir/mr.json" 2>"$wdir/api.err" || return 1
  api GET "/merge_requests/$IID/pipelines" > "$wdir/pl.json" 2>>"$wdir/api.err" || return 1
  snap="$(python3 -I -c "$PY_SNAP" "$wdir/mr.json" "$wdir/pl.json" 2>>"$wdir/api.err")" || return 1
  eval "$snap"
}

# The second parent of a commit read from the API; fails (so the caller cannot tell) with fewer than two.
PY_SECOND_PARENT="$(cat <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["parent_ids"][1])
PY
)"

# Is the newest pipeline the one for THIS head? A branch pipeline carries the head sha. A merged-results
# or train pipeline runs on a merge commit whose second parent is the head: read the commit through the
# API. A git fetch of it would make the caller's complete clone shallow at the commit's parents. Returns
# 0 yes, 1 no, 2 cannot tell (callers then require the same pipeline on two consecutive reads).
pipeline_is_for_head() {
  [ -n "$PL_ID" ] || return 1
  [ "$PL_SHA" = "$MR_SHA" ] && return 0
  case "$PL_REF" in */merge | */train) ;; *) return 1 ;; esac
  if [ "${CHK_ID:-}" = "$PL_ID" ]; then return "$CHK_RC"; fi
  CHK_ID="$PL_ID"
  if api GET "/repository/commits/$PL_SHA" > "$wdir/commit.json" 2>>"$wdir/api.err" &&
     parent="$(python3 -I -c "$PY_SECOND_PARENT" "$wdir/commit.json" 2>>"$wdir/api.err")"; then
    if [ "$parent" = "$MR_SHA" ]; then CHK_RC=0; else CHK_RC=1; fi
  else
    CHK_RC=2
  fi
  return "$CHK_RC"
}

print_failed_jobs() {
  api GET "/pipelines/$PL_ID/jobs?scope=failed&per_page=100" > "$wdir/fj.json" 2>/dev/null || {
    echo "  (could not list the failed jobs of pipeline $PL_ID)"; return 0; }
  python3 -I - "$wdir/fj.json" <<'PY'
import json, sys
jobs = [j for j in json.load(open(sys.argv[1])) if not j.get("allow_failure")]
for j in jobs:
    print("  failed job: %s (#%s)" % (j["name"], j["id"]))
if not jobs:
    print("  (no failed job without allow_failure: the pipeline failed on a job that has since been retried)")
PY
}

# ---------------------------------------------------------------------------
# watch / land: the one waiter
# ---------------------------------------------------------------------------

verdict() {
  code="$1"; word="$2"; shift 2
  printf 'verdict: %s — MR !%s @ %s: %s\n' "$word" "$IID" "$(short "${head0:-${MR_SHA:-}}")" "$1"
  shift
  for hint in "$@"; do printf '  next: %s\n' "$hint"; done
  exit "$code"
}

PY_MERGE_BASE_ID="$(cat <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["id"])
PY
)"

# Is the head an ancestor of main? A complete clone that holds the head decides with one full fetch of main
# and git. Any other clone (shallow, or missing the head) never fetches: the API's merge base of the head and
# main is the head itself exactly when the head is on main, whatever the caller's clone depth.
on_main_or_verdict() {
  on_main_hint="check network access, or compare by hand: git merge-base --is-ancestor $head0 <main>"
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = false ] && git cat-file -e "$head0^{commit}" 2>/dev/null; then
    git fetch --no-tags -q "$GIT_URL" main 2>/dev/null || verdict 9 ERROR "could not fetch main from $GIT_URL, so I cannot prove the head landed" "$on_main_hint"
    if git merge-base --is-ancestor "$head0" FETCH_HEAD 2>/dev/null; then
      verdict 0 MERGED "merged, and $(short "$head0") is an ancestor of main"
    fi
  else
    mb="$(api GET "/repository/merge_base?refs%5B%5D=$head0&refs%5B%5D=main" 2>"$wdir/api.err" > "$wdir/mb.json" &&
          python3 -I -c "$PY_MERGE_BASE_ID" "$wdir/mb.json" 2>>"$wdir/api.err")" || mb=""
    case "$mb" in
      *[!0-9a-f]* | "") verdict 9 ERROR "could not read the merge base of $(short "$head0") and main from the API, so I cannot prove the head landed" "$on_main_hint" ;;
    esac
    [ "${#mb}" -eq 40 ] || verdict 9 ERROR "the API's merge base of $(short "$head0") and main is not a commit id: $mb" "$on_main_hint"
    # The API answers with the full lower-case id, whatever spelling of the head `--sha` gave.
    case "$mb" in "$(printf '%s' "$head0" | tr 'A-F' 'a-f')"*) [ -z "$head0" ] || verdict 0 MERGED "merged, and $(short "$head0") is an ancestor of main" ;; esac
  fi
  verdict 8 NOT_ON_MAIN "merged, but the head $(short "$head0") is not on main (merge commit ${MR_MERGE_SHA:-unknown})" \
    "a commit pushed after the MR joined the train can miss the merge; re-open the missing commit as a new MR"
}

wait_mr() {
  mode="$1"
  start="$(date +%s)"
  head0="${EXPECT_SHA:-}"
  errs=0; conflict_seen=0; unarmed=0; last=""; prev_green=""; arm_tried=0
  while :; do
    if snapshot; then
      errs=0
      [ -n "$head0" ] || head0="$MR_SHA"
      line="mr $IID: state=$MR_STATE merge=$MR_STATUS armed=$MR_ARMED pipeline=${PL_ID:-none} ${PL_STATUS:-} ${PL_REF:+($PL_REF)} head=$(short "$MR_SHA")"
      if [ "$line" != "$last" ]; then echo "$line"; last="$line"; fi

      case "$MR_STATE" in
        merged)
          if [ "$mode" = land ]; then on_main_or_verdict; fi
          verdict 0 MERGED "merged (merge commit ${MR_MERGE_SHA:-unknown})" ;;
        closed)
          verdict 5 CLOSED "closed without merging" ;;
      esac

      [ "$MR_SHA" = "$head0" ] || verdict 4 HEAD_MOVED "the head moved from $(short "$head0") to $(short "$MR_SHA"); the verdict so far was for the old head" \
        "re-run against the new head: mr.sh $mode --iid $IID"

      if [ "$MR_CONFLICT" = true ] || [ "$MR_STATUS" = conflict ]; then
        conflict_seen=$((conflict_seen + 1))
        [ "$conflict_seen" -lt 2 ] || verdict 2 CONFLICT "the MR conflicts with main (two reads in a row)" \
          "rebase or merge main into the branch, resolve, push, then re-run"
      else
        conflict_seen=0
      fi

      if [ "$mode" = land ] && [ "$MR_DRAFT" = true ]; then
        verdict 6 STUCK "the MR is a draft, so it cannot be merged" "mark it ready, then re-run"
      fi

      fresh=1
      if pipeline_is_for_head; then fresh=0; else fresh=$?; fi

      if [ "$fresh" = 1 ]; then
        # A merged-results or train pipeline for an OLDER head is simply stale until the new one is
        # created, and a long train run must never read as "no pipeline": only the cases that cannot
        # resolve themselves (no pipeline at all, or only a stale branch pipeline) are STUCK.
        case "${PL_REF:-}" in
          */merge | */train) : ;;
          *)
            if [ $(( $(date +%s) - start )) -gt "$NO_PIPELINE_GRACE" ]; then
              verdict 6 STUCK "no pipeline for this head after ${NO_PIPELINE_GRACE}s (newest: ${PL_ID:-none} on ${PL_REF:-?})" \
                "check the workflow rules, or push a new commit"
            fi ;;
        esac
      else
        case "$PL_STATUS" in
          failed)
            echo "pipeline $PL_ID failed:"; print_failed_jobs
            case "$PL_REF" in
              */train) verdict 3 QUEUE_FAILED "the merge-train pipeline $PL_ID failed, so the MR left the train" \
                         "mr.sh jobs --pipeline $PL_ID; mr.sh log --job <id> --tail 60" ;;
            esac
            verdict 1 RED "pipeline $PL_ID failed" "mr.sh jobs --pipeline $PL_ID; mr.sh log --job <id> --tail 60" ;;
          canceled)
            case "$PL_REF" in
              */train) : ;;   # a car restarts its pipeline when the car ahead leaves the train
              *) verdict 1 RED "pipeline $PL_ID was cancelled (infra or a superseded run?)" "rerun the pipeline once before treating it as a real failure" ;;
            esac ;;
          skipped | manual | blocked)
            verdict 6 STUCK "pipeline $PL_ID is $PL_STATUS: it will not progress on its own" "play the manual job or fix the workflow rules" ;;
          success)
            if [ "$mode" = watch ]; then
              if [ "$fresh" = 0 ] || [ "$prev_green" = "$PL_ID" ]; then
                verdict 0 GREEN "pipeline $PL_ID (${PL_REF:-?}) succeeded on this head"
              fi
              prev_green="$PL_ID"   # unverified link to the head: require the same pipeline twice
            else
              # land: green is not the end. The MR must be on the merge train. Arming through push options sets
              # the flag but, once the project enforces trains, never creates a car: the MR then sits green on
              # its merged-results pipeline (ref .../merge) until the API merge call puts it on the train.
              off_train=0
              [ "$MR_ARMED" = true ] || off_train=1
              case "$PL_REF" in */merge) off_train=1 ;; esac
              if [ "$off_train" = 1 ]; then
                unarmed=$((unarmed + 1))
                if have_token && [ "$arm_tried" = 0 ]; then
                  arm_tried=1
                  api PUT "/merge_requests/$IID/merge" --data 'auto_merge=true' >/dev/null 2>&1 || true
                  echo "put it on the merge train via the API (re-reading to verify)"
                  continue
                fi
                if [ "$unarmed" -ge 3 ]; then
                  verdict 6 STUCK "green but not on the merge train, and no token to put it there" \
                    "click 'Add to merge train' in the UI, or set GITLAB_TOKEN_FILE and re-run"
                fi
              else
                unarmed=0
              fi
            fi ;;
        esac
      fi
    else
      errs=$((errs + 1))
      echo "read failed ($errs/10): $(head -c 160 "$wdir/api.err" 2>/dev/null)" >&2
      [ "$errs" -lt 10 ] || verdict 9 ERROR "ten consecutive failed reads" "check network access and the project path ($PROJECT)"
    fi

    [ $(( $(date +%s) - start )) -lt "$TIMEOUT" ] || verdict 7 TIMEOUT "no verdict within ${TIMEOUT}s (state=${MR_STATE:-?}, pipeline=${PL_ID:-none} ${PL_STATUS:-})" \
      "re-run the same command to keep waiting"
    sleep "$INTERVAL"
  done
}

# ---------------------------------------------------------------------------
# open
# ---------------------------------------------------------------------------

cmd_open() {
  branch=""; target=main; title=""; desc=""; land=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --branch) branch="$2"; shift 2 ;;
      --target) target="$2"; shift 2 ;;
      --title) title="$2"; shift 2 ;;
      --description) desc="$2"; shift 2 ;;
      --land) land=1; shift ;;
      --remote) MR_REMOTE="$2"; shift 2 ;;
      --project) PROJECT_FLAG="$2"; shift 2 ;;
      *) die "open: unknown option $1" ;;
    esac
  done
  [ -n "$title" ] || die "open: --title is required"
  [ -n "$branch" ] || branch="$(git symbolic-ref --short HEAD 2>/dev/null)" || die "open: not on a branch; pass --branch"
  [ "$branch" != "$target" ] || die "open: refusing to push $target itself; use a topic branch"
  case "$desc" in *"
"*) die "open: --description must be one line (push options cannot carry newlines); edit the description in the UI" ;; esac
  setup_api
  set -- -o merge_request.create -o "merge_request.target=$target" -o "merge_request.title=$title"
  [ -z "$desc" ] || set -- "$@" -o "merge_request.description=$desc"
  [ "$land" = 0 ] || set -- "$@" -o merge_request.merge_when_pipeline_succeeds -o merge_request.remove_source_branch
  git push "$MR_REMOTE" "$branch" "$@" || die "open: git push failed"
  benc="$(printf '%s' "$branch" | sed 's|/|%2F|g')"
  api GET "/merge_requests?source_branch=$benc&state=opened" > "$wdir/open.json" || die "open: could not read the MR back"
  python3 -I - "$wdir/open.json" "$land" <<'PY' || exit 1
import json, sys
mrs = json.load(open(sys.argv[1]))
if not mrs:
    print("mr.sh: no open MR for this branch after the push. Push options only fire when a push UPDATES the "
          "branch: push a new commit, or open it in the UI.", file=sys.stderr)
    sys.exit(1)
m = max(mrs, key=lambda x: x["iid"])
print("mr: !%s %s" % (m["iid"], m["web_url"]))
if sys.argv[2] == "1":
    print("armed: %s" % ("true" if m.get("merge_when_pipeline_succeeds") else "false (arm it in the UI or re-push)"))
print("next: mr.sh %s --iid %s" % ("land" if sys.argv[2] == "1" else "watch", m["iid"]))
PY
}

# ---------------------------------------------------------------------------
# jobs / log
# ---------------------------------------------------------------------------

cmd_jobs() {
  pid=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --pipeline) pid="$2"; shift 2 ;;
      --project) PROJECT_FLAG="$2"; shift 2 ;;
      *) die "jobs: unknown option $1" ;;
    esac
  done
  case "$pid" in '' | *[!0-9]*) die "jobs: --pipeline needs a numeric id" ;; esac
  setup_api
  api GET "/pipelines/$pid/jobs?per_page=100" > "$wdir/jobs.json" || die "jobs: could not read pipeline $pid"
  python3 -I - "$wdir/jobs.json" <<'PY'
import json, sys
jobs = json.load(open(sys.argv[1]))
order = {"failed": 0, "running": 1, "pending": 2, "created": 3, "manual": 4, "canceled": 5, "skipped": 6, "success": 7}
jobs.sort(key=lambda j: (order.get(j["status"], 8), j["name"]))
for j in jobs:
    note = " allow_failure" if j.get("allow_failure") else ""
    print("%-9s %5ss  %s  #%s%s" % (j["status"], round(j.get("duration") or 0), j["name"], j["id"], note))
PY
}

cmd_log() {
  job=""; tail_n=""; pat=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --job) job="$2"; shift 2 ;;
      --tail) tail_n="$2"; shift 2 ;;
      --grep) pat="$2"; shift 2 ;;
      --project) PROJECT_FLAG="$2"; shift 2 ;;
      *) die "log: unknown option $1" ;;
    esac
  done
  case "$job" in '' | *[!0-9]*) die "log: --job needs a numeric id" ;; esac
  setup_api
  esc="$(printf '\033')"
  "$MR_CURL" -fsSL --max-time 60 "${MR_RAW_BASE:-https://$GL_HOST/$PROJECT/-/jobs}/$job/raw" > "$wdir/trace.raw" || die "log: could not fetch the trace of job $job"
  sed -e "s/${esc}\\[[0-9;]*[A-Za-z]//g" -e 's/^[0-9T:.Z-]* [0-9][0-9][OE][+ ]\{0,1\}//' "$wdir/trace.raw" > "$wdir/trace.txt"
  [ -z "$pat" ] || { grep -E -- "$pat" "$wdir/trace.txt" > "$wdir/trace.f" || true; mv "$wdir/trace.f" "$wdir/trace.txt"; }
  if [ -n "$tail_n" ]; then tail -n "$tail_n" "$wdir/trace.txt"; else cat "$wdir/trace.txt"; fi
}

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------

[ $# -ge 1 ] || usage
sub="$1"; shift
case "$sub" in
  open) cmd_open "$@" ;;
  jobs) cmd_jobs "$@" ;;
  log) cmd_log "$@" ;;
  watch | land | status)
    IID=""; INTERVAL=20; TIMEOUT=""; NO_PIPELINE_GRACE=600; EXPECT_SHA=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --iid) IID="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --no-pipeline-grace) NO_PIPELINE_GRACE="$2"; shift 2 ;;
        --sha) EXPECT_SHA="$2"; shift 2 ;;
        --project) PROJECT_FLAG="$2"; shift 2 ;;
        *) DIE_CODE=9 die "$sub: unknown option $1" ;;
      esac
    done
    case "$IID" in '' | *[!0-9]*) DIE_CODE=9 die "$sub: --iid needs a numeric MR number" ;; esac
    setup_api
    case "$sub" in
      status) TIMEOUT=0; sub=watch ;;
      watch) : "${TIMEOUT:=5400}" ;;
      land) : "${TIMEOUT:=7200}" ;;
    esac
    [ -n "$TIMEOUT" ] || TIMEOUT=5400
    wait_mr "$sub"
    ;;
  -h | --help | help) usage ;;
  *) usage ;;
esac
