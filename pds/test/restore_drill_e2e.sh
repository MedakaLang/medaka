#!/bin/sh
# shell-because: external-harness — the subject is pds/tools/restore_drill.sh, a POSIX script that extracts a tar, runs the built pdsd (upgrade-layout, serve, account export and import) over the restored directories as child processes and kills them by pid; no native test vehicle spawns a binary and holds it
# The restore drill, through the built binary over tars of the layout-1
# fixture and of the same fixture after `upgrade-layout`:
#
#   1. passes: a layout-1 archive with and without --password-file, a layout-2
#      archive with and without it, an archive holding a stray password (the
#      drill deletes it from its copy and says so), the default work directory
#      with --keep; each pass prints its seven steps, ends `restore_drill: PASS`,
#      prints neither the key, the token secret nor the password, leaves no
#      server running and no work directory (but --keep's);
#   2. refuses before writing anything, exit 1 with a reason, a fix line and a
#      `FAIL refused` last line: a --work or --archive under /opt/pds, a -dirty
#      --pdsd, a link, a hard link, a fifo, an absolute path and a `..` among the
#      archive's members, a password file that is not mode 0600, a missing
#      --hostname, a layout-1 archive without --did, a --work that is a symbolic
#      link to an empty directory (with and without a trailing slash; the
#      target must survive);
#   3. mutations, one per check, each red at the named step with the named
#      message: a wrong --expect-rev, --expect-records and --expect-blobs, a
#      blob byte altered in a layout-1 and in a layout-2 archive, a truncated
#      tar, a layout-2 archive asked for under another --did, an export
#      bundle whose head was put back to the fixture's (it imports, and serves
#      a getRepo that is not the restored server's), and a server whose printed
#      config line says relay=yes or bind=0.0.0.0 (a wrapper rewrites the line;
#      the drill must kill that server before the first request);
#   4. mutants of the drill itself: a copy without the trailing-slash strip and
#      a copy without the two config-line checks must each turn the rows above
#      that grade them red.
#
# Every directory is in this script's own mktemp directory, every server binds
# 127.0.0.1 with `--port 0` and no relay, and every server is started through
# a wrapper that records its pid, so the script can require that none is left.
#
# Knobs: PDSD=<binary> grades that binary and skips the build; MEDAKA_ROOT=<repo
# root> (default: this script's checkout).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=${MEDAKA_ROOT:-$(cd "$HERE/../.." && pwd)}
MEDAKA=${MEDAKA:-"$ROOT/medaka"}
FIXTURE="$ROOT/pds/fixtures/layout1"
DRILL="$ROOT/pds/tools/restore_drill.sh"
DID='did:plc:rehearsallayoutone0001'
HANDLE='rehearsal.test'
HOST='pds.rehearsal.test'
REV='3n2jg4jnze222'

WORK=$(mktemp -d "${TMPDIR:-/tmp}/restore-drill-e2e.XXXXXX")
OUT="$WORK/o"
mkdir -p "$OUT" "$WORK/a" "$WORK/t"
: > "$WORK/pids"
KEEPDIRS=''

cleanup() {
  while read -r pid; do
    kill "$pid" 2> /dev/null || true
  done < "$WORK/pids"
  for kd in $KEEPDIRS; do rm -rf "$kd"; done
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

START_TIME=$(date +%s)

die() {
  echo "FAIL: $1" >&2
  exit 1
}

[ -d "$FIXTURE" ] || die "missing fixture $FIXTURE"
[ -r "$DRILL" ] || die "missing $DRILL"

# ── portability: dash, Linux and macOS ──────────────────────────────────────
if command -v timeout > /dev/null 2>&1; then
  run_t() { timeout "$@"; }
else
  run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
fi
file_mode() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }

# ── the binary under test ───────────────────────────────────────────────────
if [ -z "${PDSD:-}" ]; then
  [ -x "$MEDAKA" ] || die "build medaka first (missing $MEDAKA)"
  # Stamped as a deployed pdsd is: this builds it as pds/test/upgrade_layout_e2e.sh does.
  MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$ROOT/pds/serve.mdk" \
    -o "$WORK/pdsd" --stamp-build > "$WORK/build.log" 2>&1 || {
    cat "$WORK/build.log" >&2
    die 'native serve.mdk build failed'
  }
  PDSD="$WORK/pdsd"
fi
[ -x "$PDSD" ] || die "PDSD is not executable: $PDSD"
PDSD_VERSION=$("$PDSD" --version 2> /dev/null) || die "$PDSD does not answer --version"
case "$PDSD_VERSION" in
  *-dirty*) die "the pdsd under test is a dirty build ($PDSD_VERSION): commit, or pass a clean PDSD=" ;;
esac

# The drill's --pdsd: the real binary behind a wrapper that records the pid of
# every server start, and that, when asked, puts the fixture's original head
# into an export bundle after `account export` wrote it.
WRAP="$WORK/pdsd-wrap"
cat > "$WRAP" << 'EOF'
#!/bin/sh
if [ "${1:-}" = '--hostname' ]; then echo "$$" >> "$WRAP_PIDS"; fi
if [ "${1:-} ${2:-}" = 'account export' ] && [ -n "${WRAP_HEAD_FROM:-}" ]; then
  "$WRAP_REAL" "$@"
  rc=$?
  for h in exports/*/data/accounts/*/head; do cp "$WRAP_HEAD_FROM" "$h"; done
  exit $rc
fi
exec "$WRAP_REAL" "$@"
EOF
chmod 755 "$WRAP"
WRAP_REAL=$PDSD
WRAP_PIDS="$WORK/pids"
export WRAP_REAL WRAP_PIDS
printf '#!/bin/sh\necho "pdsd 0.1.0 (0123456789-dirty, built 2026-01-01)"\n' > "$WORK/stub-dirty"
chmod 755 "$WORK/stub-dirty"

# A --pdsd that serves with the real binary but rewrites the first occurrence of
# WRAP_CFG_FROM to WRAP_CFG_TO inside the `serve: config` line on its way to
# stdout, so the drill is shown a config line the server did not print. Other
# verbs run unchanged. The wrapper records its own pid and the server's, and
# passes a TERM on to the server, so a refused start leaves nothing running.
WRAPCFG="$WORK/pdsd-cfg"
cat > "$WRAPCFG" << 'EOF'
#!/bin/sh
if [ "${1:-}" != '--hostname' ]; then exec "$WRAP_REAL" "$@"; fi
fifo="$WRAP_TMP/cfg-fifo.$$"
mkfifo "$fifo"
awk -v f="$WRAP_CFG_FROM" -v t="$WRAP_CFG_TO" '
  /^serve: config / { i = index($0, f); if (i > 0) $0 = substr($0, 1, i - 1) t substr($0, i + length(f)) }
  { print; fflush() }' < "$fifo" &
"$WRAP_REAL" "$@" > "$fifo" &
child=$!
echo "$$" >> "$WRAP_PIDS"
echo "$child" >> "$WRAP_PIDS"
trap 'kill "$child" 2> /dev/null; wait "$child"; wait; rm -f "$fifo"; exit 0' TERM INT
wait "$child"
wait
rm -f "$fifo"
EOF
chmod 755 "$WRAPCFG"
WRAP_TMP=$WORK
export WRAP_TMP

KEYHEX=$(tr -d '\n' < "$FIXTURE/secrets/key.hex")
TOKENHEX=$(tr -d '\n' < "$FIXTURE/secrets/token.hex")
PASSWORD='test-only rehearsal password'
PWFILE="$WORK/a/password"
printf '%s\n' "$PASSWORD" > "$PWFILE"
chmod 600 "$PWFILE"
BADPW="$WORK/a/password-loose"
printf '%s\n' "$PASSWORD" > "$BADPW"
chmod 644 "$BADPW"

# ── the row bookkeeping ─────────────────────────────────────────────────────
CASES=0
CROSSING=0
MUTATIONS=0
FAILED=0
FAILED_ROWS=''
ROW=''
ROWBAD=0
ROWCROSS=0
ROWMUT=0
MUT_LINES=''

row_start() {
  ROW=$1
  ROWBAD=0
  ROWCROSS=0
  ROWMUT=0
}
row_fail() {
  ROWBAD=1
  printf 'FAIL %s: %s\n' "$ROW" "$1" >&2
}
row_end() {
  CASES=$((CASES + 1))
  [ "$ROWCROSS" = 0 ] || CROSSING=$((CROSSING + 1))
  [ "$ROWMUT" = 0 ] || [ "$ROWBAD" -ne 0 ] || MUTATIONS=$((MUTATIONS + 1))
  if [ "$ROWBAD" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    FAILED_ROWS="$FAILED_ROWS  $ROW
"
  fi
}

last_line() { tail -n 1 "$1" 2> /dev/null; }
cut200() { cut -c1-200; }

# ── the archives ────────────────────────────────────────────────────────────
TN=0
# new_tree: a copy of the layout-1 fixture, modes as the layout-1 server leaves them.
new_tree() {
  TN=$((TN + 1))
  T="$WORK/t/$TN"
  mkdir -p "$T"
  cp -R "$FIXTURE/." "$T"
  chmod -R go-rwx "$T"
  chmod -R u+rwX "$T"
}
# make_tar DIR OUT: the archive the way backup.sh makes it.
make_tar() { tar -cpf "$2" -C "$1" data secrets || die "cannot tar $1"; }

new_tree
make_tar "$T" "$WORK/a/layout1.tar"

new_tree
( cd "$T" && "$PDSD" upgrade-layout --did "$DID" --handle "$HANDLE" --hostname "$HOST" ) < /dev/null > "$WORK/upgrade.out" 2>&1 \
  || { cat "$WORK/upgrade.out" >&2; die 'upgrade-layout over the fixture failed'; }
[ -f "$T/data/layout" ] || die 'the upgraded fixture has no data/layout'
L2TREE=$T
make_tar "$T" "$WORK/a/layout2.tar"

# ── running the drill ───────────────────────────────────────────────────────
WN=0
DRC=0
# drill OUTBASE ARGS...: the drill with its own --work, bounded by 300 s.
drill() {
  db=$1
  shift
  WN=$((WN + 1))
  DWORK="$WORK/w$WN"
  run_t 300 sh "$DRILL" "$@" --work "$DWORK" < /dev/null > "$db.out" 2> "$db.err"
  DRC=$?
}

no_secret_in() {
  for nf in "$@"; do
    grep -F -q -- "$KEYHEX" "$nf" 2> /dev/null && row_fail "$nf prints the signing key"
    grep -F -q -- "$TOKENHEX" "$nf" 2> /dev/null && row_fail "$nf prints the session-token secret"
    grep -F -q -- "$PASSWORD" "$nf" 2> /dev/null && row_fail "$nf prints the password"
  done
  return 0
}

# no_server_left: every server the wrapper recorded is gone.
no_server_left() {
  while read -r pid; do
    if kill -0 "$pid" 2> /dev/null; then row_fail "server $pid is still running"; kill "$pid" 2> /dev/null; fi
  done < "$WORK/pids"
  : > "$WORK/pids"
}

# passes OUTBASE ARGS...: the drill passes, with its seven steps and the work
# directory gone.
passes() {
  pb=$1
  shift
  ROWCROSS=1
  drill "$pb" "$@"
  [ "$DRC" = 0 ] || row_fail "exit $DRC: $(first_failure "$pb")"
  [ "$(last_line "$pb.out")" = 'restore_drill: PASS' ] || row_fail "last line is [$(last_line "$pb.out" | cut200)]"
  for ps in 1 2 3 4 5 6 7; do
    grep -q "^restore_drill: step $ps: " "$pb.out" || row_fail "no 'step $ps' line"
  done
  [ ! -e "$DWORK" ] || row_fail "the work directory $DWORK is still there"
  no_secret_in "$pb.out" "$pb.err"
  no_server_left
}

first_failure() { sed -n 's/^restore_drill: step [0-9]* FAILED: //p;s/^restore_drill: refused: //p' "$1.err" | head -n 1 | cut200; }

# red OUTBASE STEPNAME TEXT ARGS...: the drill exits 1, its last line names the
# step that failed, its stderr carries TEXT, no server and no work directory
# are left.
red() {
  rb=$1
  rs=$2
  rt=$3
  shift 3
  ROWCROSS=1
  ROWMUT=1
  drill "$rb" "$@"
  [ "$DRC" = 1 ] || row_fail "exit $DRC, want 1"
  case "$(last_line "$rb.out")" in
    "restore_drill: FAIL step "[0-9]*": $rs") ;;
    *) row_fail "last line is [$(last_line "$rb.out" | cut200)], want 'FAIL step N: $rs'" ;;
  esac
  grep -F -q -- "$rt" "$rb.err" || row_fail "stderr lacks [$rt]: $(first_failure "$rb")"
  [ ! -e "$DWORK" ] || row_fail "the work directory $DWORK is still there"
  no_secret_in "$rb.out" "$rb.err"
  no_server_left
  MUT_LINES="$MUT_LINES  $ROW: red at $rs: $(last_line "$rb.out" | cut200) / $(first_failure "$rb")
"
}

# refuses OUTBASE TEXT ARGS...: exit 1 before anything is written.
refuses() {
  fb=$1
  ft=$2
  shift 2
  drill "$fb" "$@"
  [ "$DRC" = 1 ] || row_fail "exit $DRC, want 1"
  head -n 1 "$fb.err" | grep -F -q -- "restore_drill: refused: $ft" || row_fail "first stderr line lacks [$ft]: $(head -n 1 "$fb.err" | cut200)"
  sed -n 2p "$fb.err" | grep -q '^restore_drill: to fix: ' || row_fail 'no fix line'
  [ "$(last_line "$fb.out")" = 'restore_drill: FAIL refused (nothing was written)' ] || row_fail "last line is [$(last_line "$fb.out" | cut200)]"
  [ ! -e "$DWORK" ] || row_fail "a refusal created the work directory $DWORK"
  grep -q '^restore_drill: step [2-9]' "$fb.out" && row_fail 'a refusal got past the admission step'
  no_server_left
}

L1="--hostname $HOST --did $DID --handle $HANDLE"
EXPECT="--expect-rev $REV --expect-records 1 --expect-blobs 1"

# ── 1. passes ───────────────────────────────────────────────────────────────
row_start 'layout 1 archive, expected values, no password file'
passes "$OUT/p1" --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 $EXPECT
grep -q '^restore_drill:   layout 1 (no data/layout)' "$OUT/p1.out" || row_fail 'it did not say layout 1'
grep -q 'upgrade-layout --plan: .*nothing was written' "$OUT/p1.out" || row_fail 'the plan was not printed'
grep -q 'upgraded data/ to layout 2' "$OUT/p1.out" || row_fail 'the upgrade was not printed'
grep -q 'head rev equals --expect-rev' "$OUT/p1.out" || row_fail 'the rev was not compared'
grep -q 'record count equals --expect-records' "$OUT/p1.out" || row_fail 'the record count was not compared'
grep -q 'blob count equals --expect-blobs' "$OUT/p1.out" || row_fail 'the blob count was not compared'
grep -q 'no --password-file: login and write skipped' "$OUT/p1.out" || row_fail 'it did not say the write was skipped'
grep -q 'imported getRepo equals the restored server' "$OUT/p1.out" || row_fail 'the import was not compared'
grep -q 'restore_drill:   serve: session-token secret: .*value digest' "$OUT/p1.out" || row_fail 'the secret line and digest were not printed'
row_end

row_start 'layout 1 archive with a password file: login, write, the rev moves'
passes "$OUT/p2" --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 $EXPECT --password-file "$PWFILE"
grep -q 'logged in and wrote' "$OUT/p2.out" || row_fail 'no login and write'
grep -q 'the head rev moved from' "$OUT/p2.out" || row_fail 'the rev did not move'
row_end

row_start 'layout 2 archive: the account is read from data/accounts, no --did or --handle'
passes "$OUT/p3" --archive "$WORK/a/layout2.tar" --pdsd "$WRAP" --hostname "$HOST" $EXPECT
grep -q '^restore_drill:   layout 2 (data/layout exists)' "$OUT/p3.out" || row_fail 'it did not say layout 2'
grep -q 'upgrade-layout' "$OUT/p3.out" && row_fail 'a layout-2 archive was upgraded'
grep -q "account $DID, handle $HANDLE" "$OUT/p3.out" || row_fail 'the account was not read from the archive'
row_end

row_start 'layout 2 archive with a password file, --did and --handle matching'
passes "$OUT/p4" --archive "$WORK/a/layout2.tar" --pdsd "$WRAP" $L1 $EXPECT --password-file "$PWFILE"
grep -q 'the head rev moved from' "$OUT/p4.out" || row_fail 'the rev did not move'
row_end

row_start 'a stray secrets/password in a layout-1 archive is deleted from the copy and said so'
new_tree
printf '%s\n' "$PASSWORD" > "$T/secrets/password"
make_tar "$T" "$WORK/a/stray1.tar"
tar -tf "$WORK/a/stray1.tar" | grep -q '^secrets/password$' || row_fail 'the archive holds no stray password'
passes "$OUT/p5" --archive "$WORK/a/stray1.tar" --pdsd "$WRAP" $L1 $EXPECT
grep -q 'removed secrets/password from the COPY' "$OUT/p5.out" || row_fail 'the removal was not said'
row_end

row_start 'a stray secrets/accounts/<did>/password in a layout-2 archive is deleted from the copy and said so'
cp -R "$L2TREE" "$WORK/t/stray2"
printf '%s\n' "$PASSWORD" > "$WORK/t/stray2/secrets/accounts/$DID/password"
make_tar "$WORK/t/stray2" "$WORK/a/stray2.tar"
passes "$OUT/p6" --archive "$WORK/a/stray2.tar" --pdsd "$WRAP" --hostname "$HOST" $EXPECT
grep -q "removed secrets/accounts/$DID/password from the COPY" "$OUT/p6.out" || row_fail 'the removal was not said'
row_end

row_start 'the default work directory is a 0700 directory under /var/tmp, and --keep leaves it'
ROWCROSS=1
run_t 300 sh "$DRILL" --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --password-file "$PWFILE" --keep < /dev/null > "$OUT/p7.out" 2> "$OUT/p7.err"
DRC=$?
KD=$(sed -n 's/^restore_drill:   kept \(\/var\/tmp\/[^ ]*\) .*/\1/p' "$OUT/p7.out")
KEEPDIRS="$KEEPDIRS $KD"
[ "$DRC" = 0 ] || row_fail "exit $DRC: $(first_failure "$OUT/p7")"
[ "$(last_line "$OUT/p7.out")" = 'restore_drill: PASS' ] || row_fail "last line is [$(last_line "$OUT/p7.out" | cut200)]"
[ -n "$KD" ] && [ -d "$KD" ] || row_fail "no kept directory named: [$KD]"
[ "$(file_mode "$KD")" = 700 ] || row_fail "the kept directory is mode $(file_mode "$KD"), want 700"
[ ! -e "$KD/o/login.json" ] && [ ! -e "$KD/o/auth.curl" ] || row_fail 'the login body or the token file outlived the run'
no_secret_in "$OUT/p7.out" "$OUT/p7.err"
no_server_left
row_end

# ── 2. refusals ─────────────────────────────────────────────────────────────
R_DONE="$WORK/a/layout1.tar"
refusal_row() { row_start "refuses: $1"; }

refusal_row 'an archive under /opt/pds'
refuses "$OUT/r1" '--archive /opt/pds/pds-20261124T040000Z.tar is /opt/pds or under it' --archive /opt/pds/pds-20261124T040000Z.tar --pdsd "$WRAP" $L1
row_end

refusal_row 'a work directory under /opt/pds'
run_t 60 sh "$DRILL" --archive "$R_DONE" --pdsd "$WRAP" $L1 --work /opt/pds/drill-work < /dev/null > "$OUT/r2.out" 2> "$OUT/r2.err"
DRC=$?
[ "$DRC" = 1 ] || row_fail "exit $DRC, want 1"
head -n 1 "$OUT/r2.err" | grep -F -q -- 'restore_drill: refused: --work /opt/pds/drill-work is /opt/pds or under it' || row_fail "first stderr line: $(head -n 1 "$OUT/r2.err" | cut200)"
[ ! -e /opt/pds/drill-work ] || row_fail 'the refusal wrote under /opt/pds'
row_end

refusal_row 'a -dirty --pdsd'
refuses "$OUT/r3" '--pdsd is a dirty build' --archive "$R_DONE" --pdsd "$WORK/stub-dirty" $L1
row_end

refusal_row 'a symbolic link among the archive members'
new_tree
ln -s ../../etc/passwd "$T/data/escape"
make_tar "$T" "$WORK/a/symlink.tar"
refuses "$OUT/r4" '--archive holds a link or a special file' --archive "$WORK/a/symlink.tar" --pdsd "$WRAP" $L1
row_end

refusal_row 'a hard link among the archive members'
new_tree
ln "$T/secrets/key.hex" "$T/data/key-again"
make_tar "$T" "$WORK/a/hardlink.tar"
refuses "$OUT/r5" '--archive holds a link or a special file' --archive "$WORK/a/hardlink.tar" --pdsd "$WRAP" $L1
row_end

refusal_row 'a fifo among the archive members'
new_tree
mkfifo "$T/data/fifo"
make_tar "$T" "$WORK/a/fifo.tar"
refuses "$OUT/r6" '--archive holds a link or a special file' --archive "$WORK/a/fifo.tar" --pdsd "$WRAP" $L1
row_end

refusal_row 'a .. component among the archive members'
mkdir -p "$WORK/t/dd/sub" "$WORK/t/dd/other"
echo x > "$WORK/t/dd/other/file"
tar -cPf "$WORK/a/dotdot.tar" -C "$WORK/t/dd/sub" ../other/file 2> /dev/null
tar -tf "$WORK/a/dotdot.tar" 2> /dev/null | grep -q '^\.\./other/file$' || row_fail 'the archive holds no .. member'
refuses "$OUT/r7" '--archive holds a member that leaves the work directory' --archive "$WORK/a/dotdot.tar" --pdsd "$WRAP" $L1
row_end

refusal_row 'an absolute path among the archive members'
tar -cPf "$WORK/a/absolute.tar" "$WORK/t/dd/other/file" 2> /dev/null
refuses "$OUT/r8" '--archive holds a member that leaves the work directory' --archive "$WORK/a/absolute.tar" --pdsd "$WRAP" $L1
row_end

refusal_row 'a password file that is not mode 0600'
refuses "$OUT/r9" "--password-file $BADPW is not mode 0600" --archive "$R_DONE" --pdsd "$WRAP" $L1 --password-file "$BADPW"
row_end

refusal_row 'a missing --hostname'
refuses "$OUT/r10" '--hostname is required' --archive "$R_DONE" --pdsd "$WRAP" --did "$DID" --handle "$HANDLE"
row_end

refusal_row 'a layout-1 archive without --did and --handle'
refuses "$OUT/r11" 'the archive is layout 1 (no data/layout), which needs --did and --handle' --archive "$R_DONE" --pdsd "$WRAP" --hostname "$HOST"
row_end

refusal_row '--did without --handle'
refuses "$OUT/r12" '--did and --handle go together' --archive "$R_DONE" --pdsd "$WRAP" --hostname "$HOST" --did "$DID"
row_end

refusal_row 'a --port'
refuses "$OUT/r13" '--port is not taken' --archive "$R_DONE" --pdsd "$WRAP" $L1 --port 8080
row_end

# --work given as a symbolic link, with or without a trailing slash: refused,
# and the directory it points at is still there and still empty. (`lnk/` names
# the link's target, so a test of `lnk/` alone would not see a link.)
body_work_symlink() {
  rm -rf "$WORK/t/lnkdst" "$WORK/t/lnk"
  mkdir -p "$WORK/t/lnkdst"
  ln -s "$WORK/t/lnkdst" "$WORK/t/lnk"
  for ws in "$WORK/t/lnk" "$WORK/t/lnk/"; do
    run_t 300 sh "$DRILL" --archive "$R_DONE" --pdsd "$WRAP" $L1 --work "$ws" < /dev/null > "$OUT/r14.out" 2> "$OUT/r14.err"
    DRC=$?
    [ "$DRC" = 1 ] || row_fail "--work $ws: exit $DRC, want 1"
    head -n 1 "$OUT/r14.err" | grep -F -q -- "restore_drill: refused: --work $WORK/t/lnk is a symbolic link" || row_fail "--work $ws: first stderr line: $(head -n 1 "$OUT/r14.err" | cut200)"
    [ -d "$WORK/t/lnkdst" ] || row_fail "--work $ws: the link's target was removed"
    [ -z "$(ls -A "$WORK/t/lnkdst" 2> /dev/null)" ] || row_fail "--work $ws: something was written into the link's target"
    no_server_left
    mkdir -p "$WORK/t/lnkdst"
  done
}

refusal_row 'a --work that is a symbolic link to an empty directory, with and without a trailing slash'
body_work_symlink
row_end

row_start 'the refusals started no server'
[ ! -s "$WORK/pids" ] || row_fail 'a refusal started a server'
row_end

# ── 3. mutations ────────────────────────────────────────────────────────────
row_start 'mutation: a wrong --expect-rev'
red "$OUT/m1" serve 'head rev is 3n2jg4jnze222, expected 3nwrongrev222' --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --expect-rev 3nwrongrev222
row_end

row_start 'mutation: a wrong --expect-records'
red "$OUT/m2" serve 'the restore serves 1 records, expected 2' --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --expect-records 2
row_end

row_start 'mutation: a wrong --expect-blobs'
red "$OUT/m3" serve 'the restore serves 1 blobs, expected 0' --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --expect-blobs 0
row_end

row_start 'mutation: a blob byte altered in a layout-1 archive'
new_tree
bf=$(ls "$T"/data/blobs/*/* | grep -v '\.mime$' | head -n 1)
printf 'X' | dd of="$bf" bs=1 seek=0 conv=notrunc 2> /dev/null
make_tar "$T" "$WORK/a/badblob1.tar"
red "$OUT/m4" vintage 'block content does not match CID' --archive "$WORK/a/badblob1.tar" --pdsd "$WRAP" $L1
row_end

row_start 'mutation: a blob byte altered in a layout-2 archive'
cp -R "$L2TREE" "$WORK/t/badblob2"
bf=$(ls "$WORK"/t/badblob2/data/accounts/*/blobs/*/* | grep -v '\.mime$' | head -n 1)
printf 'X' | dd of="$bf" bs=1 seek=0 conv=notrunc 2> /dev/null
make_tar "$WORK/t/badblob2" "$WORK/a/badblob2.tar"
red "$OUT/m5" serve 'the server exited before listening' --archive "$WORK/a/badblob2.tar" --pdsd "$WRAP" --hostname "$HOST"
row_end

row_start 'mutation: a truncated tar'
size=$(wc -c < "$WORK/a/layout1.tar" | tr -d ' ')
head -c $((size / 2)) "$WORK/a/layout1.tar" > "$WORK/a/truncated.tar"
# A truncated archive is refused at admission: the red line is a refusal, so it is checked here, not by red().
ROWMUT=1
drill "$OUT/m6" --archive "$WORK/a/truncated.tar" --pdsd "$WRAP" $L1
[ "$DRC" = 1 ] || row_fail "exit $DRC, want 1"
head -n 1 "$OUT/m6.err" | grep -F -q -- 'restore_drill: refused: --archive does not list as a tar' || row_fail "first stderr line: $(head -n 1 "$OUT/m6.err" | cut200)"
[ ! -e "$DWORK" ] || row_fail 'a truncated archive created the work directory'
MUT_LINES="$MUT_LINES  $ROW: red at admission: $(head -n 1 "$OUT/m6.err" | cut200)
"
row_end

row_start 'mutation: a layout-2 archive asked for under another --did'
red "$OUT/m7" vintage "is not the archive's account ($DID)" --archive "$WORK/a/layout2.tar" --pdsd "$WRAP" --hostname "$HOST" --did did:plc:someoneelse0000000001 --handle other.test
row_end

row_start 'mutation: an export bundle whose head is not the restored server head'
WRAP_HEAD_FROM="$FIXTURE/data/head"
export WRAP_HEAD_FROM
red "$OUT/m8" 'export and import' 'differs from the restored server' --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --password-file "$PWFILE"
unset WRAP_HEAD_FROM
row_end

# body_config NAME FROM TO TEXT: a layout-2 restore whose server prints a config
# line with FROM turned into TO. The drill must kill that server at the serve
# step, naming TEXT, before the login and write it was asked for.
body_config() {
  WRAP_CFG_FROM=$2
  WRAP_CFG_TO=$3
  export WRAP_CFG_FROM WRAP_CFG_TO
  red "$OUT/$1" serve "$4" --archive "$WORK/a/layout2.tar" --pdsd "$WRAPCFG" --hostname "$HOST" --password-file "$PWFILE"
  unset WRAP_CFG_FROM WRAP_CFG_TO
  grep -q '^restore_drill: step [5-9]' "$OUT/$1.out" && row_fail 'it went on past the serve step'
  grep -q 'logged in' "$OUT/$1.out" && row_fail 'it logged in to a server whose config it had refused'
}

row_start 'mutation: a server whose config line says relay=yes'
body_config m9 'relay=no' 'relay=yes' 'the config line does not say relay=no'
row_end

row_start 'mutation: a server whose config line says bind=0.0.0.0'
body_config m10 'bind=127.0.0.1' 'bind=0.0.0.0' 'the config line does not say bind=127.0.0.1'
row_end

# ── 4. the control for the bundle mutation: the same archive without it passes ─
row_start 'control for the bundle mutation: the same run without the corrupted bundle passes'
passes "$OUT/c1" --archive "$WORK/a/layout1.tar" --pdsd "$WRAP" $L1 --password-file "$PWFILE"
row_end

row_start 'control for the config mutations: the config wrapper rewriting nothing passes'
WRAP_CFG_FROM='relay=no' WRAP_CFG_TO='relay=no'
export WRAP_CFG_FROM WRAP_CFG_TO
passes "$OUT/c2" --archive "$WORK/a/layout2.tar" --pdsd "$WRAPCFG" --hostname "$HOST" --password-file "$PWFILE"
unset WRAP_CFG_FROM WRAP_CFG_TO
row_end

# ── 5. mutants of the drill: the rows above must turn red ───────────────────
DRILL_REAL=$DRILL
DM_RED=0
DM_BAD=0
# drill_mutant LABEL SED-EXPRESSION BODY ARGS...: the drill with one check
# removed, then BODY ARGS... run against it exactly as the real rows run it; the
# row it sets must be red. Its output and bookkeeping are discarded.
drill_mutant() {
  dl=$1
  dx=$2
  shift 2
  sed -e "$dx" "$DRILL_REAL" > "$WORK/drill-mutant.sh"
  if cmp -s "$DRILL_REAL" "$WORK/drill-mutant.sh"; then
    echo "FAIL drill mutant '$dl' changed nothing"
    DM_BAD=$((DM_BAD + 1))
    return 0
  fi
  DRILL=$WORK/drill-mutant.sh
  saved_lines=$MUT_LINES
  ROW="mutant of the drill: $dl"
  ROWBAD=0
  "$@" 2> /dev/null
  DRILL=$DRILL_REAL
  MUT_LINES=$saved_lines
  if [ "$ROWBAD" = 1 ]; then
    DM_RED=$((DM_RED + 1))
    echo "ok   drill mutant '$dl': its row is red"
  else
    DM_BAD=$((DM_BAD + 1))
    echo "FAIL drill mutant '$dl': its row stayed green"
  fi
  ROWBAD=0
  no_server_left 2> /dev/null
}

drill_mutant 'the --work trailing-slash strip removed' \
  's|?\*/) WORK_ARG=\${WORK_ARG%/} ;;|?*/) break ;;|' \
  body_work_symlink
drill_mutant 'the relay=no and bind=127.0.0.1 checks replaced by a no-op' \
  '/^  case "\$cfg" in /s/.*/  :/' \
  body_config m9x 'relay=no' 'relay=yes' 'the config line does not say relay=no'
drill_mutant 'the same two checks removed, graded by the bind row' \
  '/^  case "\$cfg" in /s/.*/  :/' \
  body_config m10x 'bind=127.0.0.1' 'bind=0.0.0.0' 'the config line does not say bind=127.0.0.1'

ELAPSED=$(($(date +%s) - START_TIME))
printf 'mutations, each red where named:\n%s' "$MUT_LINES"
echo "restore_drill_e2e: $CASES rows, $CROSSING of them cross the real pdsd binary, $MUTATIONS mutations red, $DM_RED drill mutants red ($DM_BAD not caught), $FAILED failed, ${ELAPSED}s"
if [ "$FAILED" -ne 0 ] || [ "$DM_BAD" -ne 0 ]; then
  printf 'failed rows:\n%s' "$FAILED_ROWS" >&2
  exit 1
fi
echo 'PASS'
