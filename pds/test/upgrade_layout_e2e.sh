#!/bin/sh
# shell-because: external-harness — the subject is the built pdsd binary run as a child process over scratch copies of pds/fixtures/layout1/, and the servers it starts are killed by pid; no native test vehicle spawns a binary and holds it
# `pdsd upgrade-layout` through the built binary: the law is that every refusal
# the next start would make for the account is made first, with nothing
# written, and that a run that exits 0 leaves a directory the next start serves.
#
#   1. one row per (entry, shape) cell of the crash matrix's first table in
#      section 12.5: a refused row exits 1 with the stated first stderr line and
#      leaves the tree byte-identical, and its `--plan` refuses in the same
#      words and writes nothing; an exit-0 row's next `pdsd` start LISTENS;
#   2. the second table's changed-input re-runs (interrupt, CHANGE the input,
#      run again): the key restored, the sessions restored, a different
#      handle, the residue directory removed, the key link replaced;
#   3. the hand-composed vintages (sessions in each format, the session secret
#      in each place, a staged event-log entry, operator shapes), each upgraded
#      and served, compared with what the layout-1 reading of the same files
#      says: the secret's source line, the block and blob counts the start
#      reports, the moved files byte for byte;
#   4. `--plan` itself: the matrix's printed sample for the fixture, the
#      finished and the resumed forms, and its usage refusals;
#   5. a kill at every step: the state after each of the plan's eleven steps and
#      inside the ones that make several things (U0 to U11), built by hand, the
#      input changed (a different --handle, the key or a moved entry put back, a
#      residue directory removed), the verb run again, the start checked, and
#      one run more found to be a no-op;
#   6. a real SIGKILL: the verb killed after each of a spread of delays, then
#      the same changed re-run, start and no-op run. The states the kills reach
#      depend on the box's load; the hand-built rows are what cover each step;
#   7. one level down: a symbolic link anywhere beneath blocks/ and blobs/ (a
#      shard directory, a block or blob file, a sidecar, .staging), refused
#      whatever it points at, with the blob's served listing and bytes compared
#      with the layout-1 reading; the shapes the start's sweeps refuse
#      (data/events and the three .staging directories); every name a step
#      writes; the key's and the session secret's own refusals; a DID too long
#      to name a directory; and the lock, read and never taken;
#   8. the owner's rehearsal script (pds/tools/rehearse_upgrade.sh) over a copy
#      of the fixture: it passes, prints no secret, leaves no server and no work
#      directory, ends a failing step with exit 1 and its FAIL line, and refuses
#      to start (exit 2, a reason, nothing written) in each case it names.
#
# Every directory is a copy of the fixture in this script's own mktemp
# directory, every server binds 127.0.0.1 with `--port 0` and no relay, and
# every process the script starts is killed by pid in the exit trap, so it is
# safe beside other gates.
#
# Knobs: PDSD=<binary> grades that binary and skips the build (a prebuilt head
# or a build of an older commit); UPGRADE_HOSTFLAG="" runs the verb without
# --hostname, for a binary that predates the flag. The OLD server is started
# over each vintage's layout-1 copy and its secret line and counts compared
# with the new server's: LAYOUT1_PDSD=<layout-1 binary> names it, else it is
# built from the commit LAYOUT1_COMMIT (default 61784331a); where that commit
# is absent the layout-1 rows are skipped and the last lines say how many.
set -u

ROOT=${MEDAKA_ROOT:?set MEDAKA_ROOT to the repo root}
MEDAKA=${MEDAKA:-"$ROOT/medaka"}
FIXTURE="$ROOT/pds/fixtures/layout1"
MATRIX="$ROOT/docs/design/ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md"
DID='did:plc:rehearsallayoutone0001'
HANDLE='rehearsal.test'
HOST='pds.rehearsal.test'
REV='3n2jg4jnze222'
if [ -z "${UPGRADE_HOSTFLAG+x}" ]; then HOSTFLAG="--hostname $HOST"; else HOSTFLAG=$UPGRADE_HOSTFLAG; fi
VDID=$DID
VHANDLE=$HANDLE

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pds-upgrade-e2e.XXXXXX")
OUT="$WORK/o"
PIDS="$WORK/pids"
QUEUE="$WORK/queue"
mkdir -p "$OUT" "$WORK/t" "$WORK/ext" "$WORK/l1"
: > "$PIDS"
: > "$QUEUE"

cleanup() {
  while read -r pid; do
    kill "$pid" 2>/dev/null || true
  done < "$PIDS"
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

START_TIME=$(date +%s)

die() {
  echo "FAIL: $1" >&2
  exit 1
}

[ -d "$FIXTURE" ] || die "missing fixture $FIXTURE"

# ── portability: dash, Linux and macOS ──────────────────────────────────────
if command -v timeout >/dev/null 2>&1; then
  run_t() { timeout "$@"; }
else
  run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
fi
if stat -c %a / >/dev/null 2>&1; then
  stat_list() { find . -exec stat -c '%n %a %F' {} +; }
else
  stat_list() { find . -exec stat -f '%N %Lp %HT' {} +; }
fi
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
if command -v sha256sum >/dev/null 2>&1; then SHA='sha256sum'; else SHA='shasum -a 256'; fi

# A digest of a tree: every path with its type and mode, every regular file's
# content, every link's target. `.lock` is NOT excluded: a refusal made before
# the lock must not have created it.
tree_digest() {
  ( cd "$1" || exit 1
    {
      stat_list | LC_ALL=C sort
      echo '--'
      find . -type f -exec $SHA {} + | LC_ALL=C sort
      echo '--'
      find . -type l -exec sh -c 'for p; do printf "%s -> %s\n" "$p" "$(readlink "$p")"; done' sh {} + | LC_ALL=C sort
    } | $SHA | cut -c1-16 )
}

# ── the binary under test ───────────────────────────────────────────────────
if [ -z "${PDSD:-}" ]; then
  [ -x "$MEDAKA" ] || die "build medaka first (missing $MEDAKA)"
  # Stamped as a deployed pdsd is, as serve_e2e builds it.
  MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$ROOT/pds/serve.mdk" \
    -o "$WORK/pdsd" --stamp-build > "$WORK/build.log" 2>&1 || {
    cat "$WORK/build.log" >&2
    die 'native serve.mdk build failed'
  }
  PDSD="$WORK/pdsd"
fi
[ -x "$PDSD" ] || die "PDSD is not executable: $PDSD"

# The layout-1 server, for the rows that compare the old reading with the new:
# LAYOUT1_PDSD names it, else it is built from the commit that last wrote
# layout 1 (LAYOUT1_COMMIT overrides it, and a commit this checkout lacks, as
# a shallow clone does, skips the layout-1 rows and says how many). A build
# that fails is a failure, not a skip.
LAYOUT1_COMMIT=${LAYOUT1_COMMIT:-61784331a}
L1_SKIPPED=0
if [ -z "${LAYOUT1_PDSD:-}" ] && git -C "$ROOT" cat-file -e "$LAYOUT1_COMMIT^{commit}" 2> /dev/null; then
  mkdir -p "$WORK/l1src"
  git -C "$ROOT" archive "$LAYOUT1_COMMIT" pds stdlib runtime | tar -x -C "$WORK/l1src" || die "cannot archive $LAYOUT1_COMMIT"
  MEDAKA_ROOT="$WORK/l1src" MEDAKA_STRICT=1 "$MEDAKA" build "$WORK/l1src/pds/serve.mdk" \
    -o "$WORK/pdsd-l1" > "$WORK/build-l1.log" 2>&1 || {
    cat "$WORK/build-l1.log" >&2
    die "the layout-1 pdsd (commit $LAYOUT1_COMMIT) did not build"
  }
  LAYOUT1_PDSD="$WORK/pdsd-l1"
fi

# ── the row bookkeeping ─────────────────────────────────────────────────────
CASES=0
FAILED=0
FAILED_ROWS=''
SEC=''
SEC_CASES=0
ROW=''
ROWBAD=0
TN=0
T=''
SEC_LINES=''

section() {
  section_end
  SEC=$1
  SEC_CASES=0
}
section_end() {
  [ -n "$SEC" ] && SEC_LINES="$SEC_LINES$SEC: $SEC_CASES rows
"
  return 0
}
row_start() {
  ROW=$1
  ROWBAD=0
}
row_fail() {
  ROWBAD=1
  printf 'FAIL %s: %s\n' "$ROW" "$1" >&2
}
row_end() {
  CASES=$((CASES + 1))
  SEC_CASES=$((SEC_CASES + 1))
  if [ "$ROWBAD" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    FAILED_ROWS="$FAILED_ROWS  $ROW
"
  fi
}

first_line() { head -n 1 "$1" 2>/dev/null; }
cut200() { cut -c1-200; }

# A copy of the layout-1 fixture, modes as the layout-1 server leaves them.
new_tree() {
  TN=$((TN + 1))
  T="$WORK/t/$TN"
  mkdir -p "$T"
  cp -R "$FIXTURE/." "$T"
  chmod -R go-rwx "$T"
  chmod -R u+rwX "$T"
}

# verb DIR OUTBASE [extra args]: `pdsd upgrade-layout` in DIR, bounded by 20 s.
# VRC is the exit code, with the macOS shim's 142 read as timeout's 124.
verb() {
  vd=$1
  vo=$2
  shift 2
  ( cd "$vd" && run_t 20 "$PDSD" upgrade-layout --did "$VDID" --handle "$VHANDLE" $HOSTFLAG "$@" ) \
    < /dev/null > "$vo.out" 2> "$vo.err"
  VRC=$?
  [ "$VRC" = 142 ] && VRC=124
  return 0
}

KEYHEX=$(tr -d '\n' < "$FIXTURE/secrets/key.hex")
TOKENHEX=$(tr -d '\n' < "$FIXTURE/secrets/token.hex")

# No output of the verb or of --plan carries the key or the token secret.
no_secret_in() {
  for nf in "$@"; do
    grep -F -q -- "$KEYHEX" "$nf" 2>/dev/null && row_fail "$nf prints the signing key"
    grep -F -q -- "$TOKENHEX" "$nf" 2>/dev/null && row_fail "$nf prints the session-token secret"
  done
  return 0
}

# ── servers: started in batches, killed by pid ──────────────────────────────
QN=0
DRAIN=0
STARTS=0

# queue_before DIR reads, before the upgrade, the counts of blocks and blobs
# the layout-1 reading of DIR finds; queue_after DIR [SECRET_LINE_FRAGMENT
# [OLDOUT]] queues the next start, which must LISTEN and report those counts.
queue_before() {
  QB_BLOCKS=$(find "$1/data/" -type f -path '*/blocks/*' 2>/dev/null | wc -l | tr -d ' ')
  QB_BLOBS=$(find "$1/data/" -type f -path '*/blobs/*' ! -name '*.mime' 2>/dev/null | wc -l | tr -d ' ')
}
queue_after() {
  printf '%s|%s|%s|%s|%s|%s\n' "$ROW" "$1" "${2:-}" "${3:-}" "$QB_BLOCKS" "$QB_BLOBS" >> "$QUEUE"
  QN=$((QN + 1))
  if [ "$QN" -ge 12 ]; then drain_starts; fi
}

# A child that has exited and not been waited for is a zombie, which
# `kill -0` still reaches.
alive() {
  as=$(ps -p "$1" -o stat= 2>/dev/null) || return 1
  case "$as" in '' | Z*) return 1 ;; esac
  return 0
}

reap() {
  kill "$1" 2>/dev/null
  r=0
  while [ "$r" -lt 50 ] && alive "$1"; do
    r=$((r + 1))
    sleep 0.1
  done
  kill -9 "$1" 2>/dev/null
  wait "$1" 2>/dev/null
  return 0
}

drain_starts() {
  [ -s "$QUEUE" ] || return 0
  keep_row=$ROW
  keep_bad=$ROWBAD
  DRAIN=$((DRAIN + 1))
  runq="$WORK/run.$DRAIN"
  : > "$runq"
  i=0
  while IFS='|' read -r qrow qd qsec qold qblocks qblobs; do
    i=$((i + 1))
    so="$OUT/start.$DRAIN.$i"
    ( cd "$qd" && exec "$PDSD" --hostname "$HOST" --port 0 ) < /dev/null > "$so.out" 2> "$so.err" &
    pid=$!
    echo "$pid" >> "$PIDS"
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$qrow" "$qd" "$qsec" "$qold" "$qblocks" "$qblobs" "$so" "$pid" >> "$runq"
  done < "$QUEUE"
  : > "$QUEUE"
  QN=0
  # The start waits out the previous holder's lock (about 3 s): wait for the
  # listening line and the stats line that follows it, at most 60 s.
  w=0
  while [ "$w" -lt 300 ]; do
    pending=0
    while IFS='|' read -r qrow qd qsec qold qblocks qblobs so pid; do
      if alive "$pid" && ! { grep -q 'serve: listening on' "$so.out" 2>/dev/null && grep -q 'serve: stats account' "$so.out" 2>/dev/null; }; then
        pending=$((pending + 1))
      fi
    done < "$runq"
    [ "$pending" -eq 0 ] && break
    w=$((w + 1))
    sleep 0.2
  done
  while IFS='|' read -r qrow qd qsec qold qblocks qblobs so pid; do
    reap "$pid"
    STARTS=$((STARTS + 1))
    ROW="$qrow (start)"
    ROWBAD=0
    grep -q 'serve: listening on' "$so.out" 2>/dev/null || row_fail "the next start does not listen: $(first_line "$so.err" | cut200) / $(tail -n 1 "$so.out" | cut200)"
    grep -F -q 'relay=no' "$so.out" 2>/dev/null || row_fail "the start does not say relay=no"
    grep -F -q 'accounts=1' "$so.out" 2>/dev/null || row_fail "the start does not host one account"
    if [ -n "$qsec" ]; then
      grep -F -q -- "serve: session-token secret: $qsec" "$so.out" 2>/dev/null || row_fail "secret line is not [$qsec]: $(grep 'session-token secret' "$so.out" | cut200)"
    fi
    grep -F -q "rev=$REV blocks=$qblocks blobs=$qblobs" "$so.out" 2>/dev/null || row_fail "stats differ from the layout-1 reading (rev=$REV blocks=$qblocks blobs=$qblobs): $(grep 'stats account' "$so.out" | cut200)"
    if [ -n "$qold" ]; then
      L1_COMPARED=$((L1_COMPARED + 1))
      if [ "$(grep 'session-token secret' "$qold")" != "$(grep 'session-token secret' "$so.out")" ]; then
        row_fail "the layout-1 server's secret line differs: $(grep 'session-token secret' "$qold") / $(grep 'session-token secret' "$so.out")"
      fi
      if [ "$(grep 'serve: stats' "$qold" | sed 's/.*rev=/rev=/')" != "$(grep 'stats account' "$so.out" | sed 's/.*rev=/rev=/')" ]; then
        row_fail "the layout-1 server's repository counts differ"
      fi
    fi
    row_end_quiet
  done < "$runq"
  ROW=$keep_row
  ROWBAD=$keep_bad
  return 0
}

# A start's own assertions are not a new row of the table: they close the row
# that queued them, so a failure is charged to its name.
row_end_quiet() {
  if [ "$ROWBAD" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    FAILED_ROWS="$FAILED_ROWS  $ROW
"
  fi
}

# layout1_serves DIR: when LAYOUT1_PDSD names the layout-1 server, start it
# over a copy of DIR, which is still layout 1, and keep its output in OLDOUT.
OLDOUT=''
L1_STARTED=0
L1_COMPARED=0
layout1_serves() {
  OLDOUT=''
  # A half-upgraded directory is one the layout-1 server refuses by design.
  [ -e "$1/data/head" ] && [ -e "$1/secrets/key.hex" ] || return 0
  if [ -z "${LAYOUT1_PDSD:-}" ]; then
    L1_SKIPPED=$((L1_SKIPPED + 1))
    return 0
  fi
  lc="$WORK/l1/$TN"
  rm -rf "$lc"
  cp -R "$1" "$lc"
  lo="$OUT/old.$TN"
  ( cd "$lc" && exec "$LAYOUT1_PDSD" --did "$DID" --handle "$HANDLE" --hostname "$HOST" --port 0 ) < /dev/null > "$lo.out" 2> "$lo.err" &
  lpid=$!
  echo "$lpid" >> "$PIDS"
  lw=0
  while [ "$lw" -lt 150 ] && alive "$lpid" && ! { grep -q 'serve: listening on' "$lo.out" 2>/dev/null && grep -q 'serve: stats' "$lo.out" 2>/dev/null; }; do
    lw=$((lw + 1))
    sleep 0.1
  done
  reap "$lpid"
  grep -q 'serve: listening on' "$lo.out" 2>/dev/null || row_fail "the layout-1 server does not serve this directory: $(first_line "$lo.err" | cut200)"
  OLDOUT="$lo.out"
  L1_STARTED=$((L1_STARTED + 1))
  return 0
}

# ── the two kinds of verdict ────────────────────────────────────────────────
# check_refused DIR FRAGMENT: exit 1, FRAGMENT in the first stderr line, the
# tree byte-identical; `--plan` refuses in the run's words and writes nothing.
check_refused() {
  cd0=$(tree_digest "$1")
  cb="$OUT/r$TN"
  verb "$1" "$cb"
  [ "$VRC" = 1 ] || row_fail "exit $VRC, want 1: $(first_line "$cb.err" | cut200)"
  first_line "$cb.err" | grep -F -q -- "$2" || row_fail "first stderr line lacks [$2]: $(first_line "$cb.err" | cut200)"
  [ "$(tree_digest "$1")" = "$cd0" ] || row_fail "a refused run changed the tree"
  verb "$1" "$cb.plan" --plan
  [ "$VRC" = 1 ] || row_fail "--plan exit $VRC, want 1: $(first_line "$cb.plan.err" | cut200)"
  cw=$(first_line "$cb.err" | sed 's/^upgrade-layout: //')
  cg=$(first_line "$cb.plan.err" | sed 's/^upgrade-layout --plan: //')
  [ "$cw" = "$cg" ] || row_fail "--plan words differ from the run's: [$cg]"
  [ "$(tree_digest "$1")" = "$cd0" ] || row_fail "--plan changed the tree"
  no_secret_in "$cb.out" "$cb.err" "$cb.plan.out" "$cb.plan.err"
  return 0
}

# check_upgraded DIR [SECRET_FRAGMENT]: `--plan` writes nothing and exits 0,
# the run exits 0 in as many steps as the plan listed, the tree changed, and
# the next start (queued) listens.
check_upgraded() {
  cd0=$(tree_digest "$1")
  cb="$OUT/u$TN"
  queue_before "$1"
  layout1_serves "$1"
  verb "$1" "$cb.plan" --plan
  [ "$VRC" = 0 ] || row_fail "--plan exit $VRC, want 0: $(first_line "$cb.plan.err" | cut200)"
  [ "$(tree_digest "$1")" = "$cd0" ] || row_fail "--plan changed the tree"
  cplanned=$(sed -n 's/.*takes \([0-9][0-9]*\) step.*/\1/p' "$cb.plan.out" | head -n 1)
  verb "$1" "$cb"
  [ "$VRC" = 0 ] || row_fail "exit $VRC, want 0: $(first_line "$cb.err" | cut200)"
  cran=$(sed -n 's/.* in \([0-9][0-9]*\) step.*/\1/p' "$cb.out" | head -n 1)
  [ -n "$cplanned" ] && [ "$cplanned" = "$cran" ] || row_fail "--plan said [$cplanned] steps, the run did [$cran]"
  [ "$(tree_digest "$1")" != "$cd0" ] || row_fail "exit 0 and the tree is unchanged"
  no_secret_in "$cb.out" "$cb.err" "$cb.plan.out" "$cb.plan.err"
  queue_after "$1" "${2:-}" "$OLDOUT"
  return 0
}

# ── planting a shape ────────────────────────────────────────────────────────
# plant TREE ENTRY SHAPE: 1 when the shape does not apply to the entry.
plant() {
  pr=$1
  pe=$2
  ps=$3
  pb=$(basename "$pe")
  pp=$(dirname "$pr/$pe")
  px="$WORK/ext/$TN.$pb"
  case "$ps" in
    rel-link) mv "$pr/$pe" "$pp/$pb.real"; ln -s "$pb.real" "$pr/$pe" ;;
    abs-link) mv "$pr/$pe" "$pp/$pb.real"; ln -s "$pp/$pb.real" "$pr/$pe" ;;
    link-out) mv "$pr/$pe" "$px"; ln -s "$px" "$pr/$pe" ;;
    dangling) rm -rf "$pr/$pe"; ln -s "$pp/nowhere.$pb" "$pr/$pe" ;;
    fifo) rm -rf "$pr/$pe"; mkfifo -m 600 "$pr/$pe" ;;
    fifo644) rm -rf "$pr/$pe"; mkfifo -m 644 "$pr/$pe" ;;
    wrongkind)
      if [ -d "$pr/$pe" ]; then
        rm -rf "$pr/$pe"
        printf 'x\n' > "$pr/$pe"
        chmod 600 "$pr/$pe"
      else
        rm -f "$pr/$pe"
        mkdir -m 700 "$pr/$pe"
      fi ;;
    hardlink)
      [ -d "$pr/$pe" ] && return 1
      ln "$pr/$pe" "$px" ;;
    *) die "unknown shape $ps" ;;
  esac
  return 0
}

# t1 ENTRY SHAPE RC FRAGMENT [file|dir]: one cell of the first table. The
# optional fifth argument creates the entry first (the ones a layout-1
# directory does not hold).
t1() {
  row_start "T1 $1 $2"
  new_tree
  [ -n "${T1_PRE:-}" ] && mkdir -p -m 700 "$T/$T1_PRE"
  case "${5:-}" in
    file) printf 'torn' > "$T/$1"; chmod 600 "$T/$1" ;;
    dir) mkdir -m 700 "$T/$1" ;;
  esac
  if plant "$T" "$1" "$2"; then
    if [ "$3" = 0 ]; then check_upgraded "$T"; else check_refused "$T" "$4"; fi
    row_end
  fi
}

# ════════════════════════════════════════════════════════════════════════════
section 'table 1, the six entries'
for e in head credential sessions preferences; do
  for s in rel-link abs-link link-out dangling fifo wrongkind hardlink; do
    case "$s" in
      rel-link | abs-link) t1 "data/$e" "$s" 1 "data/$e is a symbolic link" ;;
      link-out | dangling) t1 "data/$e" "$s" 1 "data/$e is listed but cannot be examined" ;;
      fifo) t1 "data/$e" "$s" 1 "data/$e is not a regular file" ;;
      wrongkind) t1 "data/$e" "$s" 1 "data/$e is a directory, and a regular file is read there" ;;
      hardlink) t1 "data/$e" "$s" 0 '' ;;
    esac
  done
done
for e in blocks blobs; do
  for s in rel-link abs-link link-out dangling fifo wrongkind hardlink; do
    case "$s" in
      rel-link | abs-link) t1 "data/$e" "$s" 1 "data/$e is a symbolic link" ;;
      link-out | dangling) t1 "data/$e" "$s" 1 "data/$e is listed but cannot be examined" ;;
      fifo | wrongkind) t1 "data/$e" "$s" 1 "data/$e is not a directory" ;;
      hardlink) t1 "data/$e" "$s" 0 '' ;;
    esac
  done
done
drain_starts

section 'table 1, the key'
t1 secrets/key.hex rel-link 1 'secrets/key.hex is a symbolic link'
t1 secrets/key.hex abs-link 1 'secrets/key.hex is a symbolic link'
t1 secrets/key.hex link-out 1 'secrets/key.hex is a symbolic link'
t1 secrets/key.hex dangling 1 'secrets/key.hex cannot be examined'
t1 secrets/key.hex fifo 1 'secrets/key.hex is not a regular file'
t1 secrets/key.hex fifo644 1 'secrets/key.hex is not a regular file'
t1 secrets/key.hex wrongkind 1 'secrets/key.hex is not a regular file'
t1 secrets/key.hex hardlink 0 ''
row_start 'T1 secrets/key.hex mode 0644'
new_tree
chmod 644 "$T/secrets/key.hex"
check_refused "$T" 'signing key secrets/key.hex is mode 0644'
row_end
row_start 'T1 secrets/key.hex absent'
new_tree
rm "$T/secrets/key.hex"
check_refused "$T" 'no signing key at secrets/key.hex'
row_end
drain_starts

section 'table 1, residue, accounts and the directories'
for f in head.tmp credential.tmp preferences.tmp sessions.tmp; do
  t1 "data/$f" wrongkind 1 "data/$f is a directory where an interrupted replace leaves a staged file" file
  t1 "data/$f" hardlink 0 '' file
done
for s in abs-link link-out dangling fifo; do
  t1 data/head.tmp "$s" 0 '' file
done
t1 data/accounts rel-link 0 '' dir
t1 data/accounts abs-link 0 '' dir
t1 data/accounts link-out 1 'data/accounts cannot be examined' dir
t1 data/accounts dangling 1 'data/accounts cannot be examined' dir
t1 data/accounts fifo 1 'data/accounts is not a directory' dir
t1 data/accounts wrongkind 1 'data/accounts is not a directory' dir
t1 secrets/accounts abs-link 0 '' dir
t1 secrets/accounts link-out 0 '' dir
t1 secrets/accounts dangling 1 'secrets/accounts/ cannot be examined' dir
t1 secrets/accounts fifo 1 'secrets/accounts/ cannot be examined' dir
t1 secrets/accounts wrongkind 1 'secrets/accounts/ cannot be examined' dir
drain_starts

# data/, secrets/ and events/ as a mount or an operator's link.
row_start 'T1 secrets dangling'
new_tree
rm -rf "$T/secrets"
ln -s "$T/nowhere" "$T/secrets"
check_refused "$T" 'outside the granted authority'
row_end
for s in file fifo; do
  row_start "T1 secrets $s"
  new_tree
  rm -rf "$T/secrets"
  if [ "$s" = fifo ]; then mkfifo -m 600 "$T/secrets"; else printf x > "$T/secrets"; fi
  check_refused "$T" 'secrets is not a directory'
  row_end
done
row_start 'T1 secrets rel-link-in'
new_tree
mv "$T/secrets" "$T/secrets.real"
ln -s secrets.real "$T/secrets"
check_upgraded "$T"
row_end
row_start 'T1 secrets link-out'
new_tree
mv "$T/secrets" "$WORK/ext/secrets.$TN"
ln -s "$WORK/ext/secrets.$TN" "$T/secrets"
check_upgraded "$T"
row_end
row_start 'T1 data rel-link-in'
new_tree
mv "$T/data" "$T/data.real"
ln -s data.real "$T/data"
check_upgraded "$T"
row_end
row_start 'T1 data link-out'
new_tree
mv "$T/data" "$WORK/ext/data.$TN"
ln -s "$WORK/ext/data.$TN" "$T/data"
check_upgraded "$T"
row_end
row_start 'T1 data dangling'
new_tree
rm -rf "$T/data"
ln -s "$T/nowhere" "$T/data"
check_refused "$T" 'data/ is outside the granted authority'
row_end
drain_starts

section 'table 1, password, the event log and the tombstones'
for s in file link-out dangling fifo wrongkind; do
  row_start "T1 secrets/password $s"
  new_tree
  case "$s" in
    file) printf pw > "$T/secrets/password" ;;
    link-out) printf pw > "$WORK/ext/pw.$TN"; ln -s "$WORK/ext/pw.$TN" "$T/secrets/password" ;;
    dangling) ln -s "$T/nowhere" "$T/secrets/password" ;;
    fifo) mkfifo -m 600 "$T/secrets/password" ;;
    wrongkind) mkdir -m 700 "$T/secrets/password" ;;
  esac
  check_refused "$T" 'secrets/password is still present beside the credential'
  row_end
done
row_start 'T1 secrets/accounts/<did>/password'
new_tree
mkdir -p -m 700 "$T/secrets/accounts/$DID"
printf 'pw\n' > "$T/secrets/accounts/$DID/password"
chmod 600 "$T/secrets/accounts/$DID/password"
check_refused "$T" "secrets/accounts/$DID/password is present beside the credential"
row_end
for s in link-out dangling fifo wrongkind; do
  case "$s" in
    link-out | dangling) f='data/events/.last is listed but cannot be examined' ;;
    fifo) f='data/events/.last is not a regular file' ;;
    wrongkind) f='data/events/.last is a directory' ;;
  esac
  row_start "T1 data/events/.last $s"
  new_tree
  plant "$T" data/events/.last "$s"
  check_refused "$T" "$f"
  row_end
done
row_start 'T1 data/events/.last absent'
new_tree
rm "$T/data/events/.last"
check_refused "$T" 'events/.last does not count'
row_end
row_start 'T1 data/events/.last garbage'
new_tree
printf zz > "$T/data/events/.last"
check_refused "$T" 'last-entry pointer is not a sequence number'
row_end
row_start 'T1 data/events link-out'
new_tree
plant "$T" data/events link-out
check_refused "$T" 'data/events is listed but cannot be examined'
row_end
row_start 'T1 data/events rel-link-in'
new_tree
plant "$T" data/events rel-link
check_upgraded "$T"
row_end
row_start 'T1 data/accounts/.deleted directory'
new_tree
mkdir -m 700 "$T/data/accounts" "$T/data/accounts/.deleted"
check_refused "$T" 'data/accounts/.deleted holds tombstones'
row_end
row_start 'T1 data/accounts/.deleted file'
new_tree
mkdir -m 700 "$T/data/accounts"
printf x > "$T/data/accounts/.deleted"
check_refused "$T" 'data/accounts/.deleted holds tombstones'
row_end
row_start 'T1 secrets/accounts/.deleted'
new_tree
mkdir -m 700 "$T/secrets/accounts" "$T/secrets/accounts/.deleted"
check_refused "$T" 'already hold .deleted'
row_end
row_start 'T1 data/accounts/.staging'
new_tree
mkdir -m 700 "$T/data/accounts" "$T/data/accounts/.staging"
check_upgraded "$T"
row_end
row_start 'T1 foreign DID in accounts'
new_tree
mkdir -m 700 "$T/data/accounts" "$T/data/accounts/did:plc:someoneelse"
check_refused "$T" 'already hold did:plc:someoneelse'
row_end
drain_starts

section 'admission: what the next start would refuse'
row_start 'UG15 credential mode 0644'
new_tree
chmod 644 "$T/data/credential"
check_refused "$T" "credential data/credential is mode 0644"
row_end
row_start 'UG16 sessions mode 0644'
new_tree
chmod 644 "$T/data/sessions"
check_refused "$T" 'sessions file data/sessions is mode 0644'
row_end
row_start 'UG16 preferences not JSON'
new_tree
printf 'not json' > "$T/data/preferences"
check_refused "$T" "refuse the account's preferences"
row_end
row_start 'UG16 blob that is not its CID'
new_tree
for f in "$T"/data/blobs/*/*; do
  case "$f" in *.mime) ;; *) printf x >> "$f" ;; esac
done
check_refused "$T" "refuse the account's blobs"
row_end
row_start 'UG8 token.hex mode 0644'
new_tree
chmod 644 "$T/secrets/token.hex"
check_refused "$T" 'session-token secret secrets/token.hex is mode 0644'
row_end
row_start 'UG8 token.hex constant'
new_tree
printf '%064d\n' 0 > "$T/secrets/token.hex"
check_refused "$T" 'is a constant or near-constant'
row_end
row_start 'UG17 session-secret mode 0644, no token.hex'
new_tree
mv "$T/secrets/token.hex" "$T/data/session-secret"
chmod 644 "$T/data/session-secret"
check_refused "$T" 'session-token secret data/session-secret is mode 0644'
row_end
row_start 'UG14 password beside the credential, per account'
new_tree
mkdir -p -m 700 "$T/secrets/accounts/$DID"
printf 'pw\n' > "$T/secrets/accounts/$DID/password"
chmod 600 "$T/secrets/accounts/$DID/password"
check_refused "$T" 'is present beside the credential, or cannot be examined'
row_end
row_start 'UG5 did:web in the wrong case'
new_tree
VDID='did:web:PDS.rehearsal.test'
check_refused "$T" 'name the same did:web host in different case'
VDID=$DID
row_end
row_start 'PL6 no --hostname'
new_tree
SAVEFLAG=$HOSTFLAG
HOSTFLAG=''
check_refused "$T" 'missing required flag --hostname'
HOSTFLAG=$SAVEFLAG
row_end
# The ordering row: the last entry (`credential`) is the bad one while the
# key, `head` and the other five entries still have moves pending.
row_start 'ORDER bad last entry, moves pending in the first'
new_tree
rm -rf "$T/data/credential"
mkdir -m 700 "$T/data/credential"
check_refused "$T" 'data/credential is a directory, and a regular file is read there'
row_end
row_start 'ORDER bad last residue, moves pending in the first'
new_tree
mkdir -m 700 "$T/data/sessions.tmp"
check_refused "$T" 'data/sessions.tmp is a directory'
row_end

# ── one level down: what the rename carries, and what the start's sweeps read ─
# The blob the fixture holds, as the layout-1 server serves it. A relative link
# inside `blocks/` or `blobs/` is read through by the layout-1 server; the
# rename moves its directory one level deeper and the link then points at
# nothing, so the verb refuses every link beneath the two directories.
BLOBCID='bafkreiclbhaa4nszqwkm6rxowwwigpufgnhcndts5rlq4o7ow4qhwfnffa'
BLOCKFILE=01711220b46d5a78a428d403620e6086682f3cbbfe1024a4b61950415ac9f868c80e924e
BLOBFILE=015512204b09c00e36598594cf46eeb5ac833e85334e268e72ec570e3beeb7207b15a528

# serve_get DIR OUTBASE BIN ARGS...: start BIN with ARGS and --port 0 in DIR,
# fetch what the server lists and serves for the fixture's blob, and stop it.
# OUTBASE.list is the listBlobs body, OUTBASE.hdr and OUTBASE.body the getBlob
# answer.
serve_get() {
  sd=$1
  so=$2
  sb=$3
  shift 3
  ( cd "$sd" && exec "$sb" "$@" --port 0 ) < /dev/null > "$so.out" 2> "$so.err" &
  spid=$!
  echo "$spid" >> "$PIDS"
  sw=0
  sport=''
  while [ "$sw" -lt 400 ] && alive "$spid"; do
    sport=$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$so.out" 2> /dev/null | head -n 1)
    [ -n "$sport" ] && break
    sw=$((sw + 1))
    sleep 0.1
  done
  : > "$so.list"
  : > "$so.hdr"
  : > "$so.body"
  if [ -n "$sport" ]; then
    curl -sS --max-time 10 "http://127.0.0.1:$sport/xrpc/com.atproto.sync.listBlobs?did=$DID" > "$so.list" 2> /dev/null
    curl -sS --max-time 10 -D "$so.hdr" "http://127.0.0.1:$sport/xrpc/com.atproto.sync.getBlob?did=$DID&cid=$BLOBCID" > "$so.body" 2> /dev/null
  fi
  reap "$spid"
  return 0
}

# blob_served OUTBASE: what a server over the fixture's blob answered is the
# blob: it is listed, and getBlob returns its bytes and its content type.
blob_served() {
  grep -F -q "$BLOBCID" "$1.list" || row_fail "listBlobs does not list the blob: $(head -c 200 "$1.list")"
  tr -d '\r' < "$1.hdr" | grep -i -q '^content-type: text/plain' || row_fail "getBlob content-type: $(tr -d '\r' < "$1.hdr" | head -n 3 | tr '\n' ' ' | cut200)"
  grep -F -q 'rehearsal blob bytes: 0123456789abcdef' "$1.body" || row_fail "getBlob body: $(head -c 100 "$1.body")"
}

# t1in ENTRY SHAPE RC FRAGMENT [file|dir]: a cell of `t1` for an entry beneath
# blocks/ or blobs/. `rel-up` moves the entry to data/ and links to it
# relatively, as an operator who keeps a shard elsewhere does.
t1in() {
  row_start "LINK $1 $2"
  new_tree
  case "${5:-}" in
    dir) mkdir -m 700 "$T/$1" ;;
  esac
  if [ "$2" = rel-up ]; then
    ru_name=$(basename "$1")
    ru_depth=$(dirname "${1#data/}" | tr -cd '/' | wc -c | tr -d ' ')
    ru_up=''
    ru_i=0
    while [ "$ru_i" -le "$ru_depth" ]; do
      ru_up="../$ru_up"
      ru_i=$((ru_i + 1))
    done
    mv "$T/$1" "$T/data/up.$ru_name"
    ln -s "${ru_up}up.$ru_name" "$T/$1"
    layout1_serves "$T"
  elif ! plant "$T" "$1" "$2"; then
    return 0
  fi
  if [ "$3" = 0 ]; then check_upgraded "$T"; else check_refused "$T" "$4"; fi
  row_end
}

section 'one level down: links beneath blocks/ and blobs/, and the start sweeps'
for e in "data/blocks/b4" "data/blocks/b4/$BLOCKFILE" "data/blobs/4b" "data/blobs/4b/$BLOBFILE" "data/blobs/4b/$BLOBFILE.mime" data/blocks/.staging data/blobs/.staging; do
  case "$e" in
    */.staging) kind=dir ;;
    *) kind='' ;;
  esac
  for s in rel-up rel-link abs-link link-out dangling; do
    case "$s" in
      rel-up | rel-link | abs-link) t1in "$e" "$s" 1 "$e is a symbolic link" $kind ;;
      link-out | dangling) t1in "$e" "$s" 1 "$e is listed but cannot be examined" $kind ;;
    esac
  done
done
drain_starts

# The S0 shape end to end: the layout-1 server serves a blob whose sidecar is a
# relative link up; the verb refuses; the operator puts the real file in place
# of the link (the remedy the refusal names), and the re-run's start serves the
# same listing, bytes and content type the layout-1 server did.
row_start 'LINK a blob sidecar link is refused, then replaced by the file, and the blob is served as before'
new_tree
mv "$T/data/blobs/4b/$BLOBFILE.mime" "$T/data/mime.real"
ln -s ../../mime.real "$T/data/blobs/4b/$BLOBFILE.mime"
if [ -n "${LAYOUT1_PDSD:-}" ]; then
  cp -R "$T" "$WORK/l1/s0"
  serve_get "$WORK/l1/s0" "$OUT/s0.old" "$LAYOUT1_PDSD" --did "$DID" --handle "$HANDLE" --hostname "$HOST"
  blob_served "$OUT/s0.old"
else
  L1_SKIPPED=$((L1_SKIPPED + 1))
fi
check_refused "$T" "data/blobs/4b/$BLOBFILE.mime is a symbolic link"
rm "$T/data/blobs/4b/$BLOBFILE.mime"
cp -p "$T/data/mime.real" "$T/data/blobs/4b/$BLOBFILE.mime"
rm "$T/data/mime.real"
verb "$T" "$OUT/s0.run"
[ "$VRC" = 0 ] || row_fail "the re-run exits $VRC: $(first_line "$OUT/s0.run.err" | cut200)"
serve_get "$T" "$OUT/s0.new" "$PDSD" --hostname "$HOST"
blob_served "$OUT/s0.new"
if [ -n "${LAYOUT1_PDSD:-}" ]; then
  cmp -s "$OUT/s0.old.list" "$OUT/s0.new.list" || row_fail 'listBlobs differs from the layout-1 reading'
  cmp -s "$OUT/s0.old.body" "$OUT/s0.new.body" || row_fail 'getBlob bytes differ from the layout-1 reading'
  [ "$(tr -d '\r' < "$OUT/s0.old.hdr" | grep -i '^content-type:')" = "$(tr -d '\r' < "$OUT/s0.new.hdr" | grep -i '^content-type:')" ] || row_fail 'getBlob content type differs from the layout-1 reading'
fi
row_end

# The order: the link is in the LAST shard of blocks/ while the key and the
# credential still have moves pending, so a refusal discovered late has
# nothing written before it; the real file then converges and the start serves.
row_start 'ORDER a link in the last shard of blocks/, every move pending in the first'
new_tree
LASTSHARD=$(ls "$T/data/blocks" | LC_ALL=C sort | tail -n 1)
LASTFILE=$(ls "$T/data/blocks/$LASTSHARD" | head -n 1)
mv "$T/data/blocks/$LASTSHARD/$LASTFILE" "$T/data/last.real"
ln -s ../../last.real "$T/data/blocks/$LASTSHARD/$LASTFILE"
check_refused "$T" "data/blocks/$LASTSHARD/$LASTFILE is a symbolic link"
rm "$T/data/blocks/$LASTSHARD/$LASTFILE"
mv "$T/data/last.real" "$T/data/blocks/$LASTSHARD/$LASTFILE"
check_upgraded "$T"
row_end

# What the start's sweeps read: data/events, and the three .staging directories.
for s in wrongkind fifo; do
  t1 data/events "$s" 1 'data/events is not a directory'
done
t1 data/events rel-link 0 ''
for e in data/events/.staging data/blocks/.staging data/blobs/.staging; do
  t1 "$e" wrongkind 1 "$e is not a directory" dir
  t1 "$e" fifo 1 "$e is not a directory" dir
done
t1 data/events/.staging dangling 1 'data/events/.staging is listed but cannot be examined' dir
t1 data/events/.staging rel-link 0 '' dir
drain_starts

# Every name a step writes or replaces, in the account's directory or at the top.
HOMEPRE="data/accounts/$DID"
t1w() {
  T1_PRE="$HOMEPRE"
  t1 "$@"
  T1_PRE=''
}
t1 data/layout.tmp wrongkind 1 'data/layout.tmp is not a regular file' file
t1 data/layout.tmp fifo 1 'data/layout.tmp is not a regular file' file
for n in handle handle.tmp genesis genesis.tmp; do
  t1w "$HOMEPRE/$n" wrongkind 1 "$HOMEPRE/$n is not a regular file" file
  t1w "$HOMEPRE/$n" fifo 1 "$HOMEPRE/$n is not a regular file" file
done
t1w "$HOMEPRE/handle" rel-link 1 "$HOMEPRE/handle is a symbolic link" file
t1w "$HOMEPRE/genesis.tmp" dangling 1 "$HOMEPRE/genesis.tmp cannot be examined" file
for st in deleted deactivated zzz; do
  row_start "STATUS $st in the account's directory"
  new_tree
  mkdir -m 700 "$T/data/accounts" "$T/data/accounts/$DID"
  printf '%s\n' "$st" > "$T/data/accounts/$DID/status"
  chmod 600 "$T/data/accounts/$DID/status"
  check_refused "$T" "data/accounts/$DID/status: status: not a status progress value"
  row_end
done

# The key's own refusals, and a secrets/accounts/<did> that is not a directory.
row_start 'KEY not hex'
new_tree
printf 'not hex\n' > "$T/secrets/key.hex"
check_refused "$T" 'the signing key cannot be read as the next start reads it: signing key secrets/key.hex'
row_end
row_start 'KEY 33 bytes names its path'
new_tree
printf '%s\n' "$(printf '07%.0s' $(seq 1 33))" > "$T/secrets/key.hex"
check_refused "$T" 'signing key secrets/key.hex: sign.secretKeyFromBytes'
row_end
row_start 'KEY secrets/accounts/<did> is a file'
new_tree
mkdir -m 700 "$T/secrets/accounts"
printf x > "$T/secrets/accounts/$DID"
check_refused "$T" "secrets/accounts/$DID is not a directory"
row_end
row_start 'KEY secrets/accounts/<did> is a link'
new_tree
mkdir -m 700 "$T/secrets/accounts" "$T/secrets/kh.real"
ln -s ../kh.real "$T/secrets/accounts/$DID"
check_refused "$T" "the signing key cannot be read as the next start reads it: secrets/accounts/$DID cannot be examined"
row_end

# The session secret's placement, named and never a panic.
row_start 'SESSION data/session-secret dangling, no token.hex'
new_tree
rm "$T/secrets/token.hex"
ln -s nowhere "$T/data/session-secret"
check_refused "$T" 'data/session-secret cannot be examined'
row_end
row_start 'SESSION data/session-secret out of the grant, no token.hex'
new_tree
mv "$T/secrets/token.hex" "$WORK/ext/ss.$TN"
ln -s "$WORK/ext/ss.$TN" "$T/data/session-secret"
check_refused "$T" 'data/session-secret cannot be examined'
row_end

# A DID that cannot name a directory.
row_start 'DID of 256 bytes'
new_tree
VDID="did:web:$(printf 'a%.0s' $(seq 1 248))"
check_refused "$T" 'account DID is 256 bytes'
VDID=$DID
row_end

# The lock, read and never taken: a holder that beats now is reported in place
# of what a plan made beside its writes would find; --plan grades the shape of
# `.lock` and states a live holder; nothing is written by either.
hold_live() {
  mkdir -p "$1/data/.lock/gen.0"
  printf '%s000\n' "$(date +%s)" > "$1/data/.lock/gen.0/owner"
  chmod 600 "$1/data/.lock/gen.0/owner"
}
row_start 'LOCK a plan refused beside a live holder reports the holder'
new_tree
rm "$T/data/credential"
hold_live "$T"
ld0=$(tree_digest "$T")
verb "$T" "$OUT/lock.a"
[ "$VRC" = 1 ] || row_fail "exit $VRC, want 1"
first_line "$OUT/lock.a.err" | grep -F -q 'is already locked by another process' || row_fail "first stderr line: $(first_line "$OUT/lock.a.err" | cut200)"
[ "$(tree_digest "$T")" = "$ld0" ] || row_fail 'the run changed the tree'
verb "$T" "$OUT/lock.a" --force-lock
first_line "$OUT/lock.a.err" | grep -F -q 'no credential' || row_fail "--force-lock does not report the refusal itself: $(first_line "$OUT/lock.a.err" | cut200)"
row_end
row_start 'LOCK --plan over a live holder states it and writes nothing'
new_tree
hold_live "$T"
ld0=$(tree_digest "$T")
verb "$T" "$OUT/lock.p" --plan
[ "$VRC" = 0 ] || row_fail "exit $VRC, want 0: $(first_line "$OUT/lock.p.err" | cut200)"
tail -n 1 "$OUT/lock.p.out" | grep -F -q 'a run would be refused now: ' || row_fail "last line: $(tail -n 1 "$OUT/lock.p.out" | cut200)"
[ "$(tree_digest "$T")" = "$ld0" ] || row_fail 'the plan changed the tree'
row_end
for s in file dangling; do
  row_start "LOCK --plan with a .lock that is a $s refuses as the run does"
  new_tree
  if [ "$s" = file ]; then printf x > "$T/data/.lock"; else ln -s nowhere "$T/data/.lock"; fi
  ld0=$(tree_digest "$T")
  verb "$T" "$OUT/lock.$s" --plan
  [ "$VRC" = 1 ] || row_fail "exit $VRC, want 1"
  first_line "$OUT/lock.$s.err" | grep -F -q 'data/.lock is not a directory, so it cannot hold this directory' || row_fail "first stderr line: $(first_line "$OUT/lock.$s.err" | cut200)"
  [ "$(tree_digest "$T")" = "$ld0" ] || row_fail 'the plan changed the tree'
  row_end
done

# ── the second table: interrupt, CHANGE the input, run again ────────────────
# The verb's own finished tree for the fixture: the handle, genesis and layout
# files a hand-built state at or after plan step 9, 10 and 11 carries, with
# the verb's modes.
REF="$WORK/ref"
mkdir -p "$REF"
cp -R "$FIXTURE/." "$REF"
chmod -R go-rwx "$REF"
chmod -R u+rwX "$REF"
verb "$REF" "$OUT/ref" || true
[ "$VRC" = 0 ] || die "the reference upgrade exits $VRC: $(first_line "$OUT/ref.err")"
REFHOME="$REF/data/accounts/$DID"

# interrupt_after K DIR: the state the verb leaves after plan step K, by the
# renames and writes it makes (one each a step; the plan's numbering: 1 the
# key, 2 the directories, 3 to 8 the six entries, 9 handle, 10 genesis, 11 the
# layout file).
interrupt_after() {
  ik=$1
  id=$2
  ia="$id/data/accounts/$DID"
  [ "$ik" -ge 1 ] && { mkdir -m 700 "$id/secrets/accounts" "$id/secrets/accounts/$DID"; mv "$id/secrets/key.hex" "$id/secrets/accounts/$DID/key.hex"; }
  [ "$ik" -ge 2 ] && mkdir -m 700 "$id/data/accounts" "$ia"
  n=2
  for e in head blocks blobs preferences sessions credential; do
    n=$((n + 1))
    [ "$ik" -ge "$n" ] && mv "$id/data/$e" "$ia/$e"
  done
  [ "$ik" -ge 9 ] && cp -p "$REFHOME/handle" "$ia/handle"
  [ "$ik" -ge 10 ] && cp -p "$REFHOME/genesis" "$ia/genesis"
  [ "$ik" -ge 11 ] && cp -p "$REF/data/layout" "$id/data/layout"
  return 0
}

section 'table 2, changed-input re-runs'
KEYBAK="$WORK/key.bak"
cp "$FIXTURE/secrets/key.hex" "$KEYBAK"
for k in 1 3; do
  row_start "U$k key restored from the backup, then one copy removed"
  new_tree
  interrupt_after "$k" "$T"
  cp "$KEYBAK" "$T/secrets/key.hex"
  chmod 600 "$T/secrets/key.hex"
  check_refused "$T" 'the signing key is at secrets/key.hex and in the account'
  rm "$T/secrets/key.hex"
  check_upgraded "$T"
  row_end
done
row_start 'U5 sessions restored from the backup (plan step 7), then removed'
new_tree
interrupt_after 7 "$T"
cp "$FIXTURE/data/sessions" "$T/data/sessions"
chmod 600 "$T/data/sessions"
check_refused "$T" 'sessions exist both at the top of the data directory and in the account'
rm "$T/data/sessions"
check_upgraded "$T"
row_end
row_start 'U10 a different --handle on the re-run'
new_tree
interrupt_after 9 "$T"
VHANDLE='someoneelse.test'
cb="$OUT/u10"
verb "$T" "$cb.plan" --plan
grep -F -q 'an upgrade of it did not finish; finishing it takes 3 steps' "$cb.plan.out" || row_fail "--plan header: $(first_line "$cb.plan.out" | cut200)"
check_upgraded "$T"
[ "$(cat "$T/data/accounts/$DID/handle")" = 'someoneelse.test' ] || row_fail "handle is not the new one: $(cat "$T/data/accounts/$DID/handle")"
VHANDLE=$HANDLE
row_end
row_start 'X2 residue directory removed after the refusal'
new_tree
mkdir -m 700 "$T/data/head.tmp"
check_refused "$T" 'data/head.tmp is a directory where an interrupted replace'
rmdir "$T/data/head.tmp"
check_upgraded "$T"
row_end
row_start 'X3 key link replaced by the file after the refusal'
new_tree
mv "$T/secrets/key.hex" "$T/secrets/key.real"
ln -s key.real "$T/secrets/key.hex"
check_refused "$T" 'secrets/key.hex is a symbolic link'
rm "$T/secrets/key.hex"
mv "$T/secrets/key.real" "$T/secrets/key.hex"
check_upgraded "$T"
row_end
row_start 'P7 relative link replaced by the entry itself after the refusal'
new_tree
mv "$T/data/credential" "$T/data/credential.real"
ln -s credential.real "$T/data/credential"
check_refused "$T" 'data/credential is a symbolic link'
rm "$T/data/credential"
mv "$T/data/credential.real" "$T/data/credential"
check_upgraded "$T"
row_end
drain_starts

# ── the hand-composed vintages ──────────────────────────────────────────────
section 'vintages'
EXP=$(sed 's/^[^ ]* [^ ]* \([^ ]*\) .*/\1/' "$FIXTURE/data/sessions")
fp() { printf 'vn3 %s' "$1" | $SHA | cut -c1-64; }
F1=$(fp 1); F2=$(fp 2); F3=$(fp 3); F4=$(fp 4); F5=$(fp 5); F6=$(fp 6); F7=$(fp 7)
vn3() {
  row_start "VN3 sessions: $1"
  new_tree
  printf '%s' "$2" > "$T/data/sessions"
  chmod 600 "$T/data/sessions"
  cp "$T/data/sessions" "$WORK/vn3.$TN"
  check_upgraded "$T" 'secrets/token.hex'
  cmp -s "$WORK/vn3.$TN" "$T/data/accounts/$DID/sessions" || row_fail 'the sessions file is not carried byte for byte'
  row_end
}
vn3 'three fields, before families' "$F1 $F2 $EXP"
vn3 'three fields, two rows' "$F1 $F2 $EXP
$F3 $F4 $EXP"
vn3 'four fields, and a consumed row' "$F1 $F2 $EXP $F2
consumed $F3 $F3 1700000000 $EXP"
vn3 'consumed with the session that replayed it' "$F1 $F2 $EXP $F2
consumed $F3 $F3 1700000000 $EXP $F1"
vn3 'superseded' "$F1 $F2 $EXP $F2
superseded $F3 $F3 $EXP"
vn3 'every format at once' "$F1 $F2 $EXP
$F3 $F4 $EXP $F4
consumed $F5 $F5 1700000000 $EXP $F3
superseded $F6 $F6 $EXP
consumed $F7 $F7 1700000000 $EXP"

row_start 'VN4 data/session-secret at 0600, no token.hex'
new_tree
mv "$T/secrets/token.hex" "$T/data/session-secret"
cp "$T/data/session-secret" "$WORK/vn4.$TN"
check_upgraded "$T" 'data/session-secret'
cmp -s "$WORK/vn4.$TN" "$T/data/session-secret" || row_fail 'data/session-secret changed by the upgrade'
[ ! -e "$T/secrets/token.hex" ] || row_fail 'a token.hex appeared'
row_end

row_start 'VN5 both: token.hex wins, and neither moves'
new_tree
printf 'vn5 other secret' | $SHA | cut -c1-64 > "$T/data/session-secret"
chmod 600 "$T/data/session-secret"
cp "$T/data/session-secret" "$WORK/vn5s.$TN"
cp "$T/secrets/token.hex" "$WORK/vn5t.$TN"
check_upgraded "$T" 'secrets/token.hex'
cmp -s "$WORK/vn5s.$TN" "$T/data/session-secret" || row_fail 'data/session-secret changed by the upgrade'
cmp -s "$WORK/vn5t.$TN" "$T/secrets/token.hex" || row_fail 'secrets/token.hex changed by the upgrade'
row_end

row_start 'VN8 a staged event-log entry: refused, then the remedy'
new_tree
cp "$T/data/events/entries/0000000000000005-01794931341" "$T/data/events/.staged"
chmod 600 "$T/data/events/.staged"
check_refused "$T" 'events/.staged holds an entry that recovery has not settled'
if [ -n "${LAYOUT1_PDSD:-}" ]; then
  # The remedy: the layout-1 server started once and stopped settles it.
  ( cd "$T" && exec "$LAYOUT1_PDSD" --did "$DID" --handle "$HANDLE" --hostname "$HOST" --port 0 ) < /dev/null > "$OUT/vn8.out" 2> "$OUT/vn8.err" &
  rpid=$!
  echo "$rpid" >> "$PIDS"
  rw=0
  while [ "$rw" -lt 150 ] && alive "$rpid" && ! grep -q 'serve: listening on' "$OUT/vn8.out" 2>/dev/null; do rw=$((rw + 1)); sleep 0.1; done
  reap "$rpid"
  [ ! -e "$T/data/events/.staged" ] || row_fail 'the layout-1 server did not settle the staged entry'
else
  L1_SKIPPED=$((L1_SKIPPED + 1))
  # Recovery settles an entry that is already promoted by removing the copy.
  rm "$T/data/events/.staged"
fi
check_upgraded "$T"
row_end

row_start 'VN13 data/ a link to a real directory, lost+found in data/ and secrets/'
new_tree
mkdir "$T/data/lost+found" "$T/secrets/lost+found"
mv "$T/data" "$T/mount"
ln -s mount "$T/data"
check_upgraded "$T"
[ -h "$T/data" ] || row_fail 'the data link was replaced'
[ -f "$T/mount/accounts/$DID/head" ] || row_fail 'the account is not under the link target'
[ -d "$T/mount/lost+found" ] && [ -d "$T/secrets/lost+found" ] || row_fail 'lost+found moved'
row_end

row_start 'VN13 a symlinked key: refused, then the file put there'
new_tree
mv "$T/secrets/key.hex" "$WORK/ext/key.$TN"
ln -s "$WORK/ext/key.$TN" "$T/secrets/key.hex"
check_refused "$T" 'secrets/key.hex is a symbolic link'
rm "$T/secrets/key.hex"
cp "$WORK/ext/key.$TN" "$T/secrets/key.hex"
chmod 600 "$T/secrets/key.hex"
check_upgraded "$T"
row_end

row_start 'VN1 the fixture, untouched'
new_tree
check_upgraded "$T" 'secrets/token.hex'
for e in head credential sessions preferences; do
  cmp -s "$FIXTURE/data/$e" "$T/data/accounts/$DID/$e" || row_fail "$e is not carried byte for byte"
done
cmp -s "$FIXTURE/secrets/key.hex" "$T/secrets/accounts/$DID/key.hex" || row_fail 'the key is not carried byte for byte'
[ "$(file_mode "$T/secrets/accounts/$DID/key.hex")" = 600 ] || row_fail 'the key is not mode 0600'
row_end
drain_starts

# ── a kill at every step ────────────────────────────────────────────────────
# A run that dies after plan step K leaves the state interrupt_after builds. Each
# row builds it, CHANGES the input (a different --handle; the key or a moved entry
# put back; a staged residue directory removed), and runs the verb again: it
# refuses with nothing written, or finishes; the start after it listens and
# carries the layout-1 counts; and one run more finds nothing to do.

# converges DIR: the run after the finish is a no-op, and says so.
converges() {
  cv0=$(tree_digest "$1")
  cvb="$OUT/cv$TN"
  verb "$1" "$cvb"
  [ "$VRC" = 0 ] || row_fail "the run after the finish exits $VRC: $(first_line "$cvb.err" | cut200)"
  [ "$(first_line "$cvb.out")" = 'upgrade-layout: data/ is already layout 2; nothing to do' ] || row_fail "the run after the finish says: $(first_line "$cvb.out" | cut200)"
  [ "$(tree_digest "$1")" = "$cv0" ] || row_fail "the run after the finish changed the tree"
  verb "$1" "$cvb.plan" --plan
  [ "$(first_line "$cvb.plan.out")" = 'upgrade-layout --plan: data/ is already layout 2; nothing to do' ] || row_fail "--plan after the finish says: $(first_line "$cvb.plan.out" | cut200)"
  return 0
}

# kill_row LABEL K: the state after plan step K, a different --handle, the re-run.
kill_row() {
  row_start "KILL $1 then a different --handle"
  new_tree
  interrupt_after "$2" "$T"
  VHANDLE='someoneelse.test'
  check_upgraded "$T"
  VHANDLE=$HANDLE
  [ "$(cat "$T/data/accounts/$DID/handle" 2>/dev/null)" = 'someoneelse.test' ] || row_fail "handle is not the new one: $(cat "$T/data/accounts/$DID/handle" 2>/dev/null)"
  converges "$T"
  [ "$(cat "$T/data/accounts/$DID/handle")" = 'someoneelse.test' ] || row_fail 'the run after the finish rewrote the handle'
  row_end
}

section 'a kill at every step'
kill_row 'before the first write (U0)' 0
kill_row 'after the key (U1)' 1
kill_row 'after the directories (U2)' 2
kill_row 'after head (U3)' 3
kill_row 'after blocks (U4)' 4
kill_row 'after blobs (U5)' 5
kill_row 'after preferences (U6)' 6
kill_row 'after sessions (U7)' 7
kill_row 'after credential (U8)' 8
kill_row 'after handle (U9)' 9
kill_row 'after genesis (U10)' 10

row_start 'KILL after the layout file (U11) then a different --handle: nothing to do'
new_tree
interrupt_after 11 "$T"
queue_before "$T"
VHANDLE='someoneelse.test'
dk0=$(tree_digest "$T")
verb "$T" "$OUT/k11"
[ "$VRC" = 0 ] || row_fail "exit $VRC: $(first_line "$OUT/k11.err" | cut200)"
VHANDLE=$HANDLE
[ "$(first_line "$OUT/k11.out")" = 'upgrade-layout: data/ is already layout 2; nothing to do' ] || row_fail "says: $(first_line "$OUT/k11.out" | cut200)"
[ "$(tree_digest "$T")" = "$dk0" ] || row_fail 'a finished directory was changed'
[ "$(cat "$T/data/accounts/$DID/handle")" = "$HANDLE" ] || row_fail 'the handle was rewritten'
queue_after "$T"
row_end

# The hand-built state after U11 is the verb's own finished tree (names and
# content; not the modes of the directories the verb makes).
tree_content() {
  ( cd "$1" && find . -path ./data/.lock -prune -o -print | LC_ALL=C sort
    find . -path ./data/.lock -prune -o -type f -exec $SHA {} + | LC_ALL=C sort ) | $SHA | cut -c1-16
}
row_start 'KILL the state built for U11 is the finished tree the verb makes'
new_tree
interrupt_after 11 "$T"
[ "$(tree_content "$T")" = "$(tree_content "$REF")" ] || row_fail 'the hand-built U11 state differs from the verb'"'"'s finished tree'
row_end

# Sub-step states: the directories a step makes one at a time.
sub_row() {
  row_start "KILL $1 then a different --handle"
  new_tree
  case "$2" in
    u1a) mkdir -m 700 "$T/secrets/accounts" ;;
    u1b) mkdir -m 700 "$T/secrets/accounts" "$T/secrets/accounts/$DID" ;;
    u2a) interrupt_after 1 "$T"; mkdir -m 700 "$T/data/accounts" ;;
    u9a) interrupt_after 8 "$T"; printf 'torn' > "$T/data/accounts/$DID/handle.tmp" ;;
    u10a) interrupt_after 9 "$T"; printf 'torn' > "$T/data/accounts/$DID/genesis.tmp" ;;
    u11a) interrupt_after 10 "$T"; printf 'torn' > "$T/data/layout.tmp" ;;
  esac
  VHANDLE='someoneelse.test'
  check_upgraded "$T"
  VHANDLE=$HANDLE
  [ "$(cat "$T/data/accounts/$DID/handle")" = 'someoneelse.test' ] || row_fail 'handle is not the new one'
  converges "$T"
  row_end
}
sub_row 'inside U1, secrets/accounts made' u1a
sub_row 'inside U1, secrets/accounts/<did> made, key not moved' u1b
sub_row 'inside U2, data/accounts made, the account directory not' u2a
sub_row 'inside U9, a torn handle.tmp' u9a
sub_row 'inside U10, a torn genesis.tmp' u10a
sub_row 'inside U11, a torn layout.tmp' u11a

# A moved entry put back at the top (a layout-1 server wrote there, or a copy
# was restored): refused with nothing written until one copy is removed.
k=2
for back in head blocks blobs preferences sessions credential; do
  k=$((k + 1))
  row_start "KILL after $back (U$k), the entry restored at the top, then removed"
  new_tree
  interrupt_after "$k" "$T"
  cp -R "$FIXTURE/data/$back" "$T/data/$back"
  chmod -R go-rwx "$T/data/$back"
  check_refused "$T" "$back exist both at the top of the data directory and in the account"
  rm -rf "$T/data/$back"
  check_upgraded "$T"
  converges "$T"
  row_end
done

# The key put back after the key has moved.
for k in 2 4 5 6 7 8 9 10; do
  row_start "KILL after step $k, the key restored from the backup, then removed"
  new_tree
  interrupt_after "$k" "$T"
  cp "$KEYBAK" "$T/secrets/key.hex"
  chmod 600 "$T/secrets/key.hex"
  check_refused "$T" 'the signing key is at secrets/key.hex and in the account'
  rm "$T/secrets/key.hex"
  check_upgraded "$T"
  converges "$T"
  row_end
done

row_start 'KILL after blobs (U5), a residue directory at data/head.tmp, then removed'
new_tree
interrupt_after 5 "$T"
mkdir -m 700 "$T/data/head.tmp"
check_refused "$T" 'data/head.tmp is a directory where an interrupted replace'
rmdir "$T/data/head.tmp"
check_upgraded "$T"
converges "$T"
row_end
drain_starts

# ── a real SIGKILL, after a varying delay ───────────────────────────────────
# RK_N copies of the fixture each get one verb killed with SIGKILL after its own
# delay (RK_BASE to RK_BASE+RK_N*RK_STEP ms, spread over the run's own wall time), all at once; the
# states they die in are whatever the timing gives, and are listed. Then each
# copy's input is changed (odd rows: the key put back when it has moved and the
# layout file is not yet written; the rest: a different --handle) and the verb
# runs again, all at once; the starts follow. The lock a killed run leaves is
# waited out by the re-run (3 s), which is why the copies run side by side.
RK_N=${RK_N:-24}
RK_BASE=${RK_BASE:-10}
RK_STEP=${RK_STEP:-4}
RK_START=$(date +%s)

# kill_state DIR: what a killed run left, as one word.
kill_state() {
  ks=''
  [ -e "$1/secrets/accounts/$DID/key.hex" ] && ks="${ks}k"
  [ -d "$1/data/accounts/$DID" ] && ks="${ks}d"
  km=0
  for ke in head blocks blobs preferences sessions credential; do
    [ -e "$1/data/accounts/$DID/$ke" ] && km=$((km + 1))
  done
  ks="$ks$km"
  [ -e "$1/data/accounts/$DID/handle" ] && ks="${ks}h"
  [ -e "$1/data/accounts/$DID/genesis" ] && ks="${ks}g"
  [ -e "$1/data/layout" ] && ks="${ks}L"
  echo "$ks"
}

# verb_bg DIR OUTBASE HANDLE: the verb in the background, its exit code in OUTBASE.rc.
verb_bg() {
  ( ( cd "$1" && run_t 40 "$PDSD" upgrade-layout --did "$VDID" --handle "$3" $HOSTFLAG ) < /dev/null > "$2.out" 2> "$2.err"
    echo $? > "$2.rc" ) &
  BGPID=$!
  echo "$BGPID" >> "$PIDS"
}

section 'a real SIGKILL'
RKD="$WORK/rkd"
: > "$RKD"
RK_PIDS=''
rk=0
while [ "$rk" -lt "$RK_N" ]; do
  new_tree
  echo "$T" >> "$RKD"
  rk_ms=$((RK_BASE + rk * RK_STEP))
  ( cd "$T" && exec "$PDSD" upgrade-layout --did "$DID" --handle "$HANDLE" $HOSTFLAG ) < /dev/null > "$OUT/rk$rk.out" 2> "$OUT/rk$rk.err" &
  rk_pid=$!
  echo "$rk_pid" >> "$PIDS"
  ( sleep "$(printf '0.%03d' "$rk_ms")"; kill -9 "$rk_pid" 2> /dev/null ) &
  RK_PIDS="$RK_PIDS $rk_pid $!"
  rk=$((rk + 1))
done
for p in $RK_PIDS; do wait "$p" 2> /dev/null; done

# The changed input, and the second run: built from each copy's own state.
rk=0
RK_PLAN="$WORK/rkplan"
: > "$RK_PLAN"
while read -r rd; do
  st=$(kill_state "$rd")
  mode=handle
  if [ $((rk % 2)) = 1 ] && [ -e "$rd/secrets/accounts/$DID/key.hex" ] && [ ! -e "$rd/data/layout" ]; then
    mode=key
    cp "$KEYBAK" "$rd/secrets/key.hex"
    chmod 600 "$rd/secrets/key.hex"
  fi
  printf '%s|%s|%s|%s|%s\n' "$rk" "$rd" "$st" "$mode" "$(tree_digest "$rd")" >> "$RK_PLAN"
  rk=$((rk + 1))
done < "$RKD"
# A killed run's lock still beats for the stale window, and a run that is refused
# while one beats reports the lock, not its refusal: wait the window out.
sleep 4
while IFS='|' read -r rk rd st mode dg; do
  if [ "$mode" = key ]; then verb_bg "$rd" "$OUT/rk$rk.again" "$HANDLE"; else verb_bg "$rd" "$OUT/rk$rk.again" 'someoneelse.test'; fi
  RK_PIDS="$RK_PIDS $BGPID"
done < "$RK_PLAN"
for p in $RK_PIDS; do wait "$p" 2> /dev/null; done

# The key rows were refused; remove the copy and run those again.
while IFS='|' read -r rk rd st mode dg; do
  if [ "$mode" = key ]; then
    row_start "REALKILL $rk (killed at $((RK_BASE + rk * RK_STEP)) ms, left $st) key restored"
    [ "$(cat "$OUT/rk$rk.again.rc")" = 1 ] || row_fail "exit $(cat "$OUT/rk$rk.again.rc"), want 1: $(first_line "$OUT/rk$rk.again.err" | cut200)"
    first_line "$OUT/rk$rk.again.err" | grep -F -q 'the signing key is at secrets/key.hex and in the account' || row_fail "first stderr line: $(first_line "$OUT/rk$rk.again.err" | cut200)"
    [ "$(tree_digest "$rd")" = "$dg" ] || row_fail 'the refused run changed the tree'
    rm -f "$rd/secrets/key.hex"
    row_end
    verb_bg "$rd" "$OUT/rk$rk.third" "$HANDLE"
    RK_PIDS="$RK_PIDS $BGPID"
  fi
done < "$RK_PLAN"
for p in $RK_PIDS; do wait "$p" 2> /dev/null; done

RK_STATES=''
while IFS='|' read -r rk rd st mode dg; do
  row_start "REALKILL $rk (killed at $((RK_BASE + rk * RK_STEP)) ms, left $st) $mode"
  RK_STATES="$RK_STATES $st"
  if [ "$mode" = key ]; then ob="$OUT/rk$rk.third"; else ob="$OUT/rk$rk.again"; fi
  [ "$(cat "$ob.rc")" = 0 ] || row_fail "exit $(cat "$ob.rc"), want 0: $(first_line "$ob.err" | cut200)"
  if [ "$mode" = handle ] && [ ! -e "$rd/data/accounts/$DID/handle" ]; then row_fail 'no handle written'; fi
  case "$st" in
    *L) want_handle=$HANDLE ;;
    *) if [ "$mode" = key ]; then want_handle=$HANDLE; else want_handle='someoneelse.test'; fi ;;
  esac
  [ "$(cat "$rd/data/accounts/$DID/handle" 2>/dev/null)" = "$want_handle" ] || row_fail "handle is [$(cat "$rd/data/accounts/$DID/handle" 2>/dev/null)], want [$want_handle]"
  queue_before "$rd"
  converges "$rd"
  no_secret_in "$ob.out" "$ob.err"
  queue_after "$rd"
  row_end
done < "$RK_PLAN"
drain_starts
RK_DISTINCT=$(printf '%s\n' $RK_STATES | LC_ALL=C sort -u | wc -l | tr -d ' ')
RK_LIST=$(printf '%s\n' $RK_STATES | LC_ALL=C sort | uniq -c | tr -s ' ' | tr '\n' ';')
echo "real kills: $RK_N runs killed after $RK_BASE to $((RK_BASE + (RK_N - 1) * RK_STEP)) ms, $(($(date +%s) - RK_START)) s for the loop; $RK_DISTINCT distinct states (state = k key moved, d account dirs, <n> entries moved, h handle, g genesis, L layout): $RK_LIST"

# ── --plan ──────────────────────────────────────────────────────────────────
section '--plan'
SAMPLE="$WORK/plan.sample"
awk '/^The exact output for the fixture/ { f = 1 } f && /^```text/ { g = 1; next } g && /^```/ { exit } g { print }' "$MATRIX" > "$SAMPLE"
[ -s "$SAMPLE" ] || die "no plan sample found in $MATRIX"

row_start 'PL the printed sample for the fixture'
new_tree
pd0=$(tree_digest "$T")
verb "$T" "$OUT/plan.fix" --plan
[ "$VRC" = 0 ] || row_fail "exit $VRC"
cmp -s "$SAMPLE" "$OUT/plan.fix.out" || { row_fail 'output differs from the matrix sample'; diff "$SAMPLE" "$OUT/plan.fix.out" | head -n 10 >&2; }
[ ! -s "$OUT/plan.fix.err" ] || row_fail 'stderr is not empty'
[ "$(tree_digest "$T")" = "$pd0" ] || row_fail 'the plan changed the tree'
[ ! -e "$T/data/.lock" ] || row_fail 'the plan took the lock'
no_secret_in "$OUT/plan.fix.out"
row_end

row_start 'PL a finished directory'
new_tree
verb "$T" "$OUT/plan.a"
[ "$VRC" = 0 ] || row_fail "the upgrade exits $VRC"
pd0=$(tree_digest "$T")
verb "$T" "$OUT/plan.done" --plan
[ "$VRC" = 0 ] || row_fail "exit $VRC"
[ "$(cat "$OUT/plan.done.out")" = 'upgrade-layout --plan: data/ is already layout 2; nothing to do' ] || row_fail "text: $(first_line "$OUT/plan.done.out")"
[ "$(tree_digest "$T")" = "$pd0" ] || row_fail 'the plan changed the tree'
row_end

row_start 'PL a resumed directory lists only what is left, from 1'
new_tree
interrupt_after 3 "$T"
pd0=$(tree_digest "$T")
verb "$T" "$OUT/plan.res" --plan
[ "$VRC" = 0 ] || row_fail "exit $VRC"
[ "$(first_line "$OUT/plan.res.out")" = 'upgrade-layout --plan: data/ is layout 1 and an upgrade of it did not finish; finishing it takes 8 steps:' ] || row_fail "header: $(first_line "$OUT/plan.res.out" | cut200)"
sed -n 2p "$OUT/plan.res.out" | grep -F -q "upgrade-layout --plan: 1. move data/blocks into data/accounts/$DID/" || row_fail "first step: $(sed -n 2p "$OUT/plan.res.out" | cut200)"
[ "$(tree_digest "$T")" = "$pd0" ] || row_fail 'the plan changed the tree'
row_end

row_start 'PL1 --plan with --force-lock is a usage error'
new_tree
pd0=$(tree_digest "$T")
verb "$T" "$OUT/plan.fl" --plan --force-lock
[ "$VRC" = 1 ] || row_fail "exit $VRC"
first_line "$OUT/plan.fl.err" | grep -F -q -- "--force-lock takes the data directory's lock" || row_fail "text: $(first_line "$OUT/plan.fl.err" | cut200)"
[ "$(tree_digest "$T")" = "$pd0" ] || row_fail 'the tree changed'
row_end

row_start 'PL5 unknown top-level entries are named, not refused'
new_tree
mkdir "$T/data/lost+found" "$T/secrets/lost+found"
verb "$T" "$OUT/plan.lf" --plan
[ "$VRC" = 0 ] || row_fail "exit $VRC"
grep -F -q 'left in place: data/events, data/lost+found, secrets/lost+found, secrets/token.hex' "$OUT/plan.lf.out" || row_fail "left in place: $(grep 'left in place' "$OUT/plan.lf.out" | cut200)"
row_end

# ── the rehearsal script ────────────────────────────────────────────────────
# pds/tools/rehearse_upgrade.sh over a copy of the fixture with the layout-1
# binary and the one under test: it passes, it prints nothing secret, it leaves
# no server and no work directory; and each way it refuses to start, and a step
# that fails after servers are running, ends with the exit status and the last
# line the script promises.
section 'the rehearsal script'
RH_START=$(date +%s)
REHEARSE="$ROOT/pds/tools/rehearse_upgrade.sh"
RHP="$WORK/rh"
mkdir -p "$RHP"
PWFILE="$RHP/password"
printf '%s\n' 'test-only rehearsal password' > "$PWFILE"
chmod 600 "$PWFILE"
printf '#!/bin/sh\necho "pdsd 0.1.0 (stub, built 2026-01-01)"\n' > "$RHP/stub-old"
printf '#!/bin/sh\necho "pdsd 0.1.0 (0123456789-dirty, built 2026-01-01)"\n' > "$RHP/stub-dirty"
chmod 755 "$RHP/stub-old" "$RHP/stub-dirty"
ln -s "$PDSD" "$RHP/new-pdsd"
[ -n "${LAYOUT1_PDSD:-}" ] && ln -s "$LAYOUT1_PDSD" "$RHP/old-pdsd"

# rehearse OUTBASE ARGS...: the script, bounded by 300 s; RHRC is its exit status.
rehearse() {
  rb=$1
  shift
  run_t 300 sh "$REHEARSE" "$@" < /dev/null > "$rb.out" 2> "$rb.err"
  RHRC=$?
  [ "$RHRC" = 142 ] && RHRC=124
  return 0
}
# rh_leftover: a process still running one of this section's binaries.
rh_leftover() { ps -eo args= 2> /dev/null | grep -F -- "$RHP/" | grep -v grep | head -n 1; }
rh_no_secret() {
  no_secret_in "$@"
  for rf in "$@"; do
    grep -F -q 'test-only rehearsal password' "$rf" 2> /dev/null && row_fail "$rf prints the password"
  done
  return 0
}
RHARGS="--hostname $HOST --did $DID --handle $HANDLE --password-file $PWFILE"

if [ -z "${LAYOUT1_PDSD:-}" ]; then
  L1_SKIPPED=$((L1_SKIPPED + 2))
  echo "rehearsal script: the passing and failing runs are skipped (no layout-1 binary)"
else
  row_start 'RH a rehearsal over the fixture passes'
  new_tree
  rd0=$(tree_digest "$T")
  rehearse "$OUT/rh.pass" --copy "$T" --old "$RHP/old-pdsd" --new "$RHP/new-pdsd" $RHARGS --work "$WORK/rh.work"
  [ "$RHRC" = 0 ] || row_fail "exit $RHRC, want 0: $(tail -n 1 "$OUT/rh.pass.err" | cut200) / $(tail -n 1 "$OUT/rh.pass.out" | cut200)"
  [ "$(tail -n 1 "$OUT/rh.pass.out")" = 'rehearse: PASS' ] || row_fail "last line is [$(tail -n 1 "$OUT/rh.pass.out" | cut200)]"
  rhs=1
  while [ "$rhs" -le 10 ]; do
    grep -q "^rehearse: step $rhs: " "$OUT/rh.pass.out" || row_fail "no 'step $rhs' line"
    rhs=$((rhs + 1))
  done
  grep -q '^rehearse:   | upgrade-layout --plan:.*nothing was written' "$OUT/rh.pass.out" || row_fail 'the plan was not printed'
  grep -q 'reclaimed after 3s' "$OUT/rh.pass.out" || row_fail 'the lock line was not printed as expected output'
  grep -q 'relay=no' "$OUT/rh.pass.out" || row_fail 'no config line saying relay=no'
  [ ! -e "$WORK/rh.work" ] || row_fail 'the work directory is still there'
  [ "$(tree_digest "$T")" = "$rd0" ] || row_fail 'the input copy changed'
  [ -z "$(rh_leftover)" ] || row_fail "a server is left: $(rh_leftover)"
  rh_no_secret "$OUT/rh.pass.out" "$OUT/rh.pass.err"
  row_end

  row_start 'RH a step that fails after servers are running: exit 1, FAIL line, nothing left'
  new_tree
  printf '%s\n' 'not the password' > "$RHP/wrong-password"
  chmod 600 "$RHP/wrong-password"
  rehearse "$OUT/rh.fail" --copy "$T" --old "$RHP/old-pdsd" --new "$RHP/new-pdsd" --hostname "$HOST" --did "$DID" --handle "$HANDLE" --password-file "$RHP/wrong-password" --work "$WORK/rh.work"
  [ "$RHRC" = 1 ] || row_fail "exit $RHRC, want 1"
  [ "$(tail -n 1 "$OUT/rh.fail.out")" = 'rehearse: FAIL step 6' ] || row_fail "last line is [$(tail -n 1 "$OUT/rh.fail.out" | cut200)], want 'rehearse: FAIL step 6'"
  grep -q 'createSession answered HTTP' "$OUT/rh.fail.err" || row_fail "no reason: $(first_line "$OUT/rh.fail.err" | cut200)"
  [ ! -e "$WORK/rh.work" ] || row_fail 'the work directory is still there after a failure'
  [ -z "$(rh_leftover)" ] || row_fail "a server is left after a failure: $(rh_leftover)"
  rh_no_secret "$OUT/rh.fail.out" "$OUT/rh.fail.err"
  rm -f "$RHP/wrong-password"
  row_end

  # The script sends the password file's content minus ONE trailing newline, as
  # the server reads it, in a body the server's JSON reader accepts. A body it
  # could not parse is answered 400; a parsed one with another password, 401.
  # rh_odd_password NAME FORMAT: the password file is printf FORMAT.
  rh_odd_password() {
    row_start "RH $1: the server grades the password as the file holds it"
    new_tree
    printf "$2" > "$RHP/odd-password"
    chmod 600 "$RHP/odd-password"
    rehearse "$OUT/rh.odd" --copy "$T" --old "$RHP/old-pdsd" --new "$RHP/new-pdsd" --hostname "$HOST" --did "$DID" --handle "$HANDLE" --password-file "$RHP/odd-password" --work "$WORK/rh.work"
    [ "$RHRC" = 1 ] || row_fail "exit $RHRC, want 1"
    grep -q 'createSession answered HTTP 401 (AuthenticationRequired)' "$OUT/rh.odd.err" || row_fail "not the wrong-password answer: $(grep 'createSession' "$OUT/rh.odd.err" | head -n 1 | cut200)"
    rm -f "$RHP/odd-password"
    row_end
  }
  rh_odd_password 'a password with a tab' 'a\tb\n'
  rh_odd_password 'a password with two trailing newlines' 'test-only rehearsal password\n\n'

  row_start 'RH --keep after a login that fails leaves neither login.json nor auth.curl, and the body escapes every byte JSON cannot carry'
  new_tree
  mkdir -p "$RHP/stubbin"
  printf '#!/bin/sh\ncase "$*" in\n  *createSession*)\n    for a in "$@"; do case $a in @*) cp "${a#@}" "%s" ;; esac; done\n    exit 7 ;;\nesac\nexec %s "$@"\n' "$RHP/captured.json" "$(command -v curl)" > "$RHP/stubbin/curl"
  chmod 755 "$RHP/stubbin/curl"
  printf 'a\t"b\\c\r\001d\n' > "$RHP/odd-password"
  chmod 600 "$RHP/odd-password"
  rh_path=$PATH
  PATH="$RHP/stubbin:$PATH"
  rehearse "$OUT/rh.keep" --copy "$T" --old "$RHP/old-pdsd" --new "$RHP/new-pdsd" --hostname "$HOST" --did "$DID" --handle "$HANDLE" --password-file "$RHP/odd-password" --work "$WORK/rh.keepwork" --keep
  PATH=$rh_path
  [ "$RHRC" = 1 ] || row_fail "exit $RHRC, want 1"
  grep -q 'login request failed' "$OUT/rh.keep.err" || row_fail "not the failed login: $(first_line "$OUT/rh.keep.err" | cut200)"
  [ -d "$WORK/rh.keepwork" ] || row_fail '--keep did not keep the work directory'
  [ -z "$(find "$WORK/rh.keepwork" \( -name login.json -o -name auth.curl \) 2> /dev/null)" ] || row_fail 'login.json or auth.curl is left'
  rh_want='{"identifier":"'$HANDLE'","password":"a\u0009\"b\\c\u000d\u0001d"}'
  [ "$(cat "$RHP/captured.json" 2> /dev/null)" = "$rh_want" ] || row_fail "the login body is [$(cat "$RHP/captured.json" 2> /dev/null | cut200)]"
  chmod -R u+rwX "$WORK/rh.keepwork"
  rm -rf "$WORK/rh.keepwork" "$RHP/odd-password" "$RHP/captured.json"
  row_end
fi

# refuses NAME FRAGMENT ARGS...: exit 2, FRAGMENT in the first stderr line, a fix
# line, nothing on stdout, no work directory made.
refuses() {
  row_start "RH refuses: $1"
  rn=$2
  shift 2
  rehearse "$OUT/rh.ref" --work "$WORK/rh.refwork" "$@"
  [ "$RHRC" = 2 ] || row_fail "exit $RHRC, want 2: $(first_line "$OUT/rh.ref.err" | cut200)"
  first_line "$OUT/rh.ref.err" | grep -F -q -- "rehearse: refused: $rn" || row_fail "first stderr line lacks [$rn]: $(first_line "$OUT/rh.ref.err" | cut200)"
  sed -n 2p "$OUT/rh.ref.err" | grep -q '^rehearse: to fix: ' || row_fail 'no fix line'
  [ ! -s "$OUT/rh.ref.out" ] || row_fail 'refused with output on stdout'
  [ ! -e "$WORK/rh.refwork" ] || row_fail 'a refused run made the work directory'
  row_end
}
new_tree
RHC="$T"
rc0=$(tree_digest "$RHC")
refuses 'a copy under /opt/pds' '--copy /opt/pds/rehearsal-copy is /opt/pds or under it' --copy /opt/pds/rehearsal-copy --old "$RHP/stub-old" --new "$PDSD" $RHARGS
ln -s "$RHC" "$RHP/copy-link"
refuses 'a symlinked copy' "--copy $RHP/copy-link is a symbolic link" --copy "$RHP/copy-link" --old "$RHP/stub-old" --new "$PDSD" $RHARGS
refuses 'a work directory under /opt/pds' '--work /opt/pds/rehearsal-work is /opt/pds or under it' --copy "$RHC" --old "$RHP/stub-old" --new "$PDSD" $RHARGS --work /opt/pds/rehearsal-work
refuses 'a symlinked work directory' "--work $RHP/copy-link is a symbolic link" --copy "$RHC" --old "$RHP/stub-old" --new "$PDSD" $RHARGS --work "$RHP/copy-link"
refuses 'a binary that is not executable' "--old $RHP/nowhere is not an executable file" --copy "$RHC" --old "$RHP/nowhere" --new "$PDSD" $RHARGS
refuses '--old the same as --new' '--old and --new are the same binary' --copy "$RHC" --old "$PDSD" --new "$PDSD" $RHARGS
refuses 'a -dirty --new' '--new is a dirty build' --copy "$RHC" --old "$RHP/stub-old" --new "$RHP/stub-dirty" $RHARGS
refuses 'a port' '--port is not taken' --copy "$RHC" --old "$RHP/stub-old" --new "$PDSD" $RHARGS --port 8080
ln -s "$PWFILE" "$RHP/pw-link"
refuses 'a symlinked password file' "--password-file $RHP/pw-link is not a regular file" --copy "$RHC" --old "$RHP/stub-old" --new "$PDSD" --hostname "$HOST" --did "$DID" --handle "$HANDLE" --password-file "$RHP/pw-link"
mkdir -p "$RHP/hold"
ln -s "$RHP/hold" "$RHC/data/hold-link"
refuses 'a symbolic link inside the copy' 'a symbolic link inside the copy (' --copy "$RHC" --old "$RHP/stub-old" --new "$PDSD" $RHARGS
rm -f "$RHC/data/hold-link"
row_start 'RH refusals wrote nothing into the copy; --help exits 0'
[ "$(tree_digest "$RHC")" = "$rc0" ] || row_fail 'a refused run changed the copy'
rehearse "$OUT/rh.help" --help
[ "$RHRC" = 0 ] || row_fail "--help exit $RHRC"
grep -q -- '--password-file' "$OUT/rh.help.out" || row_fail '--help prints no usage'
row_end
echo "the rehearsal script: $(($(date +%s) - RH_START)) s"
section_end

ELAPSED=$(($(date +%s) - START_TIME))
printf '%s' "$SEC_LINES"
[ -n "${LAYOUT1_PDSD:-}" ] && echo "layout-1 server: started over $L1_STARTED layout-1 copies, its secret line and counts compared with the new server's in $L1_COMPARED"
echo "upgrade_layout_e2e: $CASES rows over $TN directory copies, $STARTS starts checked, $FAILED failed, ${ELAPSED}s"
if [ "$FAILED" -ne 0 ]; then
  printf 'failed rows:\n%s' "$FAILED_ROWS" >&2
  exit 1
fi
if [ "$L1_SKIPPED" -ne 0 ]; then
  echo "SKIPPED: $L1_SKIPPED layout-1 comparison rows and the rehearsal script's passing/failing runs (no layout-1 binary)"
  echo "PASS (with SKIPPED: $L1_SKIPPED)"
else
  echo 'PASS'
fi
