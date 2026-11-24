#!/bin/sh
# pds/tools/restore_drill.sh: show that a decrypted off-box archive restores,
# upgrades if it is old, serves, and moves to a fresh directory, without
# touching /opt/pds.
#
#   sh pds/tools/restore_drill.sh --archive FILE.tar --pdsd BIN --hostname HOST \
#       [--did DID --handle HANDLE] \
#       [--expect-rev REV] [--expect-records N] [--expect-blobs N] \
#       [--password-file FILE] [--work DIR] [--keep]
#
#   --archive FILE       the archive as pds/backup.sh makes it, already decrypted
#                        (`age -d -i <key> pds-<stamp>.tar.age > FILE.tar` on your
#                        own machine; the key never comes to the box, and this
#                        script does no decryption). Its members are `data/...`
#                        and `secrets/...`.
#   --pdsd FILE          the `pdsd` that would be installed, built with
#                        `--stamp-build` from a clean checkout.
#   --hostname H         the --hostname the unit passes.
#   --did D, --handle N  required when the archive is layout 1 (no data/layout):
#                        nothing in a layout-1 directory names its handle, and the
#                        upgrade needs both. A layout-2 archive names its single
#                        account itself; given here, they must match it.
#   --expect-rev REV     the head revision the restored server must report before
#                        the drill writes anything.
#   --expect-records N   the record count it must serve (every collection that
#                        describeRepo lists).
#   --expect-blobs N     the blob count it must serve.
#                        An archive is older than the live server, so each of
#                        these is a value you read from the archive's own night,
#                        never "whatever the live server serves now".
#   --password-file F    a file (mode 0600) holding the account's password: the
#                        drill logs in once and writes one record. The password is
#                        the file's content minus ONE trailing newline, as the
#                        server reads it; it is never printed or put on a command
#                        line.
#   --work DIR           where to work: absent or an empty directory. Default: a
#                        fresh `mktemp -d` under /var/tmp, mode 0700.
#   --keep               leave the work directory (it holds a copy of the signing
#                        key and an export bundle; remove it yourself).
#   --help               this text, exit 0.
#
# Steps, each printed `restore_drill: step N: ...`: 1 admission, 2 extract,
# 3 vintage (upgrade-layout --plan, then the verb, for layout 1), 4 serve the
# restore and print what it serves, 5 log in and write (with --password-file),
# 6 export the account, import it into a fresh directory, serve it and require
# the same getRepo, 7 clean up. The last line is `restore_drill: PASS` (exit 0)
# or `restore_drill: FAIL ...` (exit 1; a refusal to start writes nothing).
#
# What it never does: write to /opt/pds or to any directory it did not create;
# touch systemd; listen on anything but 127.0.0.1 (every server gets `--port 0`,
# relay off, and the printed config line is checked for `relay=no` and
# `bind=127.0.0.1` before the first request); print the signing key, the
# password, a token or the bytes of the session-token secret (its source line is
# printed with a digest of the value). Every server it starts is killed by pid on
# every exit path.
#
# This script copies the guards of pds/tools/rehearse_upgrade.sh on purpose:
# sourcing them would change a script that has run against live data. When
# `pdsd upgrade-layout` is deleted, the layout-1 branch of step 3 (the upgrade)
# and the guards copied from that script go with it; the drill stays as the
# restore proof. A refusal and a failure both exit 1, where rehearse_upgrade.sh
# gives a refusal its own code 2.
set -u
umask 077

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

say() { printf 'restore_drill: %s\n' "$*"; }
info() { printf 'restore_drill:   %s\n' "$*"; }
refuse() {
  printf 'restore_drill: refused: %s\n' "$1" >&2
  printf 'restore_drill: to fix: %s\n' "$2" >&2
  say 'FAIL refused (nothing was written)'
  exit 1
}

# ── arguments ───────────────────────────────────────────────────────────────
ARCHIVE=''
PDSD=''
HOSTNAME_ARG=''
DID=''
HANDLE=''
EXPECT_REV=''
EXPECT_RECORDS=''
EXPECT_BLOBS=''
PWFILE=''
WORK_ARG=''
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --help | -h) usage; exit 0 ;;
    --keep) KEEP=1; shift ;;
    --archive | --pdsd | --hostname | --did | --handle | --expect-rev | --expect-records | --expect-blobs | --password-file | --work)
      [ $# -ge 2 ] || refuse "$1 needs a value" "pass $1 <value>; see --help"
      case "$1" in
        --archive) ARCHIVE=$2 ;;
        --pdsd) PDSD=$2 ;;
        --hostname) HOSTNAME_ARG=$2 ;;
        --did) DID=$2 ;;
        --handle) HANDLE=$2 ;;
        --expect-rev) EXPECT_REV=$2 ;;
        --expect-records) EXPECT_RECORDS=$2 ;;
        --expect-blobs) EXPECT_BLOBS=$2 ;;
        --password-file) PWFILE=$2 ;;
        --work) WORK_ARG=$2 ;;
      esac
      shift 2 ;;
    --port | --port=*) refuse "--port is not taken" "every server this script starts binds 127.0.0.1 on a port the kernel picks; drop --port" ;;
    *) refuse "unknown argument '$1'" "see --help" ;;
  esac
done
[ -n "$ARCHIVE" ] || refuse "--archive is required" "pass --archive <the decrypted tar>"
[ -n "$PDSD" ] || refuse "--pdsd is required" "pass --pdsd <the pdsd to install>"
[ -n "$HOSTNAME_ARG" ] || refuse "--hostname is required" "pass the --hostname the unit passes"
case "$DID$HANDLE" in
  '') ;;
  *) [ -n "$DID" ] && [ -n "$HANDLE" ] || refuse "--did and --handle go together" "pass both, or neither for a layout-2 archive" ;;
esac
for n in "$EXPECT_RECORDS" "$EXPECT_BLOBS"; do
  case "$n" in
    '' | *[!0-9]*) [ -z "$n" ] || refuse "--expect-records and --expect-blobs take a count: [$n]" "pass a whole number" ;;
  esac
done

# ── portability: dash, Linux and macOS ──────────────────────────────────────
if command -v timeout > /dev/null 2>&1; then
  run_t() { timeout "$@"; }
else
  run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
fi
file_mode() { stat -c %a "$1" 2> /dev/null || stat -f %Lp "$1"; }
if command -v sha256sum > /dev/null 2>&1; then SHA='sha256sum'; else SHA='shasum -a 256'; fi
command -v curl > /dev/null 2>&1 || refuse "curl is not installed" "install curl"
command -v tar > /dev/null 2>&1 || refuse "tar is not installed" "install tar"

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
if under_opt_pds "$ARCHIVE"; then
  refuse "--archive $ARCHIVE is /opt/pds or under it: the drill never reads the service's directory" "copy the decrypted archive to a directory of your own"
fi
[ -f "$ARCHIVE" ] && [ -r "$ARCHIVE" ] || refuse "--archive $ARCHIVE is not a readable file" "pass the decrypted tar"
ARCHIVE_DIR=$(canon_dir "$(dirname "$ARCHIVE")") || refuse "--archive cannot be entered" "check its directory's permissions"
ARCHIVE="$ARCHIVE_DIR/$(basename "$ARCHIVE")"
if under_opt_pds "$ARCHIVE"; then
  refuse "--archive $ARCHIVE is /opt/pds or under it: the drill never reads the service's directory" "copy the decrypted archive to a directory of your own"
fi

[ -f "$PDSD" ] && [ -x "$PDSD" ] || refuse "--pdsd $PDSD is not an executable file" "pass the path of a pdsd binary"
PDSD_VER=$("$PDSD" --version 2> /dev/null) || refuse "--pdsd does not answer --version" "pass a pdsd binary"
case "$PDSD_VER" in *-dirty*) refuse "--pdsd is a dirty build ($PDSD_VER)" "build it from a clean checkout with --stamp-build" ;; esac
PDSD_DIR=$(canon_dir "$(dirname "$PDSD")") || refuse "--pdsd cannot be entered" "check its directory's permissions"
PDSD="$PDSD_DIR/$(basename "$PDSD")"

if [ -n "$PWFILE" ]; then
  [ -f "$PWFILE" ] && [ ! -L "$PWFILE" ] || refuse "--password-file $PWFILE is not a regular file" "put the password in a regular 0600 file"
  [ "$(file_mode "$PWFILE")" = 600 ] || refuse "--password-file $PWFILE is not mode 0600" "chmod 0600 it"
  case "$PWFILE" in /*) ;; *) PWFILE="$(pwd -P)/$PWFILE" ;; esac
fi

# The member list: nothing that can write outside the work directory, and
# nothing that is not a file or a directory (the live data has none).
NAMES=$(LC_ALL=C tar -tf "$ARCHIVE" 2> /dev/null) || refuse "--archive does not list as a tar" "fetch and decrypt the archive again; a truncated or corrupt tar is not restored"
TYPES=$(LC_ALL=C tar -tvf "$ARCHIVE" 2> /dev/null) || refuse "--archive does not list as a tar" "fetch and decrypt the archive again"
bad=$(printf '%s\n' "$NAMES" | grep -E '^/|(^|/)\.\.(/|$)' | head -n 1)
badtype=$(printf '%s\n' "$TYPES" | grep -E '^[^-d]| link to ' | head -n 1 | cut -c1-120)
MEMBERS=$(printf '%s\n' "$NAMES" | grep -c .)
[ -z "$bad" ] || refuse "--archive holds a member that leaves the work directory: [$bad]" "this is not an archive pds/backup.sh made; do not extract it"
[ -z "$badtype" ] || refuse "--archive holds a link or a special file: [$badtype]" "the live data has none; this is not an archive pds/backup.sh made"
[ "$MEMBERS" -gt 0 ] || refuse "--archive is empty" "pass a real archive"
if ! printf '%s\n' "$NAMES" | grep -q -E '^(\./)?data/layout/?$'; then
  [ -n "$DID" ] || refuse "the archive is layout 1 (no data/layout), which needs --did and --handle" "pass the DID and handle the layout-1 unit's --did and --handle name"
fi

if [ -n "$WORK_ARG" ]; then
  if under_opt_pds "$WORK_ARG"; then
    refuse "--work $WORK_ARG is /opt/pds or under it" "work under /var/tmp or your home"
  fi
  # `lnk/` names the symlink's target, so the -L test must see `lnk`.
  while :; do
    case $WORK_ARG in ?*/) WORK_ARG=${WORK_ARG%/} ;; *) break ;; esac
  done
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
    while [ "$w" -lt 100 ] && kill -0 "$p" 2> /dev/null; do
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
  say "step $STEP: $1"
}
# fail MESSAGE [FILE...]: what failed, the tails of the named log files (the
# servers and the verbs print no secret), the work directory removed, exit 1.
fail() {
  printf 'restore_drill: step %s FAILED: %s\n' "$STEP" "$1" >&2
  shift
  for f in "$@"; do
    [ -s "$f" ] && { printf 'restore_drill:   --- %s (last lines)\n' "$(basename "$f")" >&2; tail -n 8 "$f" | sed 's/^/restore_drill:   | /' >&2; }
  done
  cleanup
  say "FAIL step $STEP: $STEP_NAME"
  exit 1
}

step 'admission: the archive lists cleanly and holds only files and directories'
STEP_NAME='admission'
info "archive $ARCHIVE: $MEMBERS members"
info "pdsd: $PDSD_VER"

if [ -n "$WORK_ARG" ]; then
  [ -d "$WORK_ARG" ] || mkdir -m 700 "$WORK_ARG" || refuse "cannot create --work $WORK_ARG" "check the parent's permissions"
  WORK=$WORKC
  chmod 700 "$WORK"
else
  WORK=$(mktemp -d /var/tmp/pds-restore-drill.XXXXXX) || refuse "cannot make a work directory under /var/tmp" "pass --work"
  WORK=$(canon_dir "$WORK")
  chmod 700 "$WORK"
fi
OUT="$WORK/o"
mkdir -m 700 "$OUT"
R="$WORK/restored"

# srv_start LABEL DIR: runs the binary in DIR with `--port 0`, waits for its
# listening line, and checks the config line BEFORE any request. Sets SPID,
# SPORT, SOUT, SERR.
srv_start() {
  sl=$1
  sd=$2
  SOUT="$OUT/$sl.out"
  SERR="$OUT/$sl.err"
  : > "$SOUT"
  : > "$SERR"
  ( cd "$sd" && exec "$PDSD" --hostname "$HOSTNAME_ARG" --port 0 ) < /dev/null > "$SOUT" 2> "$SERR" &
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
# srv_stop: SIGTERM the last started server (it drains), wait, then by force.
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
sha_of() { $SHA | cut -c1-12; }

# snapshot PORT SNAPDIR DATADIR: what the server at PORT serves for the account:
# describeRepo, getLatestCommit, getRepo, every listRecords page of every
# collection, getRecord for the first three records, every listBlobs page, and
# the bytes of every blob. Sets SN_RECORDS, SN_BLOBS, SN_REV, SN_REPO,
# SN_SEQ.
snapshot() {
  sp=$1
  sn=$2
  mkdir -m 700 "$sn"
  get "$sp" "com.atproto.repo.describeRepo?repo=$DID" "$sn/describeRepo.json"
  get "$sp" "com.atproto.sync.getLatestCommit?did=$DID" "$sn/latestCommit.json"
  get "$sp" "com.atproto.sync.getRepo?did=$DID" "$sn/repo.car"
  SN_REPO=$($SHA < "$sn/repo.car" | cut -c1-16)
  rm -f "$sn/repo.car"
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
  : > "$sn/cids"
  cursor=''
  pg=0
  while [ "$pg" -lt 5000 ]; do
    q="com.atproto.sync.listBlobs?did=$DID&limit=1000"
    [ -z "$cursor" ] || q="$q&cursor=$cursor"
    get "$sp" "$q" "$sn/listBlobs.$pg.json"
    sed -n 's/.*"cids":\[\([^]]*\)\].*/\1/p' "$sn/listBlobs.$pg.json" | tr -d '"' | tr ',' '\n' | awk '{ print }' >> "$sn/cids"
    cursor=$(json_str "$sn/listBlobs.$pg.json" cursor)
    pg=$((pg + 1))
    [ -n "$cursor" ] || break
  done
  grep -v '^$' "$sn/cids" > "$sn/cids.n"
  mv "$sn/cids.n" "$sn/cids"
  : > "$sn/blobs"
  while IFS= read -r cid; do
    get "$sp" "com.atproto.sync.getBlob?did=$DID&cid=$cid" "$sn/blob.bin"
    printf '%s %s\n' "$cid" "$($SHA < "$sn/blob.bin" | cut -c1-64)" >> "$sn/blobs"
  done < "$sn/cids"
  rm -f "$sn/blob.bin"
  SN_RECORDS=$(wc -l < "$sn/uris" | tr -d ' ')
  SN_BLOBS=$(wc -l < "$sn/cids" | tr -d ' ')
  SN_REV=$(json_str "$sn/latestCommit.json" rev)
  SN_SEQ=$(cat "$3/data/events/.last" 2> /dev/null || echo none)
  info "head rev=$SN_REV getRepo=$SN_REPO records=$SN_RECORDS blobs=$SN_BLOBS last event sequence=$SN_SEQ"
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
# secret_report LABEL DIR: the secret's source line and a digest of its value.
secret_report() {
  SECRET_LINE=$(grep '^serve: session-token secret:' "$SOUT" | head -n 1)
  [ -n "$SECRET_LINE" ] || fail "$1: the server printed no session-token secret line" "$SOUT"
  SECRET_DIGEST=$(secret_digest "$2" "$SECRET_LINE")
  info "$SECRET_LINE (value digest $SECRET_DIGEST)"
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

# ── step 2: extract ─────────────────────────────────────────────────────────
step 'extract the archive into a 0700 directory'
STEP_NAME='extract'
[ "$(file_mode "$WORK")" = 700 ] || fail "the work directory is not mode 0700"
mkdir -m 700 "$R"
tar -xpf "$ARCHIVE" -C "$R" 2> "$OUT/tar.err" || fail "tar -xpf failed: $(head -n 1 "$OUT/tar.err")" "$OUT/tar.err"
[ -d "$R/data" ] && [ -d "$R/secrets" ] || fail "the archive holds no data/ and secrets/ (is it an archive pds/backup.sh made?)"
# The archive is read-only evidence; the copy is what is worked on.
chmod -R u+rwX "$R" 2> /dev/null
if [ -e "$R/secrets/password" ]; then
  rm -f "$R/secrets/password"
  info "removed secrets/password from the COPY (an old archive holds one; the upgrade refuses it)"
fi
for pf in "$R"/secrets/accounts/*/password; do
  [ -e "$pf" ] || continue
  rm -f "$pf"
  info "removed ${pf#"$R"/} from the COPY (an old archive holds one; the upgrade refuses it)"
done
info "extracted $MEMBERS members to $R (mode 0700)"

# ── step 3: vintage ─────────────────────────────────────────────────────────
step 'vintage: layout 1 is upgraded, layout 2 is read'
STEP_NAME='vintage'
if [ ! -e "$R/data/layout" ]; then
  info 'layout 1 (no data/layout)'
  [ -n "$DID" ] && [ -n "$HANDLE" ] || fail "the archive is layout 1, which needs --did and --handle (nothing in a layout-1 directory names the handle)"
  VERB_FLAGS="--did $DID --handle $HANDLE --hostname $HOSTNAME_ARG"
  ( cd "$R" && run_t 120 "$PDSD" upgrade-layout --plan $VERB_FLAGS ) < /dev/null > "$OUT/plan.out" 2> "$OUT/plan.err"
  PRC=$?
  sed 's/^/restore_drill:   | /' "$OUT/plan.out"
  [ "$PRC" = 0 ] || fail "upgrade-layout --plan exited $PRC: $(head -n 1 "$OUT/plan.err")" "$OUT/plan.err"
  grep -q 'nothing was written' "$OUT/plan.out" || fail "the plan does not say nothing was written" "$OUT/plan.out"
  ( cd "$R" && run_t 600 "$PDSD" upgrade-layout $VERB_FLAGS ) < /dev/null > "$OUT/verb.out" 2> "$OUT/verb.err"
  VRC=$?
  sed 's/^/restore_drill:   | /' "$OUT/verb.out" "$OUT/verb.err"
  [ "$VRC" = 0 ] || fail "upgrade-layout exited $VRC: $(head -n 1 "$OUT/verb.err")" "$OUT/verb.err"
  grep -q 'upgraded data/ to layout 2' "$OUT/verb.out" || fail "the verb did not say it upgraded data/ to layout 2" "$OUT/verb.out"
  [ -f "$R/data/layout" ] || fail "no data/layout after the verb"
else
  info 'layout 2 (data/layout exists)'
  n=0
  found=''
  for ad in "$R"/data/accounts/*/; do
    [ -d "$ad" ] || continue
    n=$((n + 1))
    found=$(basename "$ad")
  done
  [ "$n" = 1 ] || fail "data/accounts/ holds $n accounts; the drill restores exactly one"
  if [ -n "$DID" ] && [ "$DID" != "$found" ]; then
    fail "--did $DID is not the archive's account ($found)"
  fi
  DID=$found
  AH=$(head -n 1 "$R/data/accounts/$DID/handle" 2> /dev/null)
  [ -n "$AH" ] || fail "data/accounts/$DID/handle is missing or empty"
  if [ -n "$HANDLE" ] && [ "$HANDLE" != "$AH" ]; then
    fail "--handle $HANDLE is not the archive's handle ($AH)"
  fi
  HANDLE=$AH
fi
info "account $DID, handle $HANDLE"

# ── step 4: serve the restore ───────────────────────────────────────────────
step 'serve the restored directory and print what it serves'
STEP_NAME='serve'
srv_start restored "$R"
secret_report restored "$R"
grep -q 'serve: stats account did=' "$SOUT" || fail "the restored server's stats line names no account" "$SOUT"
snapshot "$SPORT" "$OUT/snap.restored" "$R"
BEFORE_REV=$SN_REV
LAST_REPO=$SN_REPO
LAST_RECORDS=$SN_RECORDS
LAST_BLOBS=$SN_BLOBS
LAST_SNAP="$OUT/snap.restored"
[ -n "$BEFORE_REV" ] || fail "the restored server reported no head revision"
if [ -n "$EXPECT_REV" ]; then
  [ "$BEFORE_REV" = "$EXPECT_REV" ] || fail "head rev is $BEFORE_REV, expected $EXPECT_REV"
  info "head rev equals --expect-rev"
fi
if [ -n "$EXPECT_RECORDS" ]; then
  [ "$SN_RECORDS" = "$EXPECT_RECORDS" ] || fail "the restore serves $SN_RECORDS records, expected $EXPECT_RECORDS"
  info "record count equals --expect-records"
fi
if [ -n "$EXPECT_BLOBS" ]; then
  [ "$SN_BLOBS" = "$EXPECT_BLOBS" ] || fail "the restore serves $SN_BLOBS blobs, expected $EXPECT_BLOBS"
  info "blob count equals --expect-blobs"
fi

# ── step 5: one login and write ─────────────────────────────────────────────
if [ -n "$PWFILE" ]; then
  step 'log in and write one record'
  STEP_NAME='write'
  write_login_body > "$OUT/login.json"
  lc=$(curl -sS --max-time 60 -o "$OUT/session.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary @"$OUT/login.json" "http://127.0.0.1:$SPORT/xrpc/com.atproto.server.createSession" 2> "$OUT/curl.err") || fail "login request failed: $(head -n 1 "$OUT/curl.err")"
  rm -f "$OUT/login.json"
  [ "$lc" = 200 ] || fail "createSession answered HTTP $lc ($(sed -n 's/.*"error":"\([^"]*\)".*/\1/p' "$OUT/session.json" | head -n 1)): is --password-file the account's password?"
  ACCESS=$(json_str "$OUT/session.json" accessJwt)
  rm -f "$OUT/session.json"
  [ -n "$ACCESS" ] || fail "createSession returned no access token"
  printf 'header = "Authorization: Bearer %s"\n' "$ACCESS" > "$OUT/auth.curl"
  ACCESS=''
  WRKEY='2restoredrill'
  printf '{"repo":"%s","collection":"app.bsky.feed.post","rkey":"%s","record":{"$type":"app.bsky.feed.post","text":"a restore drill write","createdAt":"2026-01-02T00:00:00.000Z"}}' "$DID" "$WRKEY" > "$OUT/write.json"
  wc=$(curl -sS --max-time 60 -o "$OUT/write.resp" -w '%{http_code}' -X POST -K "$OUT/auth.curl" -H 'Content-Type: application/json' --data-binary @"$OUT/write.json" "http://127.0.0.1:$SPORT/xrpc/com.atproto.repo.createRecord" 2> "$OUT/curl.err") || fail "createRecord request failed: $(head -n 1 "$OUT/curl.err")"
  rm -f "$OUT/auth.curl" "$OUT/write.json"
  [ "$wc" = 200 ] || fail "createRecord answered HTTP $wc ($(sed -n 's/.*"error":"\([^"]*\)".*/\1/p' "$OUT/write.resp" | head -n 1))"
  rm -f "$OUT/write.resp"
  info "logged in and wrote $WRKEY"
  snapshot "$SPORT" "$OUT/snap.written" "$R"
  [ "$SN_REV" != "$BEFORE_REV" ] || fail "the head rev did not move after the write ($BEFORE_REV)"
  [ "$SN_RECORDS" = $((LAST_RECORDS + 1)) ] || fail "records after the write: $SN_RECORDS, want $((LAST_RECORDS + 1))"
  info "the head rev moved from $BEFORE_REV to $SN_REV"
  LAST_REPO=$SN_REPO
  LAST_RECORDS=$SN_RECORDS
  LAST_BLOBS=$SN_BLOBS
  LAST_SNAP="$OUT/snap.written"
else
  step 'no --password-file: login and write skipped'
  STEP_NAME='write'
fi

# ── step 6: export, import into a fresh directory, serve ────────────────────
step 'stop, export the account, import it into a fresh directory, serve it'
STEP_NAME='export and import'
srv_stop
mkdir -m 700 "$R/exports"
( cd "$R" && run_t 120 "$PDSD" account export --did "$DID" ) < /dev/null > "$OUT/export.out" 2> "$OUT/export.err"
XRC=$?
[ "$XRC" = 0 ] || fail "account export exited $XRC: $(head -n 1 "$OUT/export.err")" "$OUT/export.err"
[ -d "$R/exports/$DID" ] || fail "account export wrote no exports/$DID"
info "$(tail -n 1 "$OUT/export.out" | cut -c1-160)"
F="$WORK/fresh"
mkdir -m 700 "$F"
mkdir "$F/data"
mkdir -p "$F/secrets/accounts"
( cd "$F" && run_t 60 "$PDSD" keygen --token-secret ) < /dev/null > "$OUT/keygen.out" 2> "$OUT/keygen.err"
KRC=$?
[ "$KRC" = 0 ] || fail "keygen --token-secret exited $KRC: $(head -n 1 "$OUT/keygen.err")" "$OUT/keygen.err"
mkdir -m 700 "$F/exports"
cp -pR "$R/exports/$DID" "$F/exports/$DID" || fail "cannot copy the bundle into the fresh directory"
( cd "$F" && run_t 120 "$PDSD" account import --did "$DID" --hostname "$HOSTNAME_ARG" ) < /dev/null > "$OUT/import.out" 2> "$OUT/import.err"
IRC=$?
[ "$IRC" = 0 ] || fail "account import exited $IRC: $(head -n 1 "$OUT/import.err")" "$OUT/import.err"
info "$(tail -n 1 "$OUT/import.out" | cut -c1-160)"
srv_start imported "$F"
snapshot "$SPORT" "$OUT/snap.imported" "$F"
[ "$SN_REPO" = "$LAST_REPO" ] || fail "the imported getRepo ($SN_REPO) differs from the restored server's last ($LAST_REPO)"
[ "$SN_RECORDS" = "$LAST_RECORDS" ] || fail "the imported directory serves $SN_RECORDS records, the restore served $LAST_RECORDS"
[ "$SN_BLOBS" = "$LAST_BLOBS" ] || fail "the imported directory serves $SN_BLOBS blobs, the restore served $LAST_BLOBS"
SAME_BAD=''
same_snapshot "$LAST_SNAP" "$OUT/snap.imported" || fail "what the imported server serves differs from the restore's (${SAME_BAD:-the file lists differ})"
info "imported getRepo equals the restored server's last getRepo ($LAST_REPO); records, blobs and every record page are identical"
srv_stop

# ── step 7: clean up ────────────────────────────────────────────────────────
step 'kill every server, remove the work directory'
STEP_NAME='cleanup'
if [ "$KEEP" = 1 ]; then
  cleanup
  info "kept $WORK (it holds a copy of the signing key and the export bundle: remove it yourself)"
else
  cleanup
  [ ! -e "$WORK" ] || { say "FAIL step $STEP: the work directory is still there"; exit 1; }
  info "removed $WORK"
fi
say PASS
exit 0
