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
#              failed: archive, never start; any other state, a unit that is
#              not loaded (not-found, masked) and an unreadable state: exit 1
#   signals    a TERM to the shell alone, mid-archive, exits 143, starts the
#              unit once and uploads nothing
#   floor      layout 1 and layout 2 trees pass; an empty data/, a layout-2
#              tree without an account, and an account without its key refuse
#              before anything is uploaded
#   failures   a failing tar, a failing upload and a short remote object exit
#              1 with nothing uploaded, restarting the unit only when this run
#              stopped it
#   ping       BACKUP_PING_URL is fetched after a good run, a failed fetch is
#              logged and the run still exits 0, nothing is fetched when the
#              run failed, when the remote size read-back is wrong, or when
#              no URL is configured
#
# The systemctl stub accepts only `show -p LoadState -p ActiveState <unit>`
# and `stop|start <unit>`; any other call is logged as BAD STUB CALL and fails
# the row that made it.
#
# The gate then breaks the script seven ways and requires the named row to go
# red under each: the trap starting the unit unconditionally, pgrep dropped,
# the heartbeat read dropped, the content floor dropped, the state read from
# another property, the TERM trap dropped, the ping sent before the size
# read-back.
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
REAL_SLEEP=$(command -v sleep) || { echo 'sleep is required' >&2; exit 2; }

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
# A call the script has no business making is recorded and refused, so a row
# cannot pass on a stub that answers whatever it is asked.
ALL="$*"
bad() {
  echo "BAD STUB CALL: $ALL" >>"$STUB_LOG"
  exit 99
}
case $1 in
  show)
    shift
    load=
    active=
    unit=
    while [ $# -gt 0 ]; do
      case $1 in
        -p)
          shift
          case ${1:-} in
            LoadState) load=yes ;;
            ActiveState) active=yes ;;
            *) bad ;;
          esac
          ;;
        -*) bad ;;
        *)
          [ -z "$unit" ] || bad
          unit=$1
          ;;
      esac
      shift
    done
    [ -n "$load" ] && [ -n "$active" ] && [ "$unit" = "$STUB_UNIT" ] || bad
    echo "show $ALL" >>"$STUB_LOG"
    [ -z "$STUB_SHOW_FAIL" ] || exit 1
    echo "ActiveState=$STUB_STATE"
    echo "LoadState=$STUB_LOAD"
    ;;
  stop | start)
    [ $# = 2 ] && [ "$2" = "$STUB_UNIT" ] || bad
    echo "$1 $2" >>"$STUB_LOG"
    # The first start of a row fails when asked to; the retry succeeds.
    if [ "$1" = start ] && [ -n "$STUB_START_FAIL_ONCE" ] && [ ! -e "$STUB_START_MARK" ]; then
      : >"$STUB_START_MARK"
      exit 1
    fi
    ;;
  *) bad ;;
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
if [ -n "\$STUB_TAR_SLEEP" ]; then
  : >"\$STUB_TAR_MARK"
  "$REAL_SLEEP" 2
fi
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
STUB_UNIT=pds
STUB_STATE=active
STUB_LOAD=loaded
STUB_PGREP=no
STUB_BEAT=no
STUB_SHOW_FAIL=
STUB_TAR_FAIL=
STUB_TAR_SLEEP=
STUB_TAR_MARK=$T/tar.mark
STUB_RCLONE_FAIL=
STUB_RCLONE_SIZE_ADD=0
STUB_CURL_FAIL=
STUB_START_FAIL_ONCE=
STUB_START_MARK=$T/start.mark
PING=
export STUB_START_FAIL_ONCE STUB_START_MARK
export STUB_LOG STUB_REMOTE STUB_BEAT_FILE STUB_UNIT STUB_STATE STUB_LOAD STUB_PGREP STUB_BEAT
export STUB_SHOW_FAIL STUB_TAR_FAIL STUB_TAR_SLEEP STUB_TAR_MARK STUB_RCLONE_FAIL
export STUB_RCLONE_SIZE_ADD STUB_CURL_FAIL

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
  rm -rf "$REMOTE" "${TMPDIR:?}"/* "$STUB_TAR_MARK" "$STUB_START_MARK"
  STUB_START_FAIL_ONCE=
  STUB_STATE=active STUB_LOAD=loaded STUB_PGREP=no STUB_BEAT=no STUB_BEAT_FILE=
  STUB_SHOW_FAIL='' STUB_TAR_FAIL='' STUB_TAR_SLEEP='' STUB_RCLONE_FAIL='' STUB_RCLONE_SIZE_ADD=0
  STUB_CURL_FAIL=
  PING=
  mktree layout1
}
bad() {
  ROW_BAD=1
  echo "     $1"
}

write_config() {
  {
    echo "PDS_ROOT=$ROOT"
    echo "PDS_UNIT=$STUB_UNIT"
    echo "AGE_RECIPIENT=age1stub"
    echo "RCLONE_CONFIG_PATH=$T/rclone.conf"
    echo "RCLONE_REMOTE=stub:bucket"
    [ -z "$PING" ] || echo "BACKUP_PING_URL=$PING"
  } >"$CONF"
}

# A stub call the row did not expect fails the row, whatever else it checked.
check_stub_calls() {
  ! grep -q '^BAD STUB CALL' "$LOG" || bad "$(grep '^BAD STUB CALL' "$LOG" | head -1)"
}

run_backup() {
  write_config
  RC=0
  PDS_BACKUP_CONFIG=$CONF sh "$SUT" >"$T/out" 2>"$T/err" || RC=$?
  check_stub_calls
}

# Runs the script, waits for the stub tar to be under way, then sends TERM to
# the shell alone (not its process group), as `kill <pid>` would.
run_backup_term() {
  write_config
  RC=0
  PDS_BACKUP_CONFIG=$CONF sh "$SUT" >"$T/out" 2>"$T/err" &
  pid=$!
  n=0
  while [ ! -e "$STUB_TAR_MARK" ] && [ "$n" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    "$REAL_SLEEP" 0.1
    n=$((n + 1))
  done
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || RC=$?
  check_stub_calls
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
want_not_said() {
  ! cat "$T/out" "$T/err" | grep -q -- "$1" || bad "unexpected message matching '$1'"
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
  want_said 'cannot read the state'

  row 'the unit is not loaded (not-found reads inactive): refuse before anything runs'
  STUB_STATE=inactive STUB_LOAD=not-found
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0
  want_said 'not loaded (LoadState=not-found)'
  want_not_logged 'pgrep'
  want_workdir_gone

  row 'the unit is masked: refuse'
  STUB_STATE=inactive STUB_LOAD=masked
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0
  want_said 'not loaded (LoadState=masked)'

  row 'the load state is unreadable: refuse before anything runs'
  STUB_STATE=active STUB_LOAD=
  run_backup
  want_rc 1
  want_calls ''
  want_uploads 0
  want_said 'cannot read the load state'
  want_workdir_gone

  row 'the restart after the archive fails once: the exit trap retries it'
  STUB_START_FAIL_ONCE=yes
  run_backup
  want_rc 1
  want_calls 'stop pds,start pds,start pds,'
  want_uploads 0
  want_not_said 'FAILED to restart'
  want_workdir_gone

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

  row 'a TERM to the shell alone during the tar: exit 143, started once, nothing uploaded'
  STUB_TAR_SLEEP=yes
  run_backup_term
  want_rc 143
  want_calls 'stop pds,start pds,'
  want_uploads 0
  want_not_said 'empty archive'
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

  row 'ping: not fetched when the remote size read-back is wrong'
  PING=https://ping.invalid/abc STUB_RCLONE_SIZE_ADD=-1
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
mutant_check() { # <label> <row that must go red>; the mutant is in $T/mutant.sh
  if cmp -s "$REAL_SCRIPT" "$T/mutant.sh"; then
    echo "FAIL mutant '$1' changed nothing"
    MUT_BAD=$((MUT_BAD + 1))
    return 0
  fi
  SUT=$T/mutant.sh
  suite >"$T/mutant.out"
  reds=$(grep -c '^FAIL' "$T/mutant.out")
  if grep -q "^FAIL $2\$" "$T/mutant.out"; then
    echo "ok   mutant '$1': $reds row(s) red, including '$2'"
  else
    echo "FAIL mutant '$1': row '$2' stayed green"
    MUT_BAD=$((MUT_BAD + 1))
  fi
}
mutant() { # <label> <sed expression> <row that must go red>
  sed -e "$2" "$REAL_SCRIPT" >"$T/mutant.sh"
  mutant_check "$1" "$3"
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
mutant 'state read from SubState' \
  's/systemctl show -p LoadState -p ActiveState/systemctl show -p LoadState -p SubState/' \
  'active: stop, archive, start, upload'
# shellcheck disable=SC2016
mutant 'TERM trap dropped' \
  "s/^trap 'exit 143' TERM\$/:/" \
  'a TERM to the shell alone during the tar: exit 143, started once, nothing uploaded'
# shellcheck disable=SC2016
mutant 'load state check dropped' \
  "s/^  '')\$/  never-matches)/" \
  'the load state is unreadable: refuse before anything runs'
# shellcheck disable=SC2016
mutant 'restart marked done before it succeeds' \
  's/^  systemctl start "\$PDS_UNIT"$/  we_stopped=no; systemctl start "$PDS_UNIT"/' \
  'the restart after the archive fails once: the exit trap retries it'
# The ping moves to between the upload and the size read-back.
awk '
  /^REMOTE_BYTES=\$\(rclone/ { print "[ -z \"${BACKUP_PING_URL:-}\" ] || curl -fsS --max-time 20 \"$BACKUP_PING_URL\" >/dev/null || log \"ping failed\"" }
  /^if \[ -n "\$\{BACKUP_PING_URL:-\}" \]; then$/ { skip = 3 }
  skip > 0 { skip--; next }
  { print }
' "$REAL_SCRIPT" >"$T/mutant.sh"
mutant_check 'ping before the size read-back' \
  'ping: not fetched when the remote size read-back is wrong'

echo
echo "$MAIN_ROWS rows, $MAIN_FAIL failing; $CROSSING rows made a side-effecting stub call; 9 mutants, $MUT_BAD not caught"
if [ "$MAIN_FAIL" = 0 ] && [ "$MUT_BAD" = 0 ] && [ "$MAIN_ROWS" -gt 0 ]; then
  echo PASS
  exit 0
fi
echo FAIL
exit 1
