#!/bin/sh
# pds/backup.sh — one encrypted off-box backup of a live PDS deployment.
# Run by pds-backup.service on the pds-backup.timer schedule; see
# docs/ops/PDS-DEPLOY.md § "Scheduled encrypted backups" for installation.
#
# ── WHY THIS STOPS THE SERVER ────────────────────────────────────────────────
#
# docs/ops/PDS-DEPLOY.md § "Backup and restore" fixes the consistency rule:
# a file-level copy must be taken with the server STOPPED or from an atomic
# filesystem snapshot, because `applyRequest`'s write serialization
# (pds/shell/server.mdk) is a single `liftIO` inside one cooperatively
# scheduled process, not a lock an external `tar` can take. A copy taken
# while the server runs can capture a torn write.
#
# This box has no snapshot facility to use instead: the data lives on a plain
# ext4 partition with no LVM and no btrfs. So the stop is not a preference,
# it is the only correct option available, and this script takes it.
#
# The outage is the ARCHIVE, not the upload: the server is started again as
# soon as the encrypted archive exists on local disk, and the upload to
# off-box storage happens afterwards with the server already serving.
#
# ── WHAT IT DOES WITH THE SERVER'S STATE ─────────────────────────────────────
#
# The unit's state is read once, on entry, and decides everything:
#
#   active, activating, reloading   stop it, archive, start it again. Only a
#                                   run that stopped the unit starts it.
#   inactive, an operator verb      archive nothing, start nothing, exit 1. A
#   (pdsd account ..., upgrade-     verb is rewriting data/ and the next start
#   layout) holds the data lock     would contend with it.
#   inactive, nobody running        archive, leave it stopped. The operator
#                                   stopped it, and a start would announce a
#                                   deleted account's removal early.
#   failed                          archive, leave it failed. A start would
#                                   clear the failure the owner was paged for.
#   not loaded (not-found, error,   exit 1 before anything is stopped.
#   masked)
#
# `pgrep -x pdsd` counts any `pdsd` on the box, so with the unit stopped a
# drill or gate running at the backup hour makes the run fail and page; that is
# loud and accepted.
#
# A verb is running when a `pdsd` process exists, or when the newest
# data/.lock/gen.<n>/owner changes between two reads four seconds apart. The
# process test sees a verb inside one long step, which beats only before each
# step; the beat test sees a holder whose process is not named `pdsd`. An
# owner file that does not change is a lock left by a killed run. This script
# does not take that lock itself: run as root, its generation would be
# unreadable to the pds user, which would read it as half-created and claim
# over it.
#
# ── WHY IT CANNOT VERIFY ITS OWN BACKUPS ─────────────────────────────────────
#
# The archive is encrypted to a public key whose PRIVATE half deliberately
# never touches this box (criterion B16, docs/ops/PDS-LAUNCH-PLAN.md): that is
# what makes a box compromise unable to read the backups it produced. The
# direct consequence is that nothing here can decrypt what it just wrote, so
# "the backup is restorable" is NOT a property this script establishes. It
# checks that the archive is non-empty and that the uploaded object matches
# the local one. The restore drill (criterion D5) is a manual, periodic
# exercise on a machine that holds the private key, and it is the only thing
# that proves a backup is good.
set -eu

CONFIG=${PDS_BACKUP_CONFIG:-/etc/pds/backup.env}

log() { echo "pds-backup: $1"; }
fail() { echo "pds-backup: $1" >&2; exit 1; }

[ -r "$CONFIG" ] || fail "cannot read $CONFIG (see docs/ops/PDS-DEPLOY.md)"
# shellcheck disable=SC1090
. "$CONFIG"

: "${PDS_ROOT:?PDS_ROOT not set in $CONFIG}"
: "${PDS_UNIT:?PDS_UNIT not set in $CONFIG}"
: "${AGE_RECIPIENT:?AGE_RECIPIENT not set in $CONFIG}"
: "${RCLONE_CONFIG_PATH:?RCLONE_CONFIG_PATH not set in $CONFIG}"
: "${RCLONE_REMOTE:?RCLONE_REMOTE not set in $CONFIG}"

# Both are operator-installed and neither ships with the base system, so say
# which one is missing rather than letting a pipe fail with "not found".
command -v age >/dev/null 2>&1 || fail 'age is not installed (apt install age, or https://age-encryption.org)'
command -v rclone >/dev/null 2>&1 || fail 'rclone is not installed (apt install rclone)'

[ -d "$PDS_ROOT/data" ] || fail "no data directory at $PDS_ROOT/data"
[ -d "$PDS_ROOT/secrets" ] || fail "no secrets directory at $PDS_ROOT/secrets"

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/pds-backup.XXXXXX")
chmod 0700 "$WORK"

# The server must come back up whatever happens next, but only if this run
# stopped it: a failed archive or upload must not leave a serving deployment
# down until someone notices, while an operator-stopped or failed unit must
# stay as it was found. The EXIT trap fires on normal exit and on `set -e`'s
# exit; a signal ends the shell through `exit`, so the same trap runs and the
# script cannot carry on past the signal with its work directory deleted. The
# work directory goes before the start so a second signal during the start
# cannot leave an encrypted archive behind, and `we_stopped` is cleared only
# after the post-archive start succeeds, so the EXIT trap retries a start that
# failed instead of leaving the unit down without a word.
we_stopped=no
restore_service() {
  rm -rf "$WORK"
  if [ "$we_stopped" = yes ]; then
    we_stopped=no
    systemctl start "$PDS_UNIT" || echo "pds-backup: FAILED to restart $PDS_UNIT" >&2
  fi
}
trap restore_service EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# The newest lock generation and its owner stamp as one string; empty when
# there is no lock directory.
lock_beat() {
  newest=-1
  for g in "$PDS_ROOT"/data/.lock/gen.*; do
    [ -d "$g" ] || continue
    n=${g##*/gen.}
    case $n in '' | *[!0-9]*) continue ;; esac
    [ "$n" -gt "$newest" ] && newest=$n
  done
  [ "$newest" -ge 0 ] || return 0
  printf '%s:%s' "$newest" "$(cat "$PDS_ROOT/data/.lock/gen.$newest/owner" 2>/dev/null || true)"
}

verb_running() {
  if pgrep -x pdsd >/dev/null 2>&1; then
    holder='a pdsd process is running'
    return 0
  fi
  first=$(lock_beat)
  [ -n "$first" ] || return 1
  sleep 4
  if [ "$(lock_beat)" != "$first" ]; then
    holder="the data lock (generation ${first%%:*}) has a live heartbeat"
    return 0
  fi
  return 1
}

# A layout-2 tree has data/layout and one data/accounts/<name>/head per
# account, each with secrets/accounts/<name>/key.hex; a layout-1 tree has no
# data/layout and keeps its one account at data/head and secrets/key.hex. An
# archive of anything else would restore into a server that cannot serve.
content_floor() {
  if [ -f "$PDS_ROOT/data/layout" ]; then
    layout=2
    accounts=0
    for h in "$PDS_ROOT"/data/accounts/*/head; do
      [ -f "$h" ] || continue
      name=${h%/head}
      name=${name##*/}
      [ -f "$PDS_ROOT/secrets/accounts/$name/key.hex" ] \
        || fail "account $name has no secrets/accounts/$name/key.hex; nothing uploaded"
      accounts=$((accounts + 1))
    done
    [ "$accounts" -ge 1 ] || fail 'layout 2 tree has no data/accounts/*/head; nothing uploaded'
  else
    layout=1
    [ -f "$PDS_ROOT/data/head" ] || fail 'layout 1 tree has no data/head; nothing uploaded'
    [ -f "$PDS_ROOT/secrets/key.hex" ] || fail 'layout 1 tree has no secrets/key.hex; nothing uploaded'
    accounts=1
  fi
  log "layout $layout, $accounts account(s)"
}

SHOW=$(systemctl show -p LoadState -p ActiveState "$PDS_UNIT") \
  || fail "cannot read the state of $PDS_UNIT"
LOAD=
STATE=
while IFS= read -r line; do
  case $line in
    LoadState=*) LOAD=${line#LoadState=} ;;
    ActiveState=*) STATE=${line#ActiveState=} ;;
  esac
done <<EOF
$SHOW
EOF
# An unknown unit reads as `inactive`, which would archive a deployment that
# is not the one this config names.
case $LOAD in
  '')
    fail "cannot read the load state of $PDS_UNIT; archived nothing"
    ;;
  not-found | error | masked)
    fail "$PDS_UNIT is not loaded (LoadState=$LOAD); archived nothing"
    ;;
esac
case $STATE in
  active | activating | reloading)
    log "stopping $PDS_UNIT for the archive"
    we_stopped=yes
    systemctl stop "$PDS_UNIT"
    ;;
  inactive)
    if verb_running; then
      fail "$PDS_UNIT is stopped but $holder; archived nothing and started nothing"
    fi
    log "$PDS_UNIT is stopped; archiving it as found"
    ;;
  failed)
    log "$PDS_UNIT is failed; archiving it as found"
    ;;
  *)
    fail "$PDS_UNIT is $STATE; archived nothing"
    ;;
esac

content_floor

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
ARCHIVE="$WORK/pds-$STAMP.tar.age"
TAR_RC="$WORK/tar.rc"

# `tar -p` preserves the 0600 modes on the signing key, the session-token
# secret and the credential. A backup that widened one restores into a server
# that refuses to start (`requirePrivateMode`, pds/shell/layout.mdk).
#
# The left side of a pipe runs in a subshell, and `set -o pipefail` is not
# POSIX, so tar reports its own failure through a file. Without this, a tar
# that died halfway still feeds `age` a valid prefix, `age` exits 0, and a
# TRUNCATED archive uploads as if it were whole.
{ tar -cpf - -C "$PDS_ROOT" data secrets || printf '%s' "$?" >"$TAR_RC"; } \
  | age -r "$AGE_RECIPIENT" -o "$ARCHIVE"

if [ -s "$TAR_RC" ]; then
  fail "tar failed (exit $(cat "$TAR_RC")); the archive is incomplete and was not uploaded"
fi
[ -s "$ARCHIVE" ] || fail 'age produced an empty archive; nothing uploaded'

if [ "$we_stopped" = yes ]; then
  log "archive written, restarting $PDS_UNIT before the upload"
  systemctl start "$PDS_UNIT"
  we_stopped=no
else
  log 'archive written'
fi

LOCAL_BYTES=$(wc -c <"$ARCHIVE" | tr -d ' ')
log "uploading $LOCAL_BYTES bytes to $RCLONE_REMOTE"

# `copyto` rather than `rcat`: it verifies the uploaded object against the
# local file, where a streamed `rcat` would report success for a short write.
rclone --config "$RCLONE_CONFIG_PATH" copyto "$ARCHIVE" \
  "$RCLONE_REMOTE/pds-$STAMP.tar.age" \
  || fail 'rclone upload failed; the local archive is discarded and this run made no backup'

REMOTE_BYTES=$(rclone --config "$RCLONE_CONFIG_PATH" size --json \
  "$RCLONE_REMOTE/pds-$STAMP.tar.age" 2>/dev/null \
  | tr ',' '\n' | sed -n 's/.*"bytes":[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)

[ -n "$REMOTE_BYTES" ] || fail 'uploaded object could not be read back; treat this run as failed'
[ "$REMOTE_BYTES" = "$LOCAL_BYTES" ] \
  || fail "uploaded object is $REMOTE_BYTES bytes, local archive is $LOCAL_BYTES; treat this run as failed"

log "ok: pds-$STAMP.tar.age, $LOCAL_BYTES bytes, verified on the remote"

if [ -n "${BACKUP_PING_URL:-}" ]; then
  curl -fsS --max-time 20 "$BACKUP_PING_URL" >/dev/null || log 'ping failed'
fi
