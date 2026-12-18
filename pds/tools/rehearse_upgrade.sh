#!/bin/sh
# pds/tools/rehearse_upgrade.sh: rehearse `pdsd upgrade-layout` over a COPY of a
# layout-1 directory, with the layout-1 binary and the new one, and print what
# the owner needs to see before the live run.
#
#   sh pds/tools/rehearse_upgrade.sh --copy <dir> --old <pdsd> --new <pdsd> \
#       --hostname <host> --did <did> --handle <handle> --password-file <file> \
#       [--work <dir>] [--keep]
#
#   --copy DIR           a COPY of the service's working directory: the directory
#                        that holds BOTH `data/` and `secrets/` (the shape of
#                        /opt/pds). It is only read: the script makes two copies
#                        of it inside the work directory (one for the old server,
#                        one for the upgrade) and checks at the end that DIR is
#                        byte-for-byte what it was.
#   --old FILE           the layout-1 `pdsd` the live box runs now.
#   --new FILE           the `pdsd` to install, built from a clean checkout with
#                        `--stamp-build`.
#   --hostname H         the --hostname the new unit will pass.
#   --did D, --handle N  the account the layout-1 directory holds. They are
#                        required: the layout-1 server cannot start without
#                        them, and nothing in the directory names the handle
#                        the server answers to (the layout-1 unit passes both).
#   --password-file F    a file (mode 0600 or 0400) holding the account's
#                        password: the script logs in once through the NEW
#                        server to make one write. It is read by the script
#                        and never printed or put on a command line. The
#                        password is the file's content minus ONE trailing
#                        newline, as the server reads it.
#   --work DIR           where to work: absent or an empty directory, mode 0700.
#                        Default: a fresh `mktemp -d` under /var/tmp.
#   --keep               leave the work directory (it holds a copy of the
#                        account's signing key; remove it yourself).
#   --help               this text, exit 0.
#
# Exit status: 0 PASS (last line `rehearse: PASS`), 1 a step failed (last line
# `rehearse: FAIL step N`), 2 refused to start (nothing written, a one-line
# reason and how to fix it on stderr).
#
# What it never does: write to --copy, to /opt/pds or to any directory it did
# not create; run as a service; listen on anything but 127.0.0.1 (every server
# it starts gets `--port 0`, so the kernel picks the port, and no --port is
# accepted; relay off, and the printed config line is checked for `relay=no`
# and `bind=127.0.0.1` before the first request); print the signing key, the
# password, a token, or the bytes of the session-token secret (the secret's
# source line is compared and a digest of its value is printed); touch systemd.
# Every server it starts is killed by pid on every exit path, and the work
# directory is removed unless --keep.
#
# It does not exercise: hard links (the copy is made with `cp -pR`, which
# breaks them), ownership (the copy is yours), or the unit's sandbox.
#
# pds/tools/restore_drill.sh copies these guards, so a fix to one belongs in the other.
set -u
umask 077

PROG=rehearse
RC_REFUSED=2

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

say() { printf 'rehearse: %s\n' "$*"; }
info() { printf 'rehearse:   %s\n' "$*"; }
refuse() {
  printf 'rehearse: refused: %s\n' "$1" >&2
  printf 'rehearse: to fix: %s\n' "$2" >&2
  exit $RC_REFUSED
}

# ── arguments ───────────────────────────────────────────────────────────────
COPY=''
OLD=''
NEW=''
HOSTNAME_ARG=''
DID=''
HANDLE=''
PWFILE=''
WORK_ARG=''
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --help | -h) usage; exit 0 ;;
    --keep) KEEP=1; shift ;;
    --copy | --old | --new | --hostname | --did | --handle | --password-file | --work)
      [ $# -ge 2 ] || refuse "$1 needs a value" "pass $1 <value>; see --help"
      case "$1" in
        --copy) COPY=$2 ;;
        --old) OLD=$2 ;;
        --new) NEW=$2 ;;
        --hostname) HOSTNAME_ARG=$2 ;;
        --did) DID=$2 ;;
        --handle) HANDLE=$2 ;;
        --password-file) PWFILE=$2 ;;
        --work) WORK_ARG=$2 ;;
      esac
      shift 2 ;;
    --port | --port=*) refuse "--port is not taken" "every server this script starts binds 127.0.0.1 on a port the kernel picks; drop --port" ;;
    *) refuse "unknown argument '$1'" "see --help" ;;
  esac
done
[ -n "$COPY" ] || refuse "--copy is required" "pass --copy <a copy of the directory holding data/ and secrets/>"
[ -n "$OLD" ] || refuse "--old is required" "pass --old <the layout-1 pdsd the box runs now>"
[ -n "$NEW" ] || refuse "--new is required" "pass --new <the pdsd to install>"
[ -n "$HOSTNAME_ARG" ] || refuse "--hostname is required" "pass the --hostname the new unit passes"
[ -n "$DID" ] || refuse "--did is required" "pass the DID the layout-1 unit's --did names"
[ -n "$HANDLE" ] || refuse "--handle is required" "pass the handle the layout-1 unit's --handle names"
[ -n "$PWFILE" ] || refuse "--password-file is required" "put the account's password in a 0600 file and pass it; the rehearsal makes one write through the new server"

# ── portability: dash, Linux and macOS ──────────────────────────────────────
if command -v timeout > /dev/null 2>&1; then
  run_t() { timeout "$@"; }
else
  run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
fi
file_mode() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }
if stat -c %a / > /dev/null 2>&1; then
  stat_list() { find . -exec stat -c '%n %a %F' {} +; }
else
  stat_list() { find . -exec stat -f '%N %Lp %HT' {} +; }
fi
if command -v sha256sum > /dev/null 2>&1; then SHA='sha256sum'; else SHA='shasum -a 256'; fi
command -v curl > /dev/null 2>&1 || refuse "curl is not installed" "install curl"

canon_dir() { (cd "$1" 2> /dev/null && pwd -P); }

# under_opt_pds PHYSICAL_PATH: 0 when the path is /opt/pds or below it, by the
# name or by where /opt/pds really points.
under_opt_pds() {
  case "$1" in /opt/pds | /opt/pds/*) return 0 ;; esac
  [ -L /opt/pds ] || return 1
  real=$(canon_dir /opt/pds) || return 1
  case "$1" in "$real" | "$real"/*) return 0 ;; esac
  return 1
}

# ── admission: every refusal before anything is written ─────────────────────
if under_opt_pds "$COPY"; then
  refuse "--copy $COPY is /opt/pds or under it: the rehearsal never runs on the service's directory" "copy data/ and secrets/ to a directory of your own (cp -pR, server stopped) and pass that"
fi
[ -L "$COPY" ] && refuse "--copy $COPY is a symbolic link" "pass the real directory"
[ -d "$COPY" ] || refuse "--copy $COPY is not a directory" "pass a directory holding data/ and secrets/"
COPY=$(canon_dir "$COPY") || refuse "--copy cannot be entered" "check its permissions"
if under_opt_pds "$COPY"; then
  refuse "--copy $COPY is /opt/pds or under it: the rehearsal never runs on the service's directory" "copy data/ and secrets/ to a directory of your own (cp -pR, server stopped) and pass that"
fi
for sub in data secrets; do
  [ -L "$COPY/$sub" ] && refuse "$COPY/$sub is a symbolic link" "copy the real directory in place of the link"
  [ -d "$COPY/$sub" ] || refuse "--copy has no $sub/ directory" "--copy is the directory that holds both data/ and secrets/"
done
for live in /opt/pds/data /opt/pds/secrets; do
  for sub in data secrets; do
    if [ -e "$live" ] && [ "$COPY/$sub" -ef "$live" ]; then
      refuse "$COPY/$sub is the live $live" "pass a COPY of the directory"
    fi
  done
done
firstlink=$(find "$COPY" -type l 2> /dev/null | head -n 1)
[ -z "$firstlink" ] || refuse "a symbolic link inside the copy ($firstlink) could point at live data" "replace it with the real file or directory in the live directory and in the copy (cp -p its target over it), then copy again"
[ ! -e "$COPY/data/layout" ] || refuse "the copy is already layout 2 (data/layout exists): nothing to rehearse" "rehearse over a copy taken before the upgrade"

for b in OLD NEW; do
  eval "bp=\$$b"
  [ -f "$bp" ] && [ -x "$bp" ] || refuse "--$(printf '%s' "$b" | tr 'A-Z' 'a-z') $bp is not an executable file" "pass the path of a pdsd binary"
done
if [ "$OLD" -ef "$NEW" ] || cmp -s "$OLD" "$NEW"; then
  refuse "--old and --new are the same binary" "--old is the layout-1 pdsd, --new the one to install"
fi
NEWVER=$("$NEW" --version 2> /dev/null) || refuse "--new does not answer --version" "pass a pdsd binary"
case "$NEWVER" in *-dirty*) refuse "--new is a dirty build ($NEWVER)" "build it from a clean checkout with --stamp-build" ;; esac
OLDVER=$("$OLD" --version 2> /dev/null) || refuse "--old does not answer --version" "pass a pdsd binary"

[ -f "$PWFILE" ] && [ ! -L "$PWFILE" ] || refuse "--password-file $PWFILE is not a regular file" "put the password in a regular 0600 file"
case "$(file_mode "$PWFILE")" in
  400 | 600) ;;
  *) refuse "--password-file $PWFILE is readable by others" "chmod 0600 it" ;;
esac

if [ -n "$WORK_ARG" ]; then
  if under_opt_pds "$WORK_ARG"; then
    refuse "--work $WORK_ARG is /opt/pds or under it" "work under /var/tmp or your home"
  fi
  [ -L "$WORK_ARG" ] && refuse "--work $WORK_ARG is a symbolic link" "pass a real directory or a new name"
  if [ -e "$WORK_ARG" ]; then
    [ -d "$WORK_ARG" ] || refuse "--work $WORK_ARG is not a directory" "pass a directory or a new name"
    [ -z "$(ls -A "$WORK_ARG")" ] || refuse "--work $WORK_ARG is not empty" "the work directory is removed at the end: pass an empty directory or a new name"
    WORKC=$(canon_dir "$WORK_ARG") || refuse "--work cannot be entered" "check its permissions"
  else
    wpar=$(dirname "$WORK_ARG")
    [ -L "$wpar" ] && refuse "the parent of --work is a symbolic link" "pass a path whose parent is a real directory"
    wparc=$(canon_dir "$wpar") || refuse "the parent of --work does not exist" "create it or pass another path"
    WORKC="$wparc/$(basename "$WORK_ARG")"
  fi
  if under_opt_pds "$WORKC"; then
    refuse "--work $WORKC is /opt/pds or under it" "work under /var/tmp or your home"
  fi
  case "$WORKC/" in "$COPY"/*) refuse "--work is inside --copy" "pass a work directory outside the copy" ;; esac
fi

# ── the work directory, servers and cleanup ─────────────────────────────────
WORK=''
OUT=''
PIDS=''
STEP=0
CLEANED=0

cleanup() {
  [ "$CLEANED" = 0 ] || return 0
  CLEANED=1
  for p in $PIDS; do
    kill "$p" 2> /dev/null
  done
  for p in $PIDS; do
    w=0
    while [ "$w" -lt 50 ] && kill -0 "$p" 2> /dev/null; do
      w=$((w + 1))
      sleep 0.1
    done
    kill -9 "$p" 2> /dev/null
    wait "$p" 2> /dev/null
  done
  PIDS=''
  # The login body holds the password and auth.curl the access token: neither
  # outlives the run, --keep or not.
  [ -z "$OUT" ] || rm -f "$OUT/login.json" "$OUT/auth.curl"
  if [ -n "$WORK" ] && [ -d "$WORK" ] && [ "$KEEP" = 0 ]; then
    chmod -R u+rwX "$WORK" 2> /dev/null
    rm -rf "$WORK"
  fi
  return 0
}
on_signal() {
  cleanup
  say "FAIL step $STEP (interrupted)"
  exit 1
}
trap cleanup EXIT
trap on_signal HUP INT TERM

step() {
  STEP=$((STEP + 1))
  STEPNAME=$1
  say "step $STEP: $1"
}
# fail MESSAGE [FILE...]: what failed, the tails of the named log files (the
# servers and the verb print no secret), the work directory removed, exit 1.
fail() {
  printf 'rehearse: step %s FAILED: %s\n' "$STEP" "$1" >&2
  shift
  for f in "$@"; do
    [ -s "$f" ] && { printf 'rehearse:   --- %s (last lines)\n' "$(basename "$f")" >&2; tail -n 8 "$f" | sed 's/^/rehearse:   | /' >&2; }
  done
  cleanup
  say "FAIL step $STEP"
  exit 1
}

if [ -n "$WORK_ARG" ]; then
  [ -d "$WORK_ARG" ] || mkdir -m 700 "$WORK_ARG" || refuse "cannot create --work $WORK_ARG" "check the parent's permissions"
  WORK=$WORKC
  chmod 700 "$WORK"
else
  WORK=$(mktemp -d /var/tmp/pds-rehearse.XXXXXX) || refuse "cannot make a work directory under /var/tmp" "pass --work"
  WORK=$(canon_dir "$WORK")
  chmod 700 "$WORK"
fi
OUT="$WORK/o"
mkdir -m 700 "$OUT"

# digest DIR [skiplock]: every path with its type and mode, every file's
# content, every link's target.
tree_digest() {
  ( cd "$1" || exit 1
    {
      if [ "${2:-}" = skiplock ]; then
        stat_list | grep -v '^\./data/\.lock' | LC_ALL=C sort
        echo '--'
        find . -path ./data/.lock -prune -o -type f -exec $SHA {} + | LC_ALL=C sort
      else
        stat_list | LC_ALL=C sort
        echo '--'
        find . -type f -exec $SHA {} + | LC_ALL=C sort
      fi
    } | $SHA | cut -c1-16 )
}
sha_of() { $SHA | cut -c1-12; }

# srv_start LABEL BINARY DIR [ARGS]: runs the binary in DIR with `--port 0`,
# waits for its listening line, and checks the config line BEFORE any request.
# Sets SPID, SPORT, SOUT, SERR.
srv_start() {
  sl=$1
  sb=$2
  sd=$3
  shift 3
  SOUT="$OUT/$sl.out"
  SERR="$OUT/$sl.err"
  : > "$SOUT"
  : > "$SERR"
  ( cd "$sd" && exec "$sb" "$@" --port 0 ) < /dev/null > "$SOUT" 2> "$SERR" &
  SPID=$!
  PIDS="$PIDS $SPID"
  sw=0
  while [ "$sw" -lt 900 ]; do
    grep -q 'serve: listening on 127\.0\.0\.1:' "$SOUT" 2> /dev/null && break
    kill -0 "$SPID" 2> /dev/null || fail "$sl: the server exited before listening: $(head -n 1 "$SERR")" "$SOUT" "$SERR"
    sw=$((sw + 1))
    sleep 0.1
  done
  grep -q 'serve: listening on 127\.0\.0\.1:' "$SOUT" 2> /dev/null || fail "$sl: no listening line after 90 s" "$SOUT" "$SERR"
  cfg=$(grep '^serve: config ' "$SOUT" | head -n 1)
  case "$cfg" in *' relay=no'*) ;; *) kill "$SPID" 2> /dev/null; fail "$sl: the config line does not say relay=no: [$cfg]" "$SOUT" ;; esac
  case "$cfg" in *' bind=127.0.0.1 '*) ;; *) kill "$SPID" 2> /dev/null; fail "$sl: the config line does not say bind=127.0.0.1: [$cfg]" "$SOUT" ;; esac
  SPORT=$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$SOUT" | head -n 1)
  info "$sl: $cfg"
  lockline=$(grep 'data directory lock: reclaimed' "$SOUT" | head -n 1)
  [ -z "$lockline" ] || info "expected, not an error: [$lockline] (a stopped server leaves its lock; the next start waits 3 s and takes it)"
  return 0
}
# srv_stop: kill the last started server by pid and wait for it.
srv_stop() {
  kill "$SPID" 2> /dev/null
  w=0
  while [ "$w" -lt 100 ] && kill -0 "$SPID" 2> /dev/null; do
    w=$((w + 1))
    sleep 0.1
  done
  kill -9 "$SPID" 2> /dev/null
  wait "$SPID" 2> /dev/null
  PIDS=$(printf '%s\n' $PIDS | grep -v -x "$SPID" | tr '\n' ' ')
  return 0
}

# get PORT PATHQUERY OUTFILE: the HTTP status must be 200.
get() {
  gc=$(curl -sS --max-time 60 -o "$3" -w '%{http_code}' "http://127.0.0.1:$1/xrpc/$2" 2> "$OUT/curl.err") || fail "request to $2 failed: $(head -n 1 "$OUT/curl.err")"
  [ "$gc" = 200 ] || fail "$2 answered HTTP $gc ($(sed -n 's/.*"error":"\([^"]*\)".*/\1/p' "$3" | head -n 1))"
  return 0
}

# json_str FILE KEY: the first string value of KEY.
json_str() { sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p' "$1" | head -n 1; }

# snapshot PORT DIR: what the server at PORT serves for the account: describeRepo,
# getLatestCommit, every listRecords page of every collection, getRecord for the
# first three records, listBlobs and the bytes of up to 200 blobs.
snapshot() {
  sp=$1
  sn=$2
  mkdir -m 700 "$sn"
  get "$sp" "com.atproto.repo.describeRepo?repo=$DID" "$sn/describeRepo.json"
  get "$sp" "com.atproto.sync.getLatestCommit?did=$DID" "$sn/latestCommit.json"
  sed -n 's/.*"collections":\[\([^]]*\)\].*/\1/p' "$sn/describeRepo.json" | tr -d '"' | tr ',' '\n' | awk '{ print }' > "$sn/collections"
  : > "$sn/uris"
  while IFS= read -r coll; do
    [ -n "$coll" ] || continue
    cursor=''
    pg=0
    while [ "$pg" -lt 5000 ]; do
      q="com.atproto.repo.listRecords?repo=$DID&collection=$coll&limit=100"
      [ -z "$cursor" ] || q="$q&cursor=$cursor"
      get "$sp" "$q" "$sn/list.$coll.$pg.json"
      grep -o '"uri":"[^"]*"' "$sn/list.$coll.$pg.json" | sed 's/^"uri":"//; s/"$//' >> "$sn/uris"
      cursor=$(json_str "$sn/list.$coll.$pg.json" cursor)
      pg=$((pg + 1))
      [ -n "$cursor" ] || break
    done
  done < "$sn/collections"
  head -n 3 "$sn/uris" > "$sn/first3"
  while IFS= read -r uri; do
    rest=${uri#at://$DID/}
    coll=${rest%%/*}
    rkey=${rest#*/}
    get "$sp" "com.atproto.repo.getRecord?repo=$DID&collection=$coll&rkey=$rkey" "$sn/getRecord.$(printf '%s' "$rkey" | sha_of).json"
  done < "$sn/first3"
  get "$sp" "com.atproto.sync.listBlobs?did=$DID&limit=1000" "$sn/listBlobs.json"
  sed -n 's/.*"cids":\[\([^]]*\)\].*/\1/p' "$sn/listBlobs.json" | tr -d '"' | tr ',' '\n' | awk '{ print }' | head -n 200 > "$sn/cids"
  : > "$sn/blobs"
  while IFS= read -r cid; do
    [ -n "$cid" ] || continue
    get "$sp" "com.atproto.sync.getBlob?did=$DID&cid=$cid" "$sn/blob.bin"
    printf '%s %s\n' "$cid" "$($SHA < "$sn/blob.bin" | cut -c1-64)" >> "$sn/blobs"
  done < "$sn/cids"
  rm -f "$sn/blob.bin"
  SN_RECORDS=$(wc -l < "$sn/uris" | tr -d ' ')
  SN_BLOBS=$(wc -l < "$sn/blobs" | tr -d ' ')
  SN_REV=$(json_str "$sn/latestCommit.json" rev)
  SN_HANDLE=$(json_str "$sn/describeRepo.json" handle)
  SN_SEQ=$(cat "$3/data/events/.last" 2> /dev/null || echo none)
  info "records=$SN_RECORDS blobs=$SN_BLOBS head rev=$SN_REV handle=$SN_HANDLE last event sequence=$SN_SEQ"
  return 0
}

# same_snapshot A B: every file the two snapshots share is byte-identical and
# neither has one the other lacks.
same_snapshot() {
  ( cd "$1" && find . -type f | LC_ALL=C sort ) > "$OUT/snap.a"
  ( cd "$2" && find . -type f | LC_ALL=C sort ) > "$OUT/snap.b"
  cmp -s "$OUT/snap.a" "$OUT/snap.b" || return 1
  while IFS= read -r f; do
    cmp -s "$1/$f" "$2/$f" || { SAME_BAD=$f; return 1; }
  done < "$OUT/snap.a"
  return 0
}

# secret_digest DIR LINE: the digest of the session-token secret's value, from
# the path the start's own line names.
secret_digest() {
  sp=$(printf '%s\n' "$2" | sed -n 's/^serve: session-token secret: \([^ ]*\).*/\1/p')
  [ -n "$sp" ] && [ -f "$1/$sp" ] || { echo none; return 0; }
  $SHA < "$1/$sp" | cut -c1-12
}

# json_byte N: the JSON text of the byte whose value is N inside a string.
json_byte() {
  case $1 in
    34) printf '\\"' ;;
    92) printf '\\\\' ;;
    [0-9] | [12][0-9] | 3[01]) printf '\\u%04x' "$1" ;;
    *) printf '%b' "\\0$(printf '%03o' "$1")" ;;
  esac
}
# write_login_body: the createSession body on stdout. The password is the file
# with exactly one trailing newline removed, as the server reads it, and every
# byte JSON cannot carry as it is (a quote, a backslash, a control character)
# is escaped.
write_login_body() {
  printf '{"identifier":"%s","password":"' "$HANDLE"
  prev=''
  for b in $(od -An -v -tu1 "$PWFILE"); do
    [ -z "$prev" ] || json_byte "$prev"
    prev=$b
  done
  [ -z "$prev" ] || [ "$prev" = 10 ] || json_byte "$prev"
  printf '"}'
}

# ── step 1: the copies ──────────────────────────────────────────────────────
say "old: $OLDVER"
say "new: $NEWVER"
step 'copy the input twice (the old server and the upgrade each get their own)'
[ "$(file_mode "$WORK")" = 700 ] || fail "the work directory is not mode 0700"
COPY_DIGEST=$(tree_digest "$COPY")
cp -pR "$COPY" "$WORK/baseline" || fail "cannot copy --copy"
cp -pR "$COPY" "$WORK/upgrade" || fail "cannot copy --copy"
[ "$(tree_digest "$WORK/baseline")" = "$COPY_DIGEST" ] || fail "the baseline copy differs from --copy"
[ "$(tree_digest "$WORK/upgrade")" = "$COPY_DIGEST" ] || fail "the upgrade copy differs from --copy"
info "work directory $WORK (mode 0700); input digest $COPY_DIGEST"

# ── step 2: the baseline through the old server ─────────────────────────────
step 'the old server over the baseline copy: reads'
srv_start old.base "$OLD" "$WORK/baseline" --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME_ARG"
OLD_SECRET_LINE=$(grep '^serve: session-token secret:' "$SOUT" | head -n 1)
[ -n "$OLD_SECRET_LINE" ] || fail "the old server printed no session-token secret line" "$SOUT"
OLD_SECRET_DIGEST=$(secret_digest "$WORK/baseline" "$OLD_SECRET_LINE")
info "$OLD_SECRET_LINE (value digest $OLD_SECRET_DIGEST)"
snapshot "$SPORT" "$OUT/snap.old" "$WORK/baseline"
OLD_SEQ=$SN_SEQ
OLD_RECORDS=$SN_RECORDS
OLD_REV=$SN_REV
srv_stop
[ "$SN_RECORDS" -gt 0 ] || info "the old server lists no records: the comparison covers the head, the profile and the blobs only"

# ── step 3: the plan ────────────────────────────────────────────────────────
step 'the new binary plans the upgrade (writes nothing)'
VERB_FLAGS="--did $DID --handle $HANDLE --hostname $HOSTNAME_ARG"
D0=$(tree_digest "$WORK/upgrade")
( cd "$WORK/upgrade" && run_t 120 "$NEW" upgrade-layout --plan $VERB_FLAGS ) < /dev/null > "$OUT/plan.out" 2> "$OUT/plan.err"
PRC=$?
sed 's/^/rehearse:   | /' "$OUT/plan.out"
[ "$PRC" = 0 ] || fail "--plan exited $PRC: a refusal here is a stop condition for the live run too: $(head -n 1 "$OUT/plan.err")" "$OUT/plan.err"
grep -q 'nothing was written' "$OUT/plan.out" || fail "the plan does not say nothing was written" "$OUT/plan.out"
grep -q 'takes [0-9][0-9]* step' "$OUT/plan.out" || fail "the plan lists no steps (is the copy already layout 2?)" "$OUT/plan.out"
[ "$(tree_digest "$WORK/upgrade")" = "$D0" ] || fail "--plan changed the copy"
info "--plan exited 0, the copy is byte-identical"

# ── step 4: the upgrade ─────────────────────────────────────────────────────
step 'the upgrade over the upgrade copy'
( cd "$WORK/upgrade" && run_t 600 "$NEW" upgrade-layout $VERB_FLAGS ) < /dev/null > "$OUT/verb.out" 2> "$OUT/verb.err"
VRC=$?
sed 's/^/rehearse:   | /' "$OUT/verb.out" "$OUT/verb.err"
[ "$VRC" = 0 ] || fail "upgrade-layout exited $VRC" "$OUT/verb.err"
grep -q 'upgraded data/ to layout 2' "$OUT/verb.out" || fail "the verb did not say it upgraded data/ to layout 2" "$OUT/verb.out"
if grep -q 'data directory lock: reclaimed after' "$OUT/verb.out" "$OUT/verb.err"; then
  info 'expected, not an error: the lock line above (a stopped server leaves its lock; the verb waits 3 s and takes it)'
fi
[ -f "$WORK/upgrade/data/layout" ] || fail "no data/layout after the verb"

# ── step 5: the new server over the result ──────────────────────────────────
step 'the new server over the upgraded copy: the same reads'
srv_start new.up "$NEW" "$WORK/upgrade" --hostname "$HOSTNAME_ARG"
NEW_SECRET_LINE=$(grep '^serve: session-token secret:' "$SOUT" | head -n 1)
NEW_SECRET_DIGEST=$(secret_digest "$WORK/upgrade" "$NEW_SECRET_LINE")
info "$NEW_SECRET_LINE (value digest $NEW_SECRET_DIGEST)"
[ "$NEW_SECRET_LINE" = "$OLD_SECRET_LINE" ] || fail "the session-token secret line changed: [$OLD_SECRET_LINE] before, [$NEW_SECRET_LINE] after" "$SOUT"
[ "$NEW_SECRET_DIGEST" = "$OLD_SECRET_DIGEST" ] || fail "the session-token secret's value changed ($OLD_SECRET_DIGEST before, $NEW_SECRET_DIGEST after)"
grep -q 'serve: stats account did=' "$SOUT" || fail "the new server's stats line names no account" "$SOUT"
snapshot "$SPORT" "$OUT/snap.new" "$WORK/upgrade"
SAME_BAD=''
same_snapshot "$OUT/snap.old" "$OUT/snap.new" || fail "what the new server serves differs from the old one's (${SAME_BAD:-the file lists differ})"
[ "$SN_SEQ" = "$OLD_SEQ" ] || fail "the event log's last sequence moved: $OLD_SEQ before, $SN_SEQ after"
info "identical: describeRepo, getLatestCommit, every record page, getRecord, every blob; secret line and value; event sequence"

# ── step 6: one write through the new server ────────────────────────────────
step 'one write through the new server, read back'
write_login_body > "$OUT/login.json"
lc=$(curl -sS --max-time 60 -o "$OUT/session.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @"$OUT/login.json" "http://127.0.0.1:$SPORT/xrpc/com.atproto.server.createSession" 2> "$OUT/curl.err") || fail "login request failed: $(head -n 1 "$OUT/curl.err")"
rm -f "$OUT/login.json"
[ "$lc" = 200 ] || fail "createSession answered HTTP $lc ($(sed -n 's/.*"error":"\([^"]*\)".*/\1/p' "$OUT/session.json" | head -n 1)): is --password-file the account's password?"
ACCESS=$(json_str "$OUT/session.json" accessJwt)
rm -f "$OUT/session.json"
[ -n "$ACCESS" ] || fail "createSession returned no access token"
printf 'header = "Authorization: Bearer %s"\n' "$ACCESS" > "$OUT/auth.curl"
ACCESS=''
WRKEY='2rehearsal22z'
printf '{"repo":"%s","collection":"app.bsky.feed.post","rkey":"%s","record":{"$type":"app.bsky.feed.post","text":"a rehearsal write","createdAt":"2026-01-02T00:00:00.000Z"}}' "$DID" "$WRKEY" > "$OUT/write.json"
wc=$(curl -sS --max-time 60 -o "$OUT/write.resp" -w '%{http_code}' -X POST -K "$OUT/auth.curl" -H 'Content-Type: application/json' --data-binary @"$OUT/write.json" "http://127.0.0.1:$SPORT/xrpc/com.atproto.repo.createRecord" 2> "$OUT/curl.err") || fail "createRecord request failed: $(head -n 1 "$OUT/curl.err")"
rm -f "$OUT/auth.curl" "$OUT/write.json"
[ "$wc" = 200 ] || fail "createRecord answered HTTP $wc ($(sed -n 's/.*"error":"\([^"]*\)".*/\1/p' "$OUT/write.resp" | head -n 1))"
rm -f "$OUT/write.resp"
get "$SPORT" "com.atproto.repo.getRecord?repo=$DID&collection=app.bsky.feed.post&rkey=$WRKEY" "$OUT/readback.json"
grep -q 'a rehearsal write' "$OUT/readback.json" || fail "the record written does not read back"
SEQ_AFTER=$(cat "$WORK/upgrade/data/events/.last" 2> /dev/null || echo none)
[ "$SEQ_AFTER" -gt "$OLD_SEQ" ] 2> /dev/null || fail "the event log's last sequence did not advance ($OLD_SEQ before the write, $SEQ_AFTER after)"
info "wrote $WRKEY and read it back; last event sequence $OLD_SEQ to $SEQ_AFTER"
srv_stop

# ── step 7: restart ─────────────────────────────────────────────────────────
step 'restart the new server: the write persisted'
srv_start new.again "$NEW" "$WORK/upgrade" --hostname "$HOSTNAME_ARG"
get "$SPORT" "com.atproto.repo.getRecord?repo=$DID&collection=app.bsky.feed.post&rkey=$WRKEY" "$OUT/readback2.json"
grep -q 'a rehearsal write' "$OUT/readback2.json" || fail "the record does not survive a restart"
snapshot "$SPORT" "$OUT/snap.again" "$WORK/upgrade"
[ "$SN_RECORDS" = $((OLD_RECORDS + 1)) ] || fail "records after the restart: $SN_RECORDS, want $((OLD_RECORDS + 1))"
[ "$SN_BLOBS" = "$(wc -l < "$OUT/snap.old/blobs" | tr -d ' ')" ] || fail "blob count changed across the restart"
srv_stop

# ── step 8: the rollback drill ──────────────────────────────────────────────
step 'rollback drill: the old server refuses the upgraded directory'
U1=$(tree_digest "$WORK/upgrade" skiplock)
( cd "$WORK/upgrade" && run_t 60 "$OLD" --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME_ARG" --port 0 ) < /dev/null > "$OUT/old.on.new.out" 2> "$OUT/old.on.new.err"
ORC=$?
[ "$ORC" != 0 ] || fail "the old binary exited 0 over the upgraded directory" "$OUT/old.on.new.out"
grep -q 'serve: listening' "$OUT/old.on.new.out" && fail "the old binary listened over the upgraded directory" "$OUT/old.on.new.out"
[ -s "$OUT/old.on.new.err" ] || fail "the old binary refused without a reason (exit $ORC)" "$OUT/old.on.new.out"
info "the old binary exited $ORC: $(head -n 1 "$OUT/old.on.new.err")"
[ "$(tree_digest "$WORK/upgrade" skiplock)" = "$U1" ] || fail "the old binary changed the upgraded directory"
info "the upgraded directory is unchanged by that refusal"
step 'rollback drill: restore the untouched copy, the old server serves it again'
mv "$WORK/upgrade" "$WORK/upgraded.aside" || fail "cannot move the upgraded copy aside"
cp -pR "$COPY" "$WORK/upgrade" || fail "cannot restore the copy"
srv_start old.restored "$OLD" "$WORK/upgrade" --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME_ARG"
snapshot "$SPORT" "$OUT/snap.restored" "$WORK/upgrade"
same_snapshot "$OUT/snap.old" "$OUT/snap.restored" || fail "the restored copy does not serve what it served before (${SAME_BAD:-the file lists differ})"
info "the restored copy serves exactly what the baseline did"
srv_stop

# ── step 9: the input is untouched, the work directory goes ────────────────
step 'the input directory is unchanged, and the work directory is removed'
[ "$(tree_digest "$COPY")" = "$COPY_DIGEST" ] || fail "--copy changed during the rehearsal"
info "--copy is byte-identical to what it was"
if [ "$KEEP" = 1 ]; then
  info "kept $WORK (it holds a copy of the signing key: remove it yourself)"
else
  cleanup
  [ ! -e "$WORK" ] || { say "FAIL step $STEP (the work directory is still there)"; exit 1; }
  info "removed $WORK"
fi
say PASS
exit 0
