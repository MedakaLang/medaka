#!/bin/sh
# shell-because: external-harness — the subject is pds/backup.sh itself, a POSIX script run as a child process with stub systemctl, pgrep, sleep, age, rclone, curl and tar commands first on PATH; no native test vehicle runs a script under a substituted PATH
# pds/backup.sh decides from the unit's state what to stop, archive, start and
# upload. Each row builds a data/secrets tree, sets the stubs' answers, runs
# the real script, and checks the exit code, the systemctl calls it made (the
# order matters), what reached the remote, and its messages.
#
#   states     active, activating, reloading: stop, archive, start again;
#              inactive with nobody running: archive, never start; inactive
#              with a pdsd process or a beating lock owner: exit 1, nothing
#              archived; inactive with a stale lock: archive, never start;
#              failed: archive, never start; any other state: exit 1
#   floor      layout 1 and layout 2 trees pass; an empty data/, a layout-2
#              tree without an account, and an account without its key refuse
#              before anything is uploaded
#   failures   a failing tar, a failing upload and a short remote object exit
#              1 with nothing uploaded, restarting the unit only when this run
#              stopped it
#   ping       BACKUP_PING_URL is fetched after a good run, a failed fetch is
#              logged and the run still exits 0, nothing is fetched when the
#              run failed or no URL is configured
#
# The gate then breaks the script four ways and requires the named row to go
# red under each: the trap starting the unit unconditionally, pgrep dropped,
# the heartbeat read dropped, the content floor dropped.
#
# The sleep stub stands in for the server's heartbeat: with STUB_BEAT=yes it
# advances the lock's owner file, as a live server would during the four
# seconds the script waits.
#
# BACKUP_SH=<path> runs the rows against another copy of the script.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REAL_SCRIPT=${BACKUP_SH:-$HERE/../backup.sh}
[ -r "$REAL_SCRIPT" ] || { echo "no script at $REAL_SCRIPT" >&2; exit 2; }

REAL_TAR=$(command -v tar) || { echo 'tar is required' >&2; exit 2; }

T=$(mktemp -d "${TMPDIR:-/tmp}/backup-guard.XXXXXX")
trap 'rm -rf "$T"' EXIT HUP INT TERM

BIN=$T/bin
ROOT=$T/root
REMOTE=$T/remote
LOG=$T/calls.log
CONF=$T/backup.env
mkdir -p "$BIN" "$T/tmp"
TMPDIR=$T/tmp
PATH=$BIN:$PATH
export TMPDIR PATH

# ── stubs ────────────────────────────────────────────────────────────────────

cat >"$BIN/systemctl" <<'EOF'
#!/bin/sh
case $1 in
  show)
    echo "show $*" >>"$STUB_LOG"
    [ -z "$STUB_SHOW_FAIL" ] || exit 1
    echo "$STUB_STATE"
    ;;
  stop | start) echo "$1 $2" >>"$STUB_LOG" ;;
esac
exit 0
EOF

cat >"$BIN/pgrep" <<'EOF'
#!/bin/sh
echo "pgrep $*" >>"$STUB_LOG"
[ "$STUB_PGREP" = yes ]
EOF

cat >"$BIN/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >>"$STUB_LOG"
if [ "$STUB_BEAT" = yes ]; then
  v=$(cat "$STUB_BEAT_FILE")
  echo $((v + 500)) >"$STUB_BEAT_FILE"
fi
exit 0
EOF

cat >"$BIN/age" <<'EOF'
#!/bin/sh
out=
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
  esac
  shift
done
cat >"$out"
EOF

cat >"$BIN/rclone" <<'EOF'
#!/bin/sh
shift 2
case $1 in
  copyto)
    echo "upload $3" >>"$STUB_LOG"
    [ -z "$STUB_RCLONE_FAIL" ] || exit 1
    mkdir -p "$STUB_REMOTE"
    cp "$2" "$STUB_REMOTE/${3##*/}"
    ;;
  size)
    n=$(wc -c <"$STUB_REMOTE/${3##*/}" | tr -d ' ')
    echo "{\"count\":1,\"bytes\":$((n + STUB_RCLONE_SIZE_ADD))}"
    ;;
esac
exit 0
EOF

cat >"$BIN/curl" <<'EOF'
#!/bin/sh
echo "curl $*" >>"$STUB_LOG"
[ -z "$STUB_CURL_FAIL" ] || exit 22
exit 0
EOF

cat >"$BIN/tar" <<EOF
#!/bin/sh
if [ -n "\$STUB_TAR_FAIL" ]; then
  printf 'partial'
  exit 2
fi
exec "$REAL_TAR" "\$@"
EOF

chmod +x "$BIN"/*

STUB_LOG=$LOG
STUB_REMOTE=$REMOTE
STUB_BEAT_FILE=
STUB_STATE=active
STUB_PGREP=no
STUB_BEAT=no
STUB_SHOW_FAIL=
STUB_TAR_FAIL=
STUB_RCLONE_FAIL=
STUB_RCLONE_SIZE_ADD=0
STUB_CURL_FAIL=
PING=
export STUB_LOG STUB_REMOTE STUB_BEAT_FILE STUB_STATE STUB_PGREP STUB_BEAT
export STUB_SHOW_FAIL STUB_TAR_FAIL STUB_RCLONE_FAIL STUB_RCLONE_SIZE_ADD STUB_CURL_FAIL

# ── tree builders ────────────────────────────────────────────────────────────

# layout1 | layout2:<accounts> | empty | layout2-nokey | layout1-nokey
mktree() {
  rm -rf "$ROOT"
  mkdir -p "$ROOT/data" "$ROOT/secrets"
  case $1 in
    layout1)
      echo head >"$ROOT/data/head"
      echo key >"$ROOT/secrets/key.hex"
      ;;
    layout1-nokey)
      echo head >"$ROOT/data/head"
      ;;
    layout2:*)
      echo 2 >"$ROOT/data/layout"
      i=1
      while [ "$i" -le "${1#layout2:}" ]; do
        mkdir -p "$ROOT/data/accounts/acct$i" "$ROOT/secrets/accounts/acct$i"
        echo head >"$ROOT/data/accounts/acct$i/head"
        echo key >"$ROOT/secrets/accounts/acct$i/key.hex"
        i=$((i + 1))
      done
      ;;
    layout2-nokey)
      echo 2 >"$ROOT/data/layout"
      mkdir -p "$ROOT/data/accounts/acct1" "$ROOT/secrets/accounts/acct1"
      echo head >"$ROOT/data/accounts/acct1/head"
      ;;
    empty) ;;
  esac
}

# mklock <generation> <owner stamp>
mklock() {
  mkdir -p "$ROOT/data/.lock/gen.$1"
  echo "$2" >"$ROOT/data/.lock/gen.$1/owner"
}

# ── rows ─────────────────────────────────────────────────────────────────────

ROW=
ROW_BAD=0
CROSS=0
row_end() {
  [ -n "$ROW" ] || return 0
  if grep -q -E '^(stop|start|upload|curl|sleep|pgrep) ' "$LOG"; then
    CROSS=$((CROSS + 1))
  fi
  if [ "$ROW_BAD" = 0 ]; then echo "ok   $ROW"; else echo "FAIL $ROW"; fi
}
row() {
  row_end
  ROW=$1
  ROW_BAD=0
  : >"$LOG"
  rm -rf "$REMOTE" "${TMPDIR:?}"/*
  STUB_STATE=active STUB_PGREP=no STUB_BEAT=no STUB_BEAT_FILE=
  STUB_SHOW_FAIL='' STUB_TAR_FAIL='' STUB_RCLONE_FAIL='' STUB_RCLONE_SIZE_ADD=0
  STUB_CURL_FAIL=
  PING=
  mktree layout1
}
bad() {
  ROW_BAD=1
  echo "     $1"
}

run_backup() {
  {
    echo "PDS_ROOT=$ROOT"
    echo "PDS_UNIT=pds"
    echo "AGE_RECIPIENT=age1stub"
    echo "RCLONE_CONFIG_PATH=$T/rclone.conf"
    echo "RCLONE_REMOTE=stub:bucket"
    [ -z "$PING" ] || echo "BACKUP_PING_URL=$PING"
  } >"$CONF"
  RC=0
  PDS_BACKUP_CONFIG=$CONF sh "$SUT" >"$T/out" 2>"$T/err" || RC=$?
}

want_rc() {
  [ "$RC" = "$1" ] || bad "exit code $RC, wanted $1 ($(tr '\n' ' ' <"$T/err"))"
}
# The stop and start calls, in order, as "stop pds,start pds,".
want_calls() {
  got=$(grep -E '^(stop|start) ' "$LOG" | tr '\n' ',')
  [ "$got" = "$1" ] || bad "systemctl calls '$got', wanted '$1'"
}
want_uploads() {
  got=0
  # shellcheck disable=SC2012
  [ ! -d "$REMOTE" ] || got=$(ls "$REMOTE" | wc -l | tr -d ' ')
  [ "$got" = "$1" ] || bad "$got objects uploaded, wanted $1"
}
want_said() {
  cat "$T/out" "$T/err" | grep -q -- "$1" || bad "no message matching '$1'"
}
want_logged() {
  grep -q -- "$1" "$LOG" || bad "no stub call matching '$1'"
}
want_not_logged() {
  ! grep -q -- "$1" "$LOG" || bad "unexpected stub call matching '$1'"
}
want_workdir_gone() {
  [ -z "$(ls "$TMPDIR")" ] || bad "scratch directory left behind"
}

suite() {
  ROW=

  row 'active: stop, archive, start, upload'
  run_backup
  want_rc 0
  want_calls 'stop pds,start pds,'
  want_uploads 1
  want_workdir_gone

  row 'activating: treated as active'
  STUB_STATE=activating
  run_backup
  want_rc 0
  want_calls 'stop pds,start pds,'
  want_uploads 1

  row 'reloading: treated as active'
  STUB_STATE=reloading
  run_backup
  want_rc 0
  want_calls 'stop pds,start pds,'
  want_uploads 1

  row 'inactive, nobody running: archive, do not start'
  STUB_STATE=inactive
  run_backup
  want_rc 0
  want_calls ''
  want_uploads 1
  want_workdir_gone

  row 'inactive, a pdsd process running: refuse, name the holder'
  STUB_STATE=inactive STUB_PGREP=yes
  mklock 0 1700000000000
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0
  want_said 'pdsd process'
  want_workdir_gone

  row 'inactive, lock owner beating, no pdsd process: refuse'
  STUB_STATE=inactive
  mklock 2 1700000000000
  mklock 10 1700000000100
  STUB_BEAT=yes STUB_BEAT_FILE=$ROOT/data/.lock/gen.10/owner
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0
  want_said 'heartbeat'
  want_logged 'sleep 4'

  row 'inactive, lock owner unchanged (killed run): archive, do not start'
  STUB_STATE=inactive
  mklock 0 1700000000000
  run_backup
  want_rc 0
  want_calls ''
  want_uploads 1
  want_logged 'sleep 4'

  row 'inactive, newest generation is stale though an older one beats: archive'
  STUB_STATE=inactive
  mklock 2 1700000000000
  mklock 10 1700000000100
  STUB_BEAT=yes STUB_BEAT_FILE=$ROOT/data/.lock/gen.2/owner
  run_backup
  want_rc 0
  want_calls ''
  want_uploads 1

  row 'failed: archive, do not start'
  STUB_STATE=failed
  run_backup
  want_rc 0
  want_calls ''
  want_uploads 1

  row 'an unlisted state: refuse'
  STUB_STATE=deactivating
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0

  row 'the state cannot be read: refuse'
  STUB_SHOW_FAIL=yes
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0

  row 'floor: layout 1 passes'
  run_backup
  want_rc 0
  want_said 'layout 1, 1 account(s)'
  want_uploads 1

  row 'floor: layout 2 with two accounts passes'
  mktree layout2:2
  run_backup
  want_rc 0
  want_said 'layout 2, 2 account(s)'
  want_uploads 1

  row 'floor: an empty data/ is refused, nothing uploaded, unit restarted'
  mktree empty
  run_backup
  want_rc 1
  want_calls 'stop pds,start pds,'
  want_uploads 0
  want_said 'no data/head'

  row 'floor: layout 2 with no account is refused'
  mktree layout2:0
  run_backup
  want_rc 1
  want_uploads 0
  want_said 'no data/accounts'

  row 'floor: layout 2 account without its key is refused'
  mktree layout2-nokey
  run_backup
  want_rc 1
  want_uploads 0
  want_said 'acct1 has no secrets/accounts/acct1/key.hex'

  row 'floor: layout 1 without its key is refused'
  mktree layout1-nokey
  run_backup
  want_rc 1
  want_uploads 0

  row 'a failing tar: exit 1, nothing uploaded, unit restarted'
  STUB_TAR_FAIL=yes
  run_backup
  want_rc 1
  want_calls 'stop pds,start pds,'
  want_uploads 0
  want_said 'tar failed'
  want_workdir_gone

  row 'a failing tar on a stopped unit: unit stays stopped'
  STUB_STATE=inactive STUB_TAR_FAIL=yes
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0

  row 'a failing upload: exit 1, started once, nothing uploaded'
  STUB_RCLONE_FAIL=yes
  run_backup
  want_rc 1
  want_calls 'stop pds,start pds,'
  want_uploads 0
  want_said 'rclone upload failed'

  row 'a short remote object: exit 1'
  STUB_RCLONE_SIZE_ADD=-1
  run_backup
  want_rc 1
  want_said 'bytes'

  row 'ping: fetched once after a good run'
  PING=https://ping.invalid/abc
  run_backup
  want_rc 0
  want_logged 'curl -fsS --max-time 20 https://ping.invalid/abc'
  want_uploads 1

  row 'ping: a failed fetch is logged and the run still succeeds'
  PING=https://ping.invalid/abc STUB_CURL_FAIL=yes
  run_backup
  want_rc 0
  want_said 'ping failed'
  want_logged 'curl '

  row 'ping: not configured, not fetched'
  run_backup
  want_rc 0
  want_not_logged 'curl '

  row 'ping: not fetched when the run failed'
  PING=https://ping.invalid/abc STUB_RCLONE_FAIL=yes
  run_backup
  want_rc 1
  want_not_logged 'curl '

  row_end
}

# ── run ──────────────────────────────────────────────────────────────────────

SUT=$REAL_SCRIPT
suite >"$T/main.out"
cat "$T/main.out"
MAIN_ROWS=$(grep -c -E '^(ok  |FAIL)' "$T/main.out")
MAIN_FAIL=$(grep -c '^FAIL' "$T/main.out")
CROSSING=$CROSS

# A mutant of the script must turn the named row red.
MUT_BAD=0
mutant() { # <label> <sed expression> <row that must go red>
  sed -e "$2" "$REAL_SCRIPT" >"$T/mutant.sh"
  if cmp -s "$REAL_SCRIPT" "$T/mutant.sh"; then
    echo "FAIL mutant '$1' changed nothing"
    MUT_BAD=$((MUT_BAD + 1))
    return 0
  fi
  SUT=$T/mutant.sh
  suite >"$T/mutant.out"
  reds=$(grep -c '^FAIL' "$T/mutant.out")
  if grep -q "^FAIL $3\$" "$T/mutant.out"; then
    echo "ok   mutant '$1': $reds row(s) red, including '$3'"
  else
    echo "FAIL mutant '$1': row '$3' stayed green"
    MUT_BAD=$((MUT_BAD + 1))
  fi
}

# shellcheck disable=SC2016
mutant 'trap starts unconditionally' \
  's/^  if \[ "\$we_stopped" = yes \]; then$/  if true; then/' \
  'inactive, nobody running: archive, do not start'
mutant 'pgrep dropped' \
  's/if pgrep -x pdsd >\/dev\/null 2>&1; then/if false; then/' \
  'inactive, a pdsd process running: refuse, name the holder'
# shellcheck disable=SC2016
mutant 'heartbeat read dropped' \
  's/if \[ "\$(lock_beat)" != "\$first" \]; then/if false; then/' \
  'inactive, lock owner beating, no pdsd process: refuse'
mutant 'content floor dropped' \
  's/^content_floor$/:/' \
  'floor: an empty data/ is refused, nothing uploaded, unit restarted'

echo
echo "$MAIN_ROWS rows, $MAIN_FAIL failing; $CROSSING rows made a side-effecting stub call; 4 mutants, $MUT_BAD not caught"
if [ "$MAIN_FAIL" = 0 ] && [ "$MUT_BAD" = 0 ] && [ "$MAIN_ROWS" -gt 0 ]; then
  echo PASS
  exit 0
fi
echo FAIL
exit 1
