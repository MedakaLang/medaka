#!/bin/sh
# blocked-because: detached-process — the server and its stub appviews must keep running while the client talks to them, then be killed by pid
# Gate A (#2481, #2525): drive `pds/serve.mdk` end to end over its real
# loopback socket with a plain synchronous client (`pds/test/
# serve_client_main.mdk`, over `stdlib/net` — not `net_async`, which is the
# server's own scheduler and has no business inside a test client). Every
# case below is graded by that client's PASS/FAIL last line, exactly the
# convention `pds/test/store_persistence_main.mdk` already uses.
set -eu

ROOT=${MEDAKA_ROOT:?set MEDAKA_ROOT to the repo root}
MEDAKA=${MEDAKA:-"$ROOT/medaka"}
SERVE_SRC="$ROOT/pds/serve.mdk"
CLIENT_SRC="$ROOT/pds/test/serve_client_main.mdk"
SUBSCRIBE_SRC="$ROOT/pds/test/serve_subscribe_main.mdk"
STUB_SRC="$ROOT/pds/test/appview_stub_main.mdk"
CRAWL_STUB_SRC="$ROOT/pds/test/crawl_stub_main.mdk"
RACE_SRC="$ROOT/pds/test/dirlock_race_main.mdk"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pds-serve-e2e.XXXXXX")
SERVER_PID=""
# The stub appviews the proxy cases forward to. They outlive individual servers
# (one stub serves several cases), so they are cleaned up here rather than case
# by case, and an abandoned one would hold a port for the rest of the run.
STUB_PIDS=""

cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  for pid in $STUB_PIDS; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# The server's stderr must be EMPTY. It carried an exception while a file this
# program created was necessarily 0644; now that every secret it writes lands
# 0600 there is nothing left to warn about, so any stderr line at all is a
# failure again.
require_empty() {
  [ ! -s "$1" ] || {
    cat "$1" >&2
    fail "$2 emitted stderr"
  }
}

# A path's permission bits as three octal digits. Both arms are live: CI is
# Linux, and this gate must still run on macOS.
file_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}

# Every file the server creates holding a secret is owner-only. A gate that
# asserted only that the file EXISTS would pass on a world-readable one.
require_owner_only() {
  got=$(file_mode "$1")
  [ "$got" = "600" ] || fail "$2: $1 is mode $got, expected 600"
}

[ -x "$MEDAKA" ] || fail "build medaka first (missing $MEDAKA)"

# ── build both native drivers up front ──────────────────────────────────────
# Both `serve.mdk` (Async, Net) and the test client (Net) are native-only:
# `stdlib/net` is unbound in the interpreter and rejected by Wasm.

# `--stamp-build` bakes the commit, the compiler fingerprint and the build date
# into the binary, which is how a deployed pdsd is built and therefore how this
# gate builds one; case 59 reads them back off `--version`. Every other case
# below exercises that same stamped binary rather than a variant of it.
# The six builds write distinct outputs and logs, so they run concurrently
# (concurrent `medaka build` is safe; two `make medaka` runs are not). Every
# build is waited on and its status kept before any failure is reported, so
# the failure reported is the first one in the list below, as it was serially.
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$SERVE_SRC" -o "$WORK/pdsd" \
  --stamp-build > "$WORK/build_serve.log" 2>&1 &
PID_BUILD_SERVE=$!
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$CLIENT_SRC" -o "$WORK/client" \
  > "$WORK/build_client.log" 2>&1 &
PID_BUILD_CLIENT=$!
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$SUBSCRIBE_SRC" \
  -o "$WORK/subclient" > "$WORK/build_subclient.log" 2>&1 &
PID_BUILD_SUBCLIENT=$!
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$STUB_SRC" \
  -o "$WORK/appview" > "$WORK/build_appview.log" 2>&1 &
PID_BUILD_APPVIEW=$!
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$CRAWL_STUB_SRC" \
  -o "$WORK/crawlstub" > "$WORK/build_crawlstub.log" 2>&1 &
PID_BUILD_CRAWLSTUB=$!
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 "$MEDAKA" build "$RACE_SRC" \
  -o "$WORK/race" > "$WORK/build_race.log" 2>&1 &
PID_BUILD_RACE=$!

RC_BUILD_SERVE=0; wait "$PID_BUILD_SERVE" || RC_BUILD_SERVE=$?
RC_BUILD_CLIENT=0; wait "$PID_BUILD_CLIENT" || RC_BUILD_CLIENT=$?
RC_BUILD_SUBCLIENT=0; wait "$PID_BUILD_SUBCLIENT" || RC_BUILD_SUBCLIENT=$?
RC_BUILD_APPVIEW=0; wait "$PID_BUILD_APPVIEW" || RC_BUILD_APPVIEW=$?
RC_BUILD_CRAWLSTUB=0; wait "$PID_BUILD_CRAWLSTUB" || RC_BUILD_CRAWLSTUB=$?
RC_BUILD_RACE=0; wait "$PID_BUILD_RACE" || RC_BUILD_RACE=$?

if [ "$RC_BUILD_SERVE" -ne 0 ]; then
  cat "$WORK/build_serve.log" >&2
  fail 'native serve.mdk build failed'
fi
if [ "$RC_BUILD_CLIENT" -ne 0 ]; then
  cat "$WORK/build_client.log" >&2
  fail 'native serve_client_main.mdk build failed'
fi
if [ "$RC_BUILD_SUBCLIENT" -ne 0 ]; then
  cat "$WORK/build_subclient.log" >&2
  fail 'native serve_subscribe_main.mdk build failed'
fi
if [ "$RC_BUILD_APPVIEW" -ne 0 ]; then
  cat "$WORK/build_appview.log" >&2
  fail 'native appview_stub_main.mdk build failed'
fi
if [ "$RC_BUILD_CRAWLSTUB" -ne 0 ]; then
  cat "$WORK/build_crawlstub.log" >&2
  fail 'native crawl_stub_main.mdk build failed'
fi
if [ "$RC_BUILD_RACE" -ne 0 ]; then
  cat "$WORK/build_race.log" >&2
  fail 'native dirlock_race_main.mdk build failed'
fi

# ── fixed fixture identity, mirroring store_persistence_main's convention ──
DID='did:plc:servee2egatefixture00001'
HANDLE='alice.test'
HOSTNAME='pds.test'
# Any valid secp256k1 scalar; the same one store_persistence_main.mdk uses.
SECRET_HEX='c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721'
COLLECTION='app.bsky.feed.post'
RKEY='e2egatefixture'
RECORD_TEXT='pds serve_e2e gate fixture record'
# The blob case 14 uploads before the restart and reads back after it. Its
# declared media type is deliberately NOT the default an unknown blob would be
# served as (`application/octet-stream`), so a restart that recovered the bytes
# and lost the declared type fails rather than passing by coincidence.
BLOB_TEXT='pds serve_e2e gate fixture blob bytes'
BLOB_MIME='text/plain'
# A SECOND blob, so the residue cases (15-18) can assert that skipping one
# damaged blob still loads every other blob in the same data directory. Its
# declared type is distinct from the first's, which is what lets the sidecar
# of the first be found on disk by content rather than by CID-hex file name.
BLOB2_TEXT='pds serve_e2e gate fixture blob bytes, the second'
BLOB2_MIME='application/x-e2e-second'
# A THIRD declared type, for case 4d's dribbled blob. It must differ from the
# first two for the same reason they differ from each other: `blob1_sidecar`
# finds a sidecar on disk by its declared type, and two blobs sharing one type
# would make that lookup pick either of them.
SLOW_MIME='application/x-e2e-slow'
# A blob declared `text/html` (#2948) — the MIME type a browser navigating
# straight to the blob URL would otherwise render as this origin's own live
# document rather than download.
HTML_BLOB_TEXT='<script>pds serve_e2e gate fixture html blob</script>'
HTML_BLOB_MIME='text/html'

# The session-token secret, which is NOT the repository signing key: the two
# are separate secrets by design, and this gate proves the server accepts a
# token minted from the one it was handed in `secrets/token.hex`.
TOKEN_SECRET_HEX='7f1c0a6d2b93e45880ac31f6d5e27b04913ca8e6f27d4b51a03c8e19d6b4720f'

# The account password. It reaches the server in a FILE and never as an
# argument value: an argument is visible in `ps` output to every user on the
# box, which is why `pds/serve.mdk` reads `secrets/accounts/<did>/password`
# and takes no
# `--password`. The trailing newline is deliberate — it is what every editor
# and `printf %s\n` leaves, and the server strips exactly one.
PASSWORD='s-sessions e2e gate password'

# The services an `atproto-proxy` header may name on the proxy servers below,
# and a DID no server here is configured for: the confused-deputy case is
# entirely about the difference between a configured audience and that one.
#
# The chat DID is the SECOND configured audience, given its own egress proxy on
# its own port. Nothing in the server knows either of these names — they are
# values this gate puts in the configured set, exactly as an operator would.
APPVIEW_DID='did:web:appview.test'
CHAT_DID='did:web:chat.test'
ATTACKER_DID='did:web:attacker.example'
LISTCONVOS='/xrpc/chat.bsky.convo.listConvos'
# The stub answers 203 rather than 200 deliberately. The status a proxied read
# returns must be the APPVIEW's, so a PDS that composed its own 200 around a
# forwarded body would pass a case expecting 200 and fails this one.
STUB_STATUS=203
TIMELINE='/xrpc/app.bsky.feed.getTimeline?limit=2'

# Every data directory below is named `data`, inside the directory its server
# runs in: the server always serves `data/` under its working directory.
DATA="$WORK/main/data"
mkdir -p "$DATA"
printf '%s\n' "$SECRET_HEX" > "$WORK/key.hex"
printf '%s\n' "$TOKEN_SECRET_HEX" > "$WORK/token.hex"
printf '%s\n' "$PASSWORD" > "$WORK/password"
# The server refuses a group- or world-readable signing key or session-token
# secret before it binds (case 25 below proves the refusal), so every hex
# secret this gate hands it is owner-only. `mktemp -d` already made $WORK 0700;
# these are the files inside it the server actually grades.
chmod 600 "$WORK/key.hex" "$WORK/token.hex" "$WORK/password"

# secrets_root <dir> <key file> <token file> <password file>: make <dir> a
# working directory the server can run in, holding copies of the given files
# at the fixed paths it reads ($DID's `secrets/accounts/$DID/key.hex` and
# `secrets/accounts/$DID/password`, and `secrets/token.hex`). `-` leaves that
# file out. `cp -p` keeps each file's mode, which is what the private-mode
# cases below grade.
secrets_root() {
  mkdir -p "$1/secrets/accounts/$DID"
  [ "$2" = - ] || cp -p "$2" "$1/secrets/accounts/$DID/key.hex"
  [ "$3" = - ] || cp -p "$3" "$1/secrets/token.hex"
  [ "$4" = - ] || cp -p "$4" "$1/secrets/accounts/$DID/password"
}

# Two working directories carry almost every case. RUN is the steady-state
# layout: a signing key and a session-token secret, and no password, because
# a server that finds the password file beside an existing credential refuses
# to start. BOOT adds the password, for the `--init` run that creates the
# account, which derives its credential from it. The gate runs from RUN unless
# a case says otherwise.
#
# Every data directory's first start is `--init --did "$DID" --handle
# "$HANDLE"`, which creates layout 2 with that one account; every later start
# passes neither flag, since the server hosts the accounts `data/accounts/`
# lists and refuses both without `--init`.
RUN="$WORK/run"
BOOT="$WORK/boot"
secrets_root "$RUN" "$WORK/key.hex" "$WORK/token.hex" -
secrets_root "$BOOT" "$WORK/key.hex" "$WORK/token.hex" "$WORK/password"
cd "$RUN"

# enter_root <secrets dir> <data dir>: cd into the working directory a server
# over <data dir> runs in, which is the directory holding it, after giving it
# the `secrets/` that <secrets dir> (a `secrets_root` directory) holds. The
# copy is refreshed only when it differs, so a second server started over a
# live one's directory from the same secrets leaves the first one's files be.
# `cp -Rp` keeps each file's mode. Meant for the subshell a server is exec'd
# from, so the `cd` goes no further than that server.
enter_root() {
  root=$(dirname "$2")
  [ "$(basename "$2")" = data ] || fail "enter_root: $2 is not named data"
  if ! diff -r "$1/secrets" "$root/secrets" >/dev/null 2>&1; then
    rm -rf "$root/secrets"
    [ ! -d "$1/secrets" ] || cp -Rp "$1/secrets" "$root/secrets"
  fi
  cd "$root"
}

# Prints the readiness port once `pattern` (readiness line) appears in
# `logfile`, or fails after ~10s. `pattern` is matched with grep -F.
wait_for_port() {
  logfile=$1
  i=0
  while [ "$i" -lt 100 ]; do
    if grep -F 'serve: listening on 127.0.0.1:' "$logfile" >/dev/null 2>&1; then
      sed -n 's/.*listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$logfile" | head -1
      return 0
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      return 1
    fi
    i=$((i + 1))
    sleep 0.1
  done
  return 1
}

# The same readiness contract as `wait_for_port`, for a stub appview: it binds
# port 0 and names the port the kernel gave it, so no case has to guess a free
# one. `$1` is the log of its stdout, `$2` the pid to watch.
wait_for_stub_port() {
  logfile=$1
  pid=$2
  i=0
  while [ "$i" -lt 100 ]; do
    if grep -F 'appview-stub: listening on 127.0.0.1:' "$logfile" >/dev/null 2>&1
    then
      sed -n 's/.*listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$logfile" | head -1
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    i=$((i + 1))
    sleep 0.1
  done
  return 1
}

# The same readiness contract, for the stub relay: `$1` is the log of its
# stdout, `$2` the pid to watch.
wait_for_crawl_stub_port() {
  logfile=$1
  pid=$2
  i=0
  while [ "$i" -lt 100 ]; do
    if grep -F 'crawl-stub: listening on 127.0.0.1:' "$logfile" >/dev/null 2>&1
    then
      sed -n 's/.*listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$logfile" | head -1
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    i=$((i + 1))
    sleep 0.1
  done
  return 1
}

# How many calls a stub appview has logged. The confused-deputy case turns on
# this count NOT moving, so it is read the same way before and after.
stub_calls() {
  if [ -f "$1" ]; then
    grep -c '^call ' "$1" || true
  else
    echo 0
  fi
}

start_server() {
  extra=$1
  outfile=$2
  errfile=$3
  # The password is only present on the genesis (--init) run, which derives
  # the account's credential from it: a resumed run finds an existing
  # credential, and a password file beside one gets refused (F1, #2604)
  # rather than silently keeping the old password.
  if [ "$extra" = "--init" ]; then
    (enter_root "$BOOT" "$DATA" && exec "$WORK/pdsd" \
      --init --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
      --port 0) \
      >"$outfile" 2>"$errfile" &
  else
    (enter_root "$RUN" "$DATA" && exec "$WORK/pdsd" \
      --hostname "$HOSTNAME" --port 0) \
      >"$outfile" 2>"$errfile" &
  fi
  SERVER_PID=$!
}

client() {
  "$WORK/client" "$@"
}

# The event-stream driver. A separate binary rather than more subcommands on
# `client`: nothing it does is an HTTP request/response exchange, so it shares
# neither that driver's response reader nor its request builders.
subclient() {
  "$WORK/subclient" "$@"
}

# ── first instance: genesis, then cases 1-8 ─────────────────────────────────

start_server --init "$WORK/serve1.out" "$WORK/serve1.err"
PORT1=$(wait_for_port "$WORK/serve1.out") || {
  cat "$WORK/serve1.err" >&2
  fail 'server did not report readiness'
}
require_empty "$WORK/serve1.err" 'server startup'

# One session for every write case below. The three record-write procedures
# are gated at the composition seam (#2604), so a write that presents no token
# is refused 401 before its handler runs.
#
# The token comes from `com.atproto.server.createSession` — the real login,
# against the password bootstrapped above — and no longer from a token minted
# beside the server. That is not a stylistic change: the seam now requires the
# token's SESSION to be open as well as its signature to verify, so a token
# this gate minted for itself would be refused, and rightly.
LOGIN=$(client login "$PORT1" "$HANDLE" "$PASSWORD") \
  || fail 'could not log in with the bootstrapped password'
TOKEN=${LOGIN%% *}
REFRESH=${LOGIN##* }
[ -n "$TOKEN" ] || fail 'createSession issued an empty access token'
[ -n "$REFRESH" ] || fail 'createSession issued an empty refresh token'
[ "$TOKEN" != "$REFRESH" ] \
  || fail 'createSession issued the same string as both tokens'

# 1. a well-formed query gets a correct response
client query "$PORT1" "$DID" || fail 'case 1: well-formed query'

# 1b. GET /xrpc/_health with no Authorization header: 200, and a body
#    carrying this build's own version-string shape (S-health-route, #2965).
#    `_health` fails NSID syntax and is deliberately absent from the
#    endpoint registry (see pds/test/route_policy_test.mdk), so it is proven
#    here rather than by that registry-derived table.
client health "$PORT1" || fail 'case 1b: GET /xrpc/_health'

# 2. pipelined pair, both correct, in order
client pipeline "$PORT1" || fail 'case 2: pipelined pair'

# 3. keep-alive reuse
client keepalive "$PORT1" || fail 'case 3: keep-alive reuse'

# 3b. a fresh account, before any putPreferences call, answers getPreferences
#    with an empty list.
client get-preferences "$PORT1" "$TOKEN" empty \
  || fail 'case 3b: getPreferences on a fresh account'

# 4. chunked write procedure succeeds — this ALSO plants the record that
#    case 9 (restart-and-resume) reads back after the process boundary.
client chunked "$PORT1" "$TOKEN" "$DID" "$COLLECTION" "$RKEY" "$RECORD_TEXT" \
  || fail 'case 4: chunked write'

# 4b. a blob upload over the real socket, whose CID case 14 asks for back
#    from a FRESH process. This is what makes the blob half durable rather
#    than merely present: before this slice the transition moved nothing to
#    disk, because `persistTransition` looked only at the repository half.
BLOB_CID=$(client upload-blob "$PORT1" "$TOKEN" "$BLOB_MIME" "$BLOB_TEXT") \
  || fail 'case 4b: uploadBlob'
[ -n "$BLOB_CID" ] || fail 'case 4b: uploadBlob returned an empty CID'
client get-blob "$PORT1" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" \
  || fail 'case 4b: getBlob before the restart'

# 4b-html. a blob declared `text/html` (#2948) must not come back as a live
#    document: `getBlob` must refuse to serve it renderable under this
#    origin, and the server must keep answering the next request afterward.
HTML_BLOB_CID=$(
  client upload-blob "$PORT1" "$TOKEN" "$HTML_BLOB_MIME" "$HTML_BLOB_TEXT"
) || fail 'case 4b-html: uploadBlob of a text/html blob'
[ -n "$HTML_BLOB_CID" ] \
  || fail 'case 4b-html: uploadBlob returned an empty CID'
client get-blob-not-live "$PORT1" "$DID" "$HTML_BLOB_CID" \
  || fail 'case 4b-html: getBlob served a text/html blob as a live document'
client query "$PORT1" "$DID" \
  || fail 'case 4b-html: server stopped answering after the html blob fetch'

BLOB2_CID=$(client upload-blob "$PORT1" "$TOKEN" "$BLOB2_MIME" "$BLOB2_TEXT") \
  || fail 'case 4c: second uploadBlob'
[ -n "$BLOB2_CID" ] || fail 'case 4c: second uploadBlob returned an empty CID'
[ "$BLOB2_CID" != "$BLOB_CID" ] \
  || fail 'case 4c: the two blob fixtures content-addressed to one CID'

# 4d. a legitimately SLOW but progressing 5 MB upload still completes (#2815).
#    Case 7 (over-cap body) proves an over-cap body is REJECTED, which is a
#    different claim: this body is under every size cap, and it arrives over
#    several times the body phase's no-progress budget in pieces whose gaps each
#    stay inside it. So it fails against a body-phase bound that is a fixed
#    deadline rather than a progress budget, and it is what stops case 8c's
#    defense from being bought by narrowing what an upload is allowed to do.
#    The client grades the CID itself, against the bytes it meant to send, so a
#    body truncated at one of the gaps cannot pass by answering 200 to a shorter
#    blob. Costs real wall time: the gaps are the point.
client slow-upload "$PORT1" "$TOKEN" "$SLOW_MIME" \
  || fail 'case 4d: a slow but progressing upload did not complete'

# 4e. putPreferences replaces the whole app.bsky namespace's preference set,
#    and a $type-less item or one outside app.bsky is refused 400 rather than
#    written. The write's survival across the restart is case 9's job below.
client put-preferences-invalid "$PORT1" "$TOKEN" missing-type \
  || fail 'case 4e: putPreferences refuses an item with no $type'
client put-preferences-invalid "$PORT1" "$TOKEN" wrong-namespace \
  || fail 'case 4e: putPreferences refuses an item outside app.bsky'
client put-preferences "$PORT1" "$TOKEN" 200 \
  || fail 'case 4e: putPreferences with a well-formed app.bsky item'
client get-preferences "$PORT1" "$TOKEN" fixture \
  || fail 'case 4e: getPreferences reads back the item just written'

# 4f. the persist-failure 500 path (S-cors, #2938): `persistPreferences`
#    stages its write at "<data>/preferences.tmp" before renaming it onto the
#    real file, so putting a DIRECTORY at that exact path forces the write to
#    fail regardless of who this process runs as — root ignores permission
#    bits, which a chmod-based failure would not survive. This is the ONE
#    response `pds/shell/server.mdk`'s `persistFailureBytes` builds, which
#    bypasses `lib.server_core`'s `handle` entirely, so it is graded on the
#    allow-origin header rather than on the body.
#
#    Run against a DEDICATED server instance, not $PORT1: `persistFailureBytes`
#    logs the failure to stderr (`ePutStrLn`), which every other case in this
#    gate treats as a failure in its own right (`require_empty`) — this is the
#    one case that must SEE that line and grades it directly instead.
#    `$SERVER_PID` is saved and restored around it so the later `kill
#    "$SERVER_PID"` for $PORT1 still targets the right process.
MAIN_SERVER_PID="$SERVER_PID"
DATACORS="$WORK/data-cors/data"
mkdir -p "$DATACORS"
(enter_root "$BOOT" "$DATACORS" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/servecors.out" 2>"$WORK/servecors.err" &
SERVER_PID=$!
PORTCORS=$(wait_for_port "$WORK/servecors.out") || {
  cat "$WORK/servecors.err" >&2
  fail 'case 4f: dedicated CORS server did not report readiness'
}
require_empty "$WORK/servecors.err" 'case 4f startup'
CORSLOGIN=$(client login "$PORTCORS" "$HANDLE" "$PASSWORD") \
  || fail 'case 4f: could not log in to the dedicated CORS server'
CORSTOKEN=${CORSLOGIN%% *}
mkdir "$DATACORS/accounts/$DID/preferences.tmp"
client put-preferences-cors "$PORTCORS" "$CORSTOKEN" 500 \
  || fail 'case 4f: a persist failure did not answer 500 with the allow-origin header'
grep -F -q 'persist failed, state not advanced: EISDIR: ' "$WORK/servecors.err" \
  && grep -F -q 'preferences.tmp: Is a directory' "$WORK/servecors.err" \
  || fail 'case 4f: the persist failure was not logged as expected'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID="$MAIN_SERVER_PID"

# 5. every remaining route: the eight XRPC NSIDs no other case drives
#    (including listRepos/getRepoStatus, whose repo-bearing shape only exists
#    once case 4 has committed a write), plus /.well-known/did.json. With
#    cases 1, 4, and 9 that is all eleven NSIDs and both well-knowns proven
#    by this gate rather than by reading the registry.
client endpoints "$PORT1" "$TOKEN" "$DID" "$HANDLE" "$COLLECTION" "$RKEY" \
  || fail 'case 5: remaining endpoint coverage'

# 5b. the same write with NO token is refused 401 by the seam, over the real
#    socket — the in-process test proves the seam refuses, this proves the
#    running server does.
client unauthorized "$PORT1" "$DID" "$COLLECTION" "$RKEY" \
  || fail 'case 5b: unauthenticated write refused'

# 5c. the access token names its own account back.
client get-session "$PORT1" "$TOKEN" "$DID" || fail 'case 5c: getSession'

# 5d. a login with the wrong password is refused with atproto's own code, and
#    over the real socket. The in-process cells grade the refusal's shape;
#    this proves the running server produces it.
client login-refused "$PORT1" "$HANDLE" 'not the password' \
  || fail 'case 5d: wrong password refused'

# 5e. a record nested deeper than the DAG-CBOR codec can read back is refused
#    at WRITE time (#2947), and the collection is still readable afterwards.
#    Case 5's LISTRECORDS is the before-picture: until the encoder carried the
#    decoder's own 128-level bound, this write was COMMITTED with a 200 and
#    every later listRecords for the WHOLE collection — not merely getRecord
#    for this one key — answered 400 from then on. The second half of the case
#    is the one that proves the poisoning is gone rather than moved.
client deep-record "$PORT1" "$TOKEN" "$DID" "$COLLECTION" e2edeeprecord 129 \
  || fail 'case 5e: an over-deep record was accepted, or poisoned the collection'

# 11. the session lifecycle, end to end and over the socket: log in, write,
#    log out, and find the SAME access token refused afterwards. Its signature
#    is still good and its two-hour window is still open, so a server that
#    verified tokens statelessly would still accept it — this is the case that
#    tells a revocation apart from a promise of one.
LOGIN2=$(client login "$PORT1" "$HANDLE" "$PASSWORD") \
  || fail 'case 11: second login'
ACCESS2=${LOGIN2%% *}
REFRESH2=${LOGIN2##* }
client write "$PORT1" "$ACCESS2" "$DID" "$COLLECTION" 's-sessions-live-1' 200 \
  || fail 'case 11: write with a freshly issued access token'
client logout "$PORT1" "$REFRESH2" || fail 'case 11: deleteSession'
client write "$PORT1" "$ACCESS2" "$DID" "$COLLECTION" 's-sessions-live-2' 401 \
  || fail 'case 11: access token still accepted after deleteSession'

# 12. rotation, and a replay of what it consumed inside the grace window. A
#    client that refreshes twice in a burst presents one refresh token twice;
#    within two hours of the rotation the second presentation is answered with
#    a working pair of its own, and the pair the first one issued keeps
#    working beside it. A replay past the window revokes the family, which no
#    wall-clock gate can wait for: `pds/test/session_routes_test.mdk` places
#    requests at chosen instants and grades that half.
LOGIN3=$(client login "$PORT1" "$HANDLE" "$PASSWORD") \
  || fail 'case 12: third login'
REFRESH3=${LOGIN3##* }
ROTATED=$(client refresh "$PORT1" "$REFRESH3") || fail 'case 12: refreshSession'
ACCESS4=${ROTATED%% *}
REFRESH4=${ROTATED##* }
[ "$REFRESH4" != "$REFRESH3" ] \
  || fail 'case 12: refreshSession returned the token it was given'
REPLAYED=$(client refresh-grace-replay "$PORT1" "$REFRESH3" "$ACCESS4") \
  || fail 'case 12: a replay inside the grace window was not answered with a pair of its own'
ACCESS5=${REPLAYED%% *}
client write "$PORT1" "$ACCESS5" "$DID" "$COLLECTION" 's-sessions-live-grace' 200 \
  || fail 'case 12: write with the grace replay'"'"'s access token'
client write "$PORT1" "$ACCESS4" "$DID" "$COLLECTION" 's-sessions-live-3' 200 \
  || fail 'case 12: write with the rotated access token'
client logout "$PORT1" "$REFRESH4" || fail 'case 12: logout of the rotated session'

# 6. malformed request -> 400, error path not a hang or crash
client malformed "$PORT1" || fail 'case 6: malformed request'

# 7. over-cap body -> rejected (413), not truncated or hung
client overcap "$PORT1" || fail 'case 7: over-cap body'

# 7b. THE ACCESS LOG (#2964): one line per request, REFUSALS INCLUDED.
#
#    The refusal half is the load-bearing one and is asserted first. A log
#    that covers only requests the server answered is worse than no log at
#    all: the traffic an operator most needs to see is the traffic that was
#    turned away, and a count of instrumented call sites establishes nothing
#    about it.
#
#    Three refusals, because they leave the server by three different exits
#    and a funnel that covered two of them would look identical here to one
#    that covered all three: a routed 401 from the auth seam, a framed buffer
#    that no parse can rescue (case 6, logged with `-` for the method and
#    target it never supplied), and a buffer the FRAMER refused outright
#    (case 7's over-cap body), which leaves through `rejectBufferAt` and never
#    reaches the send funnel the other two share.
client unauthorized "$PORT1" "$DID" "$COLLECTION" 's-accesslog-refused' \
  || fail 'case 7b: unauthenticated write refused'
grep -Eq '^serve: access method=POST path=/xrpc/com\.atproto\.repo\.createRecord status=401 bytes=[0-9]+ ms=[0-9]+ client=direct$' \
  "$WORK/serve1.out" \
  || fail 'case 7b: a refused (401) request produced no access log line'
grep -Eq '^serve: access method=- path=- status=400 bytes=[0-9]+ ms=[0-9]+ client=direct$' \
  "$WORK/serve1.out" \
  || fail "case 7b: case 6's unparsable buffer produced no access log line"
grep -Eq '^serve: access method=- path=- status=413 bytes=[0-9]+ ms=[0-9]+ client=direct$' \
  "$WORK/serve1.out" \
  || fail "case 7b: case 7's over-cap body produced no access log line"

#    The served half: a request this case issues itself, answered 200.
client query "$PORT1" "$DID" || fail 'case 7b: served query'
grep -Eq '^serve: access method=GET path=/\.well-known/atproto-did status=200 bytes=[0-9]+ ms=[0-9]+ client=direct$' \
  "$WORK/serve1.out" \
  || fail 'case 7b: a served request produced no access log line'

#    And the query string that must NOT be in a line. Case 5's LISTRECORDS
#    sent `listRecords?repo=…&collection=…`; a query value is where a
#    credential rides when one rides in a target at all, so the line carries
#    the route and stops at the `?` — asserted for that route by name, and
#    then for every line in the log at once.
grep -Eq '^serve: access method=GET path=/xrpc/com\.atproto\.repo\.listRecords status=200 bytes=[0-9]+ ms=[0-9]+ client=direct$' \
  "$WORK/serve1.out" \
  || fail "case 7b: case 5's query-bearing route logged no stripped line"
if grep -F 'serve: access' "$WORK/serve1.out" | grep -Fq '?'; then
  fail 'case 7b: an access log line carries a query string'
fi

#    And nothing a request supplied in confidence reaches a line. Both secrets
#    below are live in this server's history by now: case 4 logged in with the
#    account password in a request body, and case 5b's token has been sent in
#    an Authorization header since.
for leaked in "$PASSWORD" "$TOKEN"; do
  if grep -F 'serve: access' "$WORK/serve1.out" | grep -Fq "$leaked"; then
    fail 'case 7b: an access log line carries a secret the request supplied'
  fi
done

#    Finally the startup lines, which say what this process was configured to
#    do and what it found in the event log — the two facts an operator reading
#    an incident cannot reconstruct from the request lines.
grep -Eq '^serve: config accounts=1 hostname=.* data=.* bind=127\.0\.0\.1 trusted-proxy=no appview=no relay=no$' \
  "$WORK/serve1.out" \
  || fail '7b: startup logged no configuration summary'
grep -Eq '^serve: event log recovery: (settled|promoted|discarded)$' \
  "$WORK/serve1.out" \
  || fail '7b: startup logged no event-log recovery outcome'
grep -Eq '^serve: blob usage: [0-9]+ of 268435456 bytes$' "$WORK/serve1.out" \
  || fail '7b: startup logged no blob usage against the server budget'
echo "BLOBUSAGE: PASS $(grep -E '^serve: blob usage: ' "$WORK/serve1.out")"
# Which session-token secret signs this run's tokens. A token verifies only
# under the secret that signed it, so a change of source logs every session
# out, and this line is the trace that change leaves.
grep -Fqx 'serve: session-token secret: secrets/token.hex' "$WORK/serve1.out" \
  || fail '7b: startup did not name secrets/token.hex as the session-token secret'

# 7c. A CREDENTIAL FOR THIS SERVER ITSELF, on a server with no appview. It holds
#    the account key all the same, so `getServiceAuth` for its own DID and the
#    one method that route takes (the official client's video upload) answers a
#    credential whose own bytes name that audience and method. A foreign
#    audience on the same server is refused 400, where it was once a 501.
OWN_DID_AUD="did:web:$HOSTNAME"
OWN_NSID='com.atproto.repo.uploadBlob'
OWN_OUT=$(client service-auth-own "$PORT1" "$TOKEN" "$OWN_DID_AUD%23atproto_pds" "$OWN_NSID") \
  || fail 'case 7c: getServiceAuth for the server'"'"'s own DID yielded no credential'
OWN_TOKEN=${OWN_OUT##*token=}
case "$OWN_TOKEN" in
  *.*.*) ;;
  *) fail 'case 7c: what came back is not a compact JWS' ;;
esac
OWN_PAYLOAD=$(printf %s "$OWN_TOKEN" | cut -d. -f2 | tr '_-' '/+')
while [ $((${#OWN_PAYLOAD} % 4)) -ne 0 ]; do OWN_PAYLOAD="$OWN_PAYLOAD="; done
OWN_CLAIMS=$(printf %s "$OWN_PAYLOAD" | base64 -d)
case "$OWN_CLAIMS" in
  *"\"aud\":\"$OWN_DID_AUD\""*) ;;
  *) fail "case 7c: the credential does not name the bare server DID: $OWN_CLAIMS" ;;
esac
case "$OWN_CLAIMS" in
  *"\"lxm\":\"$OWN_NSID\""*) ;;
  *) fail "case 7c: the credential does not name $OWN_NSID: $OWN_CLAIMS" ;;
esac
client cors-get 'own-did-foreign-audience' "$PORT1" "$TOKEN" \
  '/xrpc/com.atproto.server.getServiceAuth?aud=did:web:other.example&lxm=com.atproto.repo.uploadBlob' 400 \
  || fail 'case 7c: a foreign audience on a no-appview server was not refused 400'
if grep -F -q "$OWN_TOKEN" "$WORK/serve1.err" "$WORK/serve1.out"; then
  fail 'case 7c: the minted credential appears in the server'"'"'s own output'
fi

# 7d. THE OFFICIAL VIDEO SERVICE'S JOURNEY, end to end over the real socket. The
#    session holder mints a 30-minute credential for this server's own DID and
#    `com.atproto.repo.uploadBlob`; the video service presents ONLY that
#    credential to upload a 5,242,000-byte `video/mp4` (just under the 5 MiB
#    blob cap); the bytes come back identical from `getBlob`; the session token
#    then posts the record that embeds the blob; and the same credential is
#    refused on any other route.
VIDEO_BYTES=5242000
VIDEO_FILE="$WORK/video.mp4"
head -c "$VIDEO_BYTES" /dev/zero | tr '\0' 'x' > "$VIDEO_FILE"
[ "$(wc -c < "$VIDEO_FILE" | tr -d ' ')" = "$VIDEO_BYTES" ] \
  || fail 'case 7d: could not generate the video body'
VIDEO_EXP=$(( $(date +%s) + 1800 ))
VIDEO_OUT=$(client service-auth-own "$PORT1" "$TOKEN" "did:web:$HOSTNAME" "$OWN_NSID" "$VIDEO_EXP") \
  || fail "case 7d step 1: getServiceAuth(exp=now+1800) yielded no credential: $VIDEO_OUT"
VIDEO_SVC_TOKEN=${VIDEO_OUT##*token=}
case "$VIDEO_SVC_TOKEN" in
  *.*.*) ;;
  *) fail "case 7d step 1: what came back is not a compact JWS: $VIDEO_OUT" ;;
esac
VIDEO_UP=$(client upload-blob-file "$PORT1" "$VIDEO_SVC_TOKEN" video/mp4 "$VIDEO_FILE") \
  || fail "case 7d step 2: uploadBlob with the service credential: $VIDEO_UP"
VIDEO_CID=${VIDEO_UP##*cid=}
[ -n "$VIDEO_CID" ] || fail "case 7d step 2: no CID in: $VIDEO_UP"
client get-blob-file "$PORT1" "$DID" "$VIDEO_CID" video/mp4 "$VIDEO_FILE" \
  || fail 'case 7d step 3: getBlob did not return the uploaded bytes'
cmp -s "$VIDEO_FILE" "$VIDEO_FILE.got" \
  || fail 'case 7d step 3: getBlob bytes differ from the upload under cmp'
printf '%s' "{\"repo\":\"$DID\",\"collection\":\"app.bsky.feed.post\",\"record\":{\"\$type\":\"app.bsky.feed.post\",\"text\":\"video\",\"createdAt\":\"2026-09-02T00:00:00.000Z\",\"embed\":{\"\$type\":\"app.bsky.embed.video\",\"video\":{\"\$type\":\"blob\",\"ref\":{\"\$link\":\"$VIDEO_CID\"},\"mimeType\":\"video/mp4\",\"size\":$VIDEO_BYTES}}}}" \
  > "$WORK/video_post.json"
client post-json "$PORT1" "$TOKEN" /xrpc/com.atproto.repo.createRecord "$WORK/video_post.json" 200 '"uri"' \
  || fail 'case 7d step 4: the session token could not post the video record'
client post-json "$PORT1" "$VIDEO_SVC_TOKEN" /xrpc/com.atproto.repo.createRecord "$WORK/video_post.json" 401 InvalidToken \
  || fail 'case 7d step 5: the service credential was not refused 401 InvalidToken on createRecord'
if grep -F -q "$VIDEO_SVC_TOKEN" "$WORK/serve1.err" "$WORK/serve1.out"; then
  fail 'case 7d: the video service credential appears in the server'"'"'s own output'
fi
rm -f "$VIDEO_FILE" "$VIDEO_FILE.got"

# 8. a connection that says nothing at all is closed by the server rather
#    than held. It is closed on the HEADER budget, not on idleTimeout: a peer
#    that has sent no bytes has not terminated a header section, and that is
#    the shorter of the two budgets it is under. Costs real wall time.
client idle "$PORT1" || fail 'case 8: idle timeout'

# 8b. #2772: 300 connections, one identity, headers never terminated and
#    never a byte more — and an unrelated caller is still ANSWERED. The
#    budget below is what makes this a test rather than a tautology: it sits
#    above the header budget an un-framed connection now gets and well below
#    the read and request budgets it used to get, so a server that charges
#    the un-framed state to nobody cannot pass it. The un-framed sockets are
#    held open for the whole of the attempt, and released only when the
#    client exits.
client unframed-flood "$PORT1" 300 15 \
  || fail 'case 8b: an unrelated caller went unanswered under an un-framed flood'

# 8c. #2815: the same claim as 8b one phase further on. 300 connections that
#    TERMINATE their headers and declare a large Content-Length leave the
#    un-framed census entirely, so the census 8b exercises defends nothing
#    here; what frees their slots is bodyProgressTimeout (5 s), the body
#    phase's no-progress budget. An unrelated caller must still be ANSWERED.
#    The 12 s budget is the discriminator: above the body progress budget and
#    far below the requestTimeout (60 s) a declared-but-unsent body used to be
#    granted, so a server that bounds the body phase only by the whole
#    request's budget cannot pass it. Case 4d is the other half — the same
#    budget must not close a body that keeps arriving.
client body-stall-flood "$PORT1" 300 12 \
  || fail 'case 8c: an unrelated caller went unanswered under a stalled-body flood'

# 9g (first half). A session opened on this instance and deliberately left
#    open across the restart below. Every other login above has been logged
#    out or rotated away by now, so this is the one whose survival case 9g
#    can be about.
LOGIN_SURVIVE=$(client login "$PORT1" "$HANDLE" "$PASSWORD") \
  || fail 'case 9g: login before the restart'
SURVIVE_ACCESS=${LOGIN_SURVIVE%% *}
SURVIVE_REFRESH=${LOGIN_SURVIVE##* }

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve1.err" 'server (post-run)'

# ── second instance: same data dir, no --init, must resume prior state ───────

start_server "" "$WORK/serve2.out" "$WORK/serve2.err"
PORT2=$(wait_for_port "$WORK/serve2.out") || {
  cat "$WORK/serve2.err" >&2
  fail 'resumed server did not report readiness'
}
require_empty "$WORK/serve2.err" 'resumed server startup'

# 9. restart-and-resume: the record written before the restart is readable
#    from the fresh process over the same data directory.
client resume "$PORT2" "$DID" "$COLLECTION" "$RKEY" "$RECORD_TEXT" \
  || fail 'case 9: restart-and-resume'

# 9c-9f. the two sync VERIFICATION reads over a live socket, against the
#    repository this server actually holds. The CAR bytes are graded
#    byte-for-byte against the oracle's own answer key in
#    pds/test/repo_vectors_test.mdk; what these four cases add is that the routes
#    answer that way over the wire, under the media type a relay reads them
#    by, on a repository built by this gate's own writes rather than by a
#    fixture.
#
# 9c. a key the repository HOLDS: 200, a rooted CAR, the record block in it.
client sync-get-record "$PORT2" "$DID" "$COLLECTION" "$RKEY" "$RECORD_TEXT" \
  || fail 'case 9c: sync.getRecord did not serve the record it holds'

# 9d. a key it does NOT hold: still 200 and still a rooted CAR — a proof of
#    ABSENCE, not an error — and the present record must not be in it.
client sync-get-record-absent "$PORT2" "$DID" "$COLLECTION" \
  'e2egatefixture-absent' "$RECORD_TEXT" \
  || fail 'case 9d: sync.getRecord did not prove absence'

# 9e. one block the store holds: a CAR whose roots list is EMPTY, carrying
#    that block and nothing else.
client sync-get-blocks "$PORT2" "$DID" "$RECORD_TEXT" \
  || fail 'case 9e: sync.getBlocks did not serve a rootless CAR of the asked-for block'

# 9f. a set the store holds only part of: refused whole, naming BOTH absent
#    CIDs. The two absent ones are the blob CIDs — content-addressed, but
#    never blocks of the signed graph.
client sync-get-blocks-missing "$PORT2" "$DID" "$BLOB_CID" "$BLOB2_CID" \
  || fail 'case 9f: sync.getBlocks did not refuse a partly-missing set by name'

# 9b. the preference item written before the restart (case 4e) is read back
#    by the fresh process — the preferences half survives the process
#    boundary the same way the repository and blob halves do. This logs in
#    again rather than reusing case 9g's surviving token, so that 9b grades
#    the preferences half alone and fails for one reason only.
LOGIN9=$(client login "$PORT2" "$HANDLE" "$PASSWORD") \
  || fail 'case 9b: could not log in to the resumed server'
TOKEN9=${LOGIN9%% *}
[ -n "$TOKEN9" ] || fail 'case 9b: resumed server issued an empty access token'
client get-preferences "$PORT2" "$TOKEN9" fixture \
  || fail 'case 9b: getPreferences survived the restart'

# 9g. the session half survives the restart: a restart is not a logout. Both
#    tokens issued before it are still good on the fresh process — the access
#    token authenticates a write, and the refresh token still rotates. An
#    unpersisted session set refuses both, and refuses the refresh token
#    especially, which leaves a client nothing to recover with short of the
#    password.
client write "$PORT2" "$SURVIVE_ACCESS" "$DID" "$COLLECTION" 's-survives-restart' 200 \
  || fail 'case 9g: access token issued before the restart was refused after it'
SURVIVE_ROTATED=$(client refresh "$PORT2" "$SURVIVE_REFRESH") \
  || fail 'case 9g: refresh token issued before the restart was refused after it'
SURVIVE_ACCESS2=${SURVIVE_ROTATED%% *}
[ -n "$SURVIVE_ACCESS2" ] \
  || fail 'case 9g: rotation across the restart issued an empty access token'
client write "$PORT2" "$SURVIVE_ACCESS2" "$DID" "$COLLECTION" 's-survives-restart-2' 200 \
  || fail 'case 9g: the token rotated after the restart was refused'

# 14. the blob written before the restart is served, byte for byte and under
#    its DECLARED media type, by the fresh process over the same data dir.
client get-blob "$PORT2" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" \
  || fail 'case 14: blob did not survive the restart'
client get-blob "$PORT2" "$DID" "$BLOB2_CID" "$BLOB2_MIME" "$BLOB2_TEXT" \
  || fail 'case 14: second blob did not survive the restart'

# The blob is on disk beside the repository's blocks, not inside them: a blob
# is not part of the signed block graph and must never reach `repoFromBlocks`.
[ -d "$DATA/accounts/$DID/blobs" ] || fail 'case 14: no blobs directory beneath data/'

# 33a. the ONLINE half of the backup/restore rehearsal (#2613), taken while this
#    server is still up: the repository serialized through the server's own
#    request path, which IS the path every write is serialized against. The
#    digest recorded here is what the restored copy below has to reproduce.
ORIGINAL_REPO=$(client repo-digest "$PORT2" "$DID") \
  || fail 'case 33: sync.getRepo against the original server'
[ -n "$ORIGINAL_REPO" ] \
  || fail 'case 33: the original server exported an empty getRepo digest'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve2.err" 'resumed server (post-run)'

# ── residue on disk: a damaged blob is skipped, never a refused startup ────
# Cases 15-18 each start a server over a COPY of the resumed data directory
# with one kind of residue introduced by hand. The claim in all four is the
# same: the server starts, the damaged blob is absent rather than
# half-recovered, and the OTHER blob in the same directory is served intact.

# The first fixture's MIME sidecar on disk, found by its declared type (the
# two fixtures declare different ones) rather than by its CID-hex file name.
blob1_sidecar() {
  grep -l -F -x "$BLOB_MIME" "$1/accounts/$DID"/blobs/*/*.mime 2>/dev/null | head -1
}

# start_resume_with <data> <working dir> <out> <err>: a resumed run (no
# --init) over that data directory, on the secrets under that working
# directory. Case 33 runs one on RESTORED copies of the data and both secrets,
# so neither secret can be the original by default.
start_resume_with() {
  (enter_root "$2" "$1" && exec "$WORK/pdsd" \
    --hostname "$HOSTNAME" \
    --port 0) \
    >"$3" 2>"$4" &
  SERVER_PID=$!
}

start_resume_at() {
  start_resume_with "$1" "$RUN" "$2" "$3"
}

# residue_case <label> <data dir> <served|skipped>: start over that directory,
# grade the first blob as still served or as skipped, and require the second
# blob to be served either way.
residue_case() {
  label=$1
  data=$2
  first=$3
  start_resume_at "$data" "$WORK/$label.out" "$WORK/$label.err"
  rport=$(wait_for_port "$WORK/$label.out") || {
    cat "$WORK/$label.err" >&2
    fail "$label: server did not start over a data directory holding residue"
  }
  require_empty "$WORK/$label.err" "$label startup"
  if [ "$first" = served ]; then
    client get-blob "$rport" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" \
      || fail "$label: the intact first blob was not served"
  else
    client get-blob-missing "$rport" "$DID" "$BLOB_CID" \
      || fail "$label: the damaged first blob was not skipped"
  fi
  client get-blob "$rport" "$DID" "$BLOB2_CID" "$BLOB2_MIME" "$BLOB2_TEXT" \
    || fail "$label: the undamaged second blob was not served"
  # Serving the requests above needs a live process, but say so explicitly:
  # the panic this guards against (an unvalidated sidecar reaching a response
  # header) kills the process rather than answering an error.
  kill -0 "$SERVER_PID" 2>/dev/null \
    || fail "$label: the server died while answering (a panic, not a refusal)"
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
  require_empty "$WORK/$label.err" "$label (post-run)"
  echo "$label: started over residue, damaged blob $first, other blob intact"
}

# 15. a stray NON-DIRECTORY entry directly under `<data>/blobs` — an editor
#    swapfile, a `.DS_Store` — is residue outside this module's business, not
#    an unreadable shard directory that must kill the startup (#2572).
DATA15="$WORK/data15/data"
mkdir -p "$(dirname "$DATA15")"
cp -R "$DATA" "$DATA15"
touch "$DATA15/accounts/$DID/blobs/.DS_Store"
residue_case case15 "$DATA15" served

# 16. the REVERSE torn write: a blob's bytes were promoted and its sidecar was
#    not, so the declared type the bytes need is gone. That one blob is
#    skipped; it does not brick every restart from then on.
DATA16="$WORK/data16/data"
mkdir -p "$(dirname "$DATA16")"
cp -R "$DATA" "$DATA16"
SIDECAR16=$(blob1_sidecar "$DATA16")
[ -n "$SIDECAR16" ] || fail 'case 16: could not find the first blob sidecar'
rm "$SIDECAR16"
residue_case case16 "$DATA16" skipped

# 17. a sidecar whose text is not a MIME type at all — a raw control byte,
#    which `makeHeader` refuses and which must never reach the `Store` to be
#    refused there. Reachable only by tampering with the disk directly; the
#    upload path admits no such value.
DATA17="$WORK/data17/data"
mkdir -p "$(dirname "$DATA17")"
cp -R "$DATA" "$DATA17"
SIDECAR17=$(blob1_sidecar "$DATA17")
[ -n "$SIDECAR17" ] || fail 'case 17: could not find the first blob sidecar'
printf 'text/pl\001ain' > "$SIDECAR17"
residue_case case17 "$DATA17" skipped

# 18. the FORWARD torn write, unchanged by any of the above: a sidecar with no
#    bytes file names no blob, so it is skipped exactly as it always was.
DATA18="$WORK/data18/data"
mkdir -p "$(dirname "$DATA18")"
cp -R "$DATA" "$DATA18"
SIDECAR18=$(blob1_sidecar "$DATA18")
[ -n "$SIDECAR18" ] || fail 'case 18: could not find the first blob sidecar'
rm "${SIDECAR18%.mime}"
residue_case case18 "$DATA18" skipped

# 15b. the blocks-half mirror of case 15: a stray NON-DIRECTORY entry directly
#    under `<data>/blocks` — an editor swapfile, a `.DS_Store` — is residue
#    outside `blockfile.mdk`'s business too, not an unreadable shard directory
#    that must brick the startup (#2572 part 2, #3052). Unlike the blob half,
#    nothing here is damaged, so the check is that the repository the blocks
#    back and the blobs beside it are both still served intact.
DATA15B="$WORK/data15b/data"
mkdir -p "$(dirname "$DATA15B")"
cp -R "$DATA" "$DATA15B"
touch "$DATA15B/accounts/$DID/blocks/.DS_Store"
start_resume_at "$DATA15B" "$WORK/case15b.out" "$WORK/case15b.err"
PORT15B=$(wait_for_port "$WORK/case15b.out") || {
  cat "$WORK/case15b.err" >&2
  fail 'case 15b: server did not start over a blocks directory holding residue'
}
require_empty "$WORK/case15b.err" 'case 15b startup'
client sync-get-record "$PORT15B" "$DID" "$COLLECTION" "$RKEY" "$RECORD_TEXT" \
  || fail 'case 15b: repository record did not survive stray blocks/ residue'
client get-blob "$PORT15B" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" \
  || fail 'case 15b: blob did not survive stray blocks/ residue'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/case15b.err" 'case 15b (post-run)'
echo 'case 15b: started over stray blocks/ residue, repository and blob intact'

# ── a RESTORED data dir: the backup/restore rehearsal (#2613) ────────────
# 33. A backup is taken, a SEPARATE data directory is restored from it, and a
#    server is started on the restored copy. What that server exports from
#    `com.atproto.sync.getRepo` must byte-match what the original exported
#    (33a, captured above while the original was still running), both blobs
#    must come back under their declared types, and the restored copy must be
#    a LIVE server rather than a readable museum piece.
#
#    The copy is taken with the process DOWN, which is the procedure
#    `docs/ops/PDS-DEPLOY.md` § "Backup and restore" documents and the answer
#    this tree gives to the torn-copy question: `applyRequest`'s write
#    serialization is a single `liftIO` in a cooperatively scheduled process,
#    not a lock an external `cp` can take.
BACKUP="$WORK/backup"
mkdir -p "$BACKUP"
cp -R "$DATA" "$BACKUP/data"
cp "$RUN/secrets/accounts/$DID/key.hex" "$BACKUP/key.hex"
cp "$RUN/secrets/token.hex" "$BACKUP/token.hex"

# The restore is a THIRD location, not the backup read in place: restoring over
# the backup would leave the rehearsal with nothing to fall back to, and it is
# the restored copy's own files this case grades.
RESTORED="$WORK/restored/data"
RESTORED_ROOT="$WORK/restored-root"
RESTORED_KEY="$RESTORED_ROOT/secrets/accounts/$DID/key.hex"
RESTORED_TOKEN="$RESTORED_ROOT/secrets/token.hex"
mkdir -p "$(dirname "$RESTORED")"
cp -R "$BACKUP/data" "$RESTORED"
mkdir -p "$RESTORED_ROOT/secrets/accounts/$DID"
cp "$BACKUP/key.hex" "$RESTORED_KEY"
cp "$BACKUP/token.hex" "$RESTORED_TOKEN"
# A restore has to reproduce the MODES as well as the bytes: `pds serve` refuses
# a hex secret file any other account can read, so a restore that widened one
# does not start at all. `cp -R` is not `cp -a`; the procedure in the ops doc
# preserves modes, and this re-asserts them rather than assuming the copy did.
chmod 600 "$RESTORED_KEY" "$RESTORED_TOKEN"
if [ -f "$RESTORED/accounts/$DID/credential" ]; then
  chmod 600 "$RESTORED/accounts/$DID/credential"
fi
if [ -f "$RESTORED/session-secret" ]; then
  chmod 600 "$RESTORED/session-secret"
fi

# The original directory must come out of this untouched — the restored server
# is a second server over its own files, not a second handle on these.
ORIGINAL_HEAD=$(cksum "$DATA/accounts/$DID/head")

start_resume_with "$RESTORED" "$RESTORED_ROOT" \
  "$WORK/serve33.out" "$WORK/serve33.err"
PORT33=$(wait_for_port "$WORK/serve33.out") || {
  cat "$WORK/serve33.err" >&2
  fail 'case 33: the restored server did not report readiness'
}
require_empty "$WORK/serve33.err" 'case 33 restored server startup'

RESTORED_REPO=$(client repo-digest "$PORT33" "$DID") \
  || fail 'case 33: sync.getRepo against the restored server'
[ "$RESTORED_REPO" = "$ORIGINAL_REPO" ] \
  || fail "case 33: the restored server's getRepo export is '$RESTORED_REPO', the original's was '$ORIGINAL_REPO'"

# Blobs are not in the CAR — they live beside the block graph — so the export
# match above says nothing about them. Both, byte for byte, under their
# DECLARED types, from the restored copy.
client get-blob "$PORT33" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" \
  || fail 'case 33: the first blob did not survive the restore'
client get-blob "$PORT33" "$DID" "$BLOB2_CID" "$BLOB2_MIME" "$BLOB2_TEXT" \
  || fail 'case 33: the second blob did not survive the restore'

# The restored copy is a working server, not just a readable one: the account
# password still logs in (the credential was part of the backup) and a new
# signed commit is accepted on the restored signing key. That write also makes
# the digest comparison above non-vacuous — the export is a function of the
# repository's contents, so it MUST move when a record is added.
RESTORED_LOGIN=$(client login "$PORT33" "$HANDLE" "$PASSWORD") \
  || fail 'case 33: the account password does not log in against the restored copy'
RESTORED_ACCESS=${RESTORED_LOGIN%% *}
client write "$PORT33" "$RESTORED_ACCESS" "$DID" "$COLLECTION" 'restored-1' 200 \
  || fail 'case 33: the restored copy refused a new write'
AFTER_WRITE_REPO=$(client repo-digest "$PORT33" "$DID") \
  || fail 'case 33: sync.getRepo after the write to the restored copy'
[ "$AFTER_WRITE_REPO" != "$RESTORED_REPO" ] \
  || fail 'case 33: a new record did not change the export digest (the match above proves nothing)'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve33.err" 'case 33 restored server (post-run)'

[ "$(cksum "$DATA/accounts/$DID/head")" = "$ORIGINAL_HEAD" ] \
  || fail 'case 33: the restored server wrote into the ORIGINAL data directory'
echo "case 33: restored from backup, getRepo export byte-identical ($RESTORED_REPO), both blobs intact, restored copy writable"

# ── third, independent data dir: --init overwrite refusal (#2481) ────────

# 10. `--init` against a directory that already holds a repository must
#    refuse rather than silently overwriting `head` — even when the second
#    `--init` is given a different (but still valid) signing key, the exact
#    misconfiguration #2481 showed used to be discriminated by whether
#    `loadRepo` happened to succeed rather than by whether a head file
#    exists. A second genesis under the wrong key must exit nonzero AND
#    leave the first genesis's `head` file byte-identical.
DATA10="$WORK/data10/data"
mkdir -p "$DATA10"
KEY10A_HEX='c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721'
# A different, still-valid (64-hex-digit) secp256k1 scalar than KEY10A_HEX.
KEY10B_HEX='29988895eae3bb77b1ec1be453a7168eba4422c3897bc846a168a1495a67fa99'
printf '%s\n' "$KEY10A_HEX" > "$WORK/key10a.hex"
printf '%s\n' "$KEY10B_HEX" > "$WORK/key10b.hex"
chmod 600 "$WORK/key10a.hex" "$WORK/key10b.hex"
# No `secrets/token.hex` in either: case 13 below is about the session secret
# the server generates when none is supplied.
secrets_root "$WORK/root10a" "$WORK/key10a.hex" - "$WORK/password"
secrets_root "$WORK/root10b" "$WORK/key10b.hex" - "$WORK/password"

(enter_root "$WORK/root10a" "$DATA10" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/serve10a.out" 2>"$WORK/serve10a.err" &
SERVER_PID=$!
PORT10A=$(wait_for_port "$WORK/serve10a.out") || {
  cat "$WORK/serve10a.err" >&2
  fail 'case 10: genesis server did not report readiness'
}
require_empty "$WORK/serve10a.err" 'case 10 genesis startup'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# 13. first-run bootstrap, observed on the one server this gate starts with
#    no secrets/token.hex: it generates its own session secret and keeps it in
#    the data directory, alongside the credential it derived from the password
#    file. BOTH are owner-only, 0600 — that is the property, not the mere
#    existence of the files, and the umask this gate happens to run under must
#    not be able to widen either of them.
[ -f "$DATA10/session-secret" ] \
  || fail 'case 13: first run did not generate a session secret'
[ -f "$DATA10/accounts/$DID/credential" ] \
  || fail 'case 13: first run did not store an account credential'
require_owner_only "$DATA10/session-secret" 'case 13: generated session secret'
require_owner_only "$DATA10/accounts/$DID/credential" 'case 13: stored credential'
grep -Fqx 'serve: session-token secret: data/session-secret (generated by this run)' \
  "$WORK/serve10a.out" \
  || fail 'case 13: startup did not name the generated data/session-secret'
GENERATED_SECRET=$(cat "$DATA10/session-secret")
if grep -F "$GENERATED_SECRET" "$WORK/serve10a.err" >/dev/null 2>&1; then
  fail 'case 13: the generated secret reached the server output'
fi
if grep -F "$PASSWORD" "$WORK/serve10a.err" "$WORK/serve10a.out" >/dev/null 2>&1
then
  fail 'case 13: the account password reached the server output'
fi
# The generated secret is 32 bytes as hex, and it is not the fixed one this
# gate hands the other server: a "generated" secret that was a constant would
# pass every other check here.
[ ${#GENERATED_SECRET} -eq 64 ] \
  || fail 'case 13: the generated session secret is not 32 bytes of hex'
[ "$GENERATED_SECRET" != "$TOKEN_SECRET_HEX" ] \
  || fail 'case 13: the generated session secret is a hardcoded constant'

[ -f "$DATA10/accounts/$DID/head" ] || fail 'case 10: genesis did not persist a head file'
HEAD_BEFORE=$(cksum "$DATA10/accounts/$DID/head")

# A pre-fix binary does not error out here at all: it silently treats the
# unreadable-under-this-key head as "no repo yet" and starts a second,
# real server. A plain synchronous invocation would then hang forever
# rather than fail, so this bounds the wait the same way wait_for_port
# does — refusing (fast exit) is the only outcome that must happen within
# it, not "eventually exits or listens".
(enter_root "$WORK/root10b" "$DATA10" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/serve10b.out" 2>"$WORK/serve10b.err" &
SERVER_PID=$!
i=0
while [ "$i" -lt 100 ]; do
  kill -0 "$SERVER_PID" 2>/dev/null || break
  i=$((i + 1))
  sleep 0.1
done
if kill -0 "$SERVER_PID" 2>/dev/null; then
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
  fail 'case 10: second --init with a different key did not exit (still running — likely bound and serving)'
fi
RC10B=0
wait "$SERVER_PID" 2>/dev/null || RC10B=$?
SERVER_PID=""
[ "$RC10B" -ne 0 ] || fail 'case 10: second --init with a different key exited 0'

HEAD_AFTER=$(cksum "$DATA10/accounts/$DID/head")
[ "$HEAD_BEFORE" = "$HEAD_AFTER" ] \
  || fail 'case 10: second --init with a different key modified the existing head file'

# ── fifth and sixth data dirs: secrets at rest (#2611, #2659 item 4) ─────

# run_until_exit <secrets dir> <data dir> <out> <err> <flags...>: runs pdsd to
# completion (it must NOT bind) over that data directory, on those secrets
# (`enter_root`), with the flags given, and stores the exit code in RC. A
# refusal that instead started serving would hang a plain synchronous run, so
# this bounds the wait the way case 10 does.
run_until_exit() {
  rundir=$1
  datadir=$2
  outfile=$3
  errfile=$4
  shift 4
  (enter_root "$rundir" "$datadir" && exec "$WORK/pdsd" "$@") \
    >"$outfile" 2>"$errfile" &
  SERVER_PID=$!
  i=0
  while [ "$i" -lt 100 ]; do
    kill -0 "$SERVER_PID" 2>/dev/null || break
    i=$((i + 1))
    sleep 0.1
  done
  if kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
    fail 'a run that had to refuse is still running — it bound and is serving'
  fi
  RC=0
  wait "$SERVER_PID" 2>/dev/null || RC=$?
  SERVER_PID=""
}

# 25. a signing key any other account on the box can read is refused
#    BEFORE the listener binds. The exit status alone would also be produced
#    by a malformed DID or an unreadable file, so this asserts the refusal's
#    own identity — its message — and that the readiness line never appeared.
DATA25="$WORK/data25/data"
mkdir -p "$DATA25"
cp "$WORK/key.hex" "$WORK/key25.hex"
chmod 644 "$WORK/key25.hex"
secrets_root "$WORK/root25" "$WORK/key25.hex" - "$WORK/password"
run_until_exit "$WORK/root25" "$DATA25" "$WORK/serve25.out" "$WORK/serve25.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init
[ "$RC" -ne 0 ] || fail 'case 25: a 0644 signing key was accepted'
grep -F "signing key secrets/accounts/$DID/key.hex is mode 0644, readable by accounts other than its owner" \
  "$WORK/serve25.err" >/dev/null \
  || fail 'case 25: the refusal did not name the mode and the path'
if grep -F 'serve: listening on' "$WORK/serve25.out" >/dev/null 2>&1; then
  fail 'case 25: the listener bound before the key was graded'
fi
if grep -F "$SECRET_HEX" "$WORK/serve25.err" >/dev/null 2>&1; then
  fail 'case 25: the refusal printed the signing key itself'
fi

# 25a. a password file any other account on the box can read is refused
#    BEFORE the listener binds, the same way case 25's signing key is.
DATA25A="$WORK/data25a/data"
mkdir -p "$DATA25A"
cp "$WORK/password" "$WORK/password25a"
chmod 644 "$WORK/password25a"
secrets_root "$WORK/root25a" "$WORK/key.hex" - "$WORK/password25a"
run_until_exit "$WORK/root25a" "$DATA25A" "$WORK/serve25a.out" "$WORK/serve25a.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init
[ "$RC" -ne 0 ] || fail 'case 25a: a 0644 password file was accepted'
grep -F "password file secrets/accounts/$DID/password is mode 0644, readable by accounts other than its owner" \
  "$WORK/serve25a.err" >/dev/null \
  || fail 'case 25a: the refusal did not name the mode and the path'
if grep -F 'serve: listening on' "$WORK/serve25a.out" >/dev/null 2>&1; then
  fail 'case 25a: the listener bound before the password file was graded'
fi
[ ! -e "$DATA25A/accounts/$DID/credential" ] \
  || fail 'case 25a: a refused password file still produced a credential'

# 25b. an account credential any other account on the box can read is
#    refused BEFORE the listener binds, on a RESUME (no password file): first
#    bootstrap a real credential, then widen its mode and start again.
DATA25B="$WORK/data25b/data"
mkdir -p "$DATA25B"
secrets_root "$WORK/root25b-boot" "$WORK/key.hex" - "$WORK/password"
secrets_root "$WORK/root25b" "$WORK/key.hex" - -
(enter_root "$WORK/root25b-boot" "$DATA25B" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  > "$WORK/serve25b_bootstrap.out" 2> "$WORK/serve25b_bootstrap.err" &
SERVER_PID=$!
wait_for_port "$WORK/serve25b_bootstrap.out" >/dev/null \
  || fail 'case 25b: the bootstrap server did not report readiness'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
chmod 644 "$DATA25B/accounts/$DID/credential"
run_until_exit "$WORK/root25b" "$DATA25B" "$WORK/serve25b.out" "$WORK/serve25b.err" \
  --hostname "$HOSTNAME" \
  --port 0
[ "$RC" -ne 0 ] || fail 'case 25b: a 0644 credential file was accepted'
grep -F "credential data/accounts/$DID/credential is mode 0644, readable by accounts other than its owner" \
  "$WORK/serve25b.err" >/dev/null \
  || fail 'case 25b: the refusal did not name the mode and the path'
if grep -F 'serve: listening on' "$WORK/serve25b.out" >/dev/null 2>&1; then
  fail 'case 25b: the listener bound before the credential file was graded'
fi

# 25d. a password file left beside an existing credential is refused
#    BEFORE the listener binds, and the credential is left as it was. This is
#    the state a box deployed before the password had to be deleted is in, so
#    the refusal must say what to do. Case 25b's credential, back at 0600, so
#    the leftover password is the only thing wrong.
chmod 600 "$DATA25B/accounts/$DID/credential"
CREDENTIAL_BEFORE=$(cksum < "$DATA25B/accounts/$DID/credential")
run_until_exit "$WORK/root25b-boot" "$DATA25B" "$WORK/serve25d.out" "$WORK/serve25d.err" \
  --hostname "$HOSTNAME" \
  --port 0
[ "$RC" -ne 0 ] || fail 'case 25d: a password file beside a credential was accepted'
grep -F "data/accounts/$DID/credential already exists and secrets/accounts/$DID/password is still present" \
  "$WORK/serve25d.err" >/dev/null \
  || fail 'case 25d: the refusal did not name the leftover password file'
grep -F "delete secrets/accounts/$DID/password" "$WORK/serve25d.err" >/dev/null \
  || fail 'case 25d: the refusal did not name the remedy'
if grep -F 'serve: listening on' "$WORK/serve25d.out" >/dev/null 2>&1; then
  fail 'case 25d: the listener bound with a password file beside a credential'
fi
[ "$(cksum < "$DATA25B/accounts/$DID/credential")" = "$CREDENTIAL_BEFORE" ] \
  || fail 'case 25d: the refused run changed the credential'

# 25c. a --did did:web that names this server's own --hostname in different
#    case is refused BEFORE the listener binds (#3091): `wellKnownDidJson`'s
#    fallback arm would otherwise keep serving the SERVER document forever,
#    with no signing key and no `alsoKnownAs`, which no relay or appview can
#    use to verify this account.
DATA25C="$WORK/data25c/data"
mkdir -p "$DATA25C"
run_until_exit "$BOOT" "$DATA25C" "$WORK/serve25c.out" "$WORK/serve25c.err" \
  --did "did:web:$HOSTNAME" --handle "$HANDLE" --hostname "PDS.Test" \
  --port 0 --init
[ "$RC" -ne 0 ] || fail 'case 25c: a case-mismatched did:web was accepted'
grep -F -e "did:web:$HOSTNAME and --hostname PDS.Test name the same did:web host in different case" \
  "$WORK/serve25c.err" >/dev/null \
  || fail 'case 25c: the refusal did not name the mismatch'
grep -F -e "e.g. --did did:web:PDS.Test" "$WORK/serve25c.err" >/dev/null \
  || fail 'case 25c: the refusal did not name the remedy'
if grep -F 'serve: listening on' "$WORK/serve25c.out" >/dev/null 2>&1; then
  fail 'case 25c: the listener bound before the did:web hostname case was graded'
fi

# 26. a configuration rejected for a bad SUPPLIED secret leaves no GENERATED
#    one on disk (#2659 item 4). The password file is empty, so the run is
#    refused; before the fix the session secret had already been generated and
#    written by then, and the next run would have adopted a secret nobody
#    asked for from a directory the operator believes is unconfigured.
DATA26="$WORK/data26/data"
mkdir -p "$DATA26"
: > "$WORK/password26"
chmod 600 "$WORK/password26"
secrets_root "$WORK/root26" "$WORK/key.hex" - "$WORK/password26"
run_until_exit "$WORK/root26" "$DATA26" "$WORK/serve26.out" "$WORK/serve26.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init
[ "$RC" -ne 0 ] || fail 'case 26: an empty password file was accepted'
[ ! -e "$DATA26/session-secret" ] \
  || fail 'case 26: a failed configuration left a generated session secret behind'
[ ! -e "$DATA26/accounts/$DID/credential" ] \
  || fail 'case 26: a failed configuration left a credential behind'

# 27. a secrets/token.hex with no entropy in it is refused before the bind.
#    Thirty-two zero bytes is a well-formed 32-byte hex secret at mode 0600,
#    so every check that came before this one passes it; what refuses it is
#    that every session token the server issued would be forgeable from a
#    public constant. The exit status alone is also what a malformed DID
#    produces, so this asserts the refusal's own message.
DATA27="$WORK/data27/data"
mkdir -p "$DATA27"
ZERO_SECRET_HEX='0000000000000000000000000000000000000000000000000000000000000000'
printf '%s\n' "$ZERO_SECRET_HEX" > "$WORK/token27.hex"
chmod 600 "$WORK/token27.hex"
secrets_root "$WORK/root27" "$WORK/key.hex" "$WORK/token27.hex" "$WORK/password"
run_until_exit "$WORK/root27" "$DATA27" "$WORK/serve27.out" "$WORK/serve27.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init
[ "$RC" -ne 0 ] || fail 'case 27: a 32-zero-byte session-token secret was accepted'
grep -F "session-token secret secrets/token.hex is a constant or near-constant value" \
  "$WORK/serve27.err" >/dev/null \
  || fail 'case 27: the refusal did not name the constant session-token secret'
if grep -F 'serve: listening on' "$WORK/serve27.out" >/dev/null 2>&1; then
  fail 'case 27: the listener bound before the session-token secret was graded'
fi
[ ! -e "$DATA27/session-secret" ] \
  || fail 'case 27: the refused run left a generated session secret behind'

# 27b. the flags that used to name the secret files and the data directory are
#    gone: the secrets and `data/` live at fixed paths under the working
#    directory, so an old invocation that still passes one is refused by the
#    argument parser before anything is read, rather than having its path
#    silently ignored.
DATA27B="$WORK/data27b/data"
mkdir -p "$DATA27B"
for OLDFLAG in --key --token-secret --password-file --data; do
  run_until_exit "$BOOT" "$DATA27B" "$WORK/serve27b.out" "$WORK/serve27b.err" \
    --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
    "$OLDFLAG" "$BOOT/secrets/key.hex" --port 0 --init
  [ "$RC" -ne 0 ] || fail "case 27b: an invocation passing $OLDFLAG was accepted"
  grep -F -e "unrecognized flag '$OLDFLAG'" "$WORK/serve27b.err" >/dev/null \
    || fail "case 27b: $OLDFLAG was not refused as an unknown flag"
  if grep -F 'serve: listening on' "$WORK/serve27b.out" >/dev/null 2>&1; then
    fail "case 27b: the listener bound despite $OLDFLAG"
  fi
  [ ! -e "$DATA27B/accounts/$DID/head" ] \
    || fail "case 27b: a run refused for $OLDFLAG still created a repository"
done

# ── the layout: what a start refuses, writing nothing ───────────────────────

# tree_digest <dir>: every path under <dir>, its mode, and each file's
# checksum, sorted: equal before and after a run exactly when the run left
# every byte under <dir> as it found it.
tree_digest() {
  (cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r entry; do
    if [ -f "$entry" ]; then
      printf '%s %s %s\n' "$entry" "$(file_mode "$entry")" "$(cksum < "$entry")"
    else
      printf '%s %s\n' "$entry" "$(file_mode "$entry")"
    fi
  done)
}

# refused_unchanged <label> <secrets dir> <data dir> <needle> <flags...>: a
# start over <data dir> must exit nonzero without binding, name <needle> on
# stderr, and leave the directory byte-identical (no lock generation either).
refused_unchanged() {
  label=$1
  rsecrets=$2
  rdata=$3
  needle=$4
  shift 4
  before=$(tree_digest "$rdata")
  run_until_exit "$rsecrets" "$rdata" "$WORK/$label.out" "$WORK/$label.err" "$@"
  [ "$RC" -ne 0 ] || fail "$label: the start was accepted"
  grep -F -e "$needle" "$WORK/$label.err" >/dev/null \
    || fail "$label: the refusal does not say $needle: $(cat "$WORK/$label.err")"
  if grep -F 'serve: listening on' "$WORK/$label.out" >/dev/null 2>&1; then
    fail "$label: the listener bound"
  fi
  [ "$(tree_digest "$rdata")" = "$before" ] \
    || fail "$label: the refused start changed $rdata"
}

# (D-a, D-b, D-f and D-l below are decisions listed in
# docs/design/ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md.)
# 10b. --did and --handle without --init are refused over the layout-2
#    directory case 10 created (D-a): the server hosts what data/accounts/
#    lists, and the refusal names where accounts live and the upgrade.
refused_unchanged case10b "$WORK/root10a" "$DATA10" \
  'are taken only with --init' \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0
grep -F 'data/accounts/<did>/' "$WORK/case10b.err" >/dev/null \
  || fail 'case 10b: the refusal does not name the account directory'
grep -F 'Upgrading to account directories' "$WORK/case10b.err" >/dev/null \
  || fail 'case 10b: the refusal does not name the upgrade'

# 10b'. `--init` over a fresh directory, naming a did:web DID whose document no
#    request can reach, is refused as `account add` refuses it, and the
#    directory is left as it was found.
DATA10G="$WORK/data10g/data"
mkdir -p "$DATA10G"
for UNSERVED in 'did:web:Carol.test' 'did:web:carol.test.' 'did:web:carol.test:u:dan' 'did:web:localhost%3A8443'; do
  refused_unchanged case10g "$WORK/root10a" "$DATA10G" \
    "--init: $UNSERVED is a did:web identity this server can never serve" \
    --init --did "$UNSERVED" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0
  [ -z "$(ls -A "$DATA10G")" ] || fail "case 10g: --init over $UNSERVED wrote into the fresh directory"
done

# 10c. --init over a directory that already hosts an account is refused before
#    the lock, naming the account it hosts.
refused_unchanged case10c "$WORK/root10a" "$DATA10" 'already hosts 1 account' \
  --init --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0

# 10d. a layout-1 directory (its account's entries at the top, no `layout`) is
#    refused with and without --init, naming the upgrade (D-l).
DATA10D="$WORK/data10d/data"
mkdir -p "$DATA10D/.lock" "$DATA10D/blocks" "$DATA10D/events/entries"
cp -p "$DATA10/accounts/$DID/head" "$DATA10/accounts/$DID/credential" "$DATA10D/"
refused_unchanged case10d "$RUN" "$DATA10D" 'Upgrading to account directories' \
  --hostname "$HOSTNAME" --port 0
refused_unchanged case10d-init "$BOOT" "$DATA10D" 'is not fresh' \
  --init --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0

# 10e. an upgrade that did not finish (an empty data/accounts/ beside the log,
#    no `layout`) is not fresh either, and is refused the same way (D-l).
DATA10E="$WORK/data10e/data"
mkdir -p "$DATA10E/accounts" "$DATA10E/events/entries"
refused_unchanged case10e "$BOOT" "$DATA10E" 'is not fresh' \
  --init --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0

# 10f. layout 2 hosting nobody is refused without --init, naming it (D-f); a
#    fresh directory likewise.
DATA10F="$WORK/data10f/data"
mkdir -p "$DATA10F"
printf '2\n' > "$DATA10F/layout"
refused_unchanged case10f "$RUN" "$DATA10F" 'hosts no account; create one with --init' \
  --hostname "$HOSTNAME" --port 0
DATA10G="$WORK/data10g/data"
mkdir -p "$DATA10G"
refused_unchanged case10g "$RUN" "$DATA10G" 'hosts no account yet' \
  --hostname "$HOSTNAME" --port 0

# ── two hosted accounts: a refusal for one writes nothing for the other ─────

# serve_once <root> <label> <flags...>: start pdsd in <root> (which holds its
# own secrets/ and data/), wait until it binds, and stop it.
serve_once() {
  sroot=$1
  slabel=$2
  shift 2
  (cd "$sroot" && exec "$WORK/pdsd" "$@") \
    >"$WORK/$slabel.out" 2>"$WORK/$slabel.err" &
  SERVER_PID=$!
  wait_for_port "$WORK/$slabel.out" >/dev/null || {
    cat "$WORK/$slabel.err" >&2
    fail "$slabel: the start did not bind"
  }
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

# Every path under <dir> but the lock, for a refusal that is planned under
# the lock: what it must leave unchanged is everything the start would write.
tree_digest_but_lock() {
  (cd "$1" && find . -path ./.lock -prune -o -print | LC_ALL=C sort \
    | while IFS= read -r entry; do
      if [ -f "$entry" ]; then
        printf '%s %s %s\n' "$entry" "$(file_mode "$entry")" "$(cksum < "$entry")"
      else
        printf '%s %s\n' "$entry" "$(file_mode "$entry")"
      fi
    done)
}

# The second account, added by `pdsd account add` to the directory `--init`
# made for $DID, the way an operator adds one: the key in place beforehand,
# the password removed by the verb. It is left `unplanned`, so a start owes
# its genesis events.
DID2='did:plc:servee2egatefixture00002'
HANDLE2='bob.test'
mkdir -p "$WORK/two1/data" \
  "$WORK/two1/secrets/accounts/$DID" "$WORK/two1/secrets/accounts/$DID2"
cp -p "$WORK/key.hex" "$WORK/password" "$WORK/two1/secrets/accounts/$DID/"
cp -p "$WORK/key10b.hex" "$WORK/two1/secrets/accounts/$DID2/key.hex"
cp -p "$WORK/password" "$WORK/two1/secrets/accounts/$DID2/password"
cp -p "$WORK/token.hex" "$WORK/two1/secrets/token.hex"
serve_once "$WORK/two1" two1 \
  --init --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" --port 0
rm "$WORK/two1/secrets/accounts/$DID/password"
(cd "$WORK/two1" && exec "$WORK/pdsd" account add --did "$DID2" \
  --handle "$HANDLE2" --hostname "$HOSTNAME") \
  >"$WORK/two1-add.out" 2>"$WORK/two1-add.err" \
  || {
    cat "$WORK/two1-add.err" >&2
    fail 'case 10h fixture: account add of the second account was refused'
  }
[ "$(cat "$WORK/two1/data/accounts/$DID2/genesis")" = unplanned ] \
  || fail 'case 10h fixture: the added account is not awaiting its genesis events'

# 10h. two accounts whose handles are equal ignoring case are refused before
#    the lock, in either spelling, and the second account's genesis quartet is
#    not published under the handle the first one owns.
for SPELLING in "$HANDLE" "$(printf '%s' "$HANDLE" | tr '[:lower:]' '[:upper:]')"; do
  rm -rf "$WORK/two10h"
  cp -Rp "$WORK/two1" "$WORK/two10h"
  printf '%s\n' "$SPELLING" > "$WORK/two10h/data/accounts/$DID2/handle"
  refused_unchanged case10h "$WORK/two10h" "$WORK/two10h/data" \
    "answer to the handle $HANDLE" --hostname "$HOSTNAME" --port 0
done

# 10i. every refusal a start can read off the disk comes before its first
#    write for any account. $DID has a pending password replacement (its
#    credential removed, a new password file) and $DID2's sessions file is
#    world-readable: the start refuses $DID2 and leaves $DID's credential
#    unwritten, so once $DID2 is fixed the next start is not refused for a
#    state the refused one left.
cp -Rp "$WORK/two1" "$WORK/two10i"
serve_once "$WORK/two10i" two10i-compose --hostname "$HOSTNAME" --port 0 \
  --force-lock
rm "$WORK/two10i/data/accounts/$DID/credential"
cp -p "$WORK/password" "$WORK/two10i/secrets/accounts/$DID/password"
printf '' > "$WORK/two10i/data/accounts/$DID2/sessions"
chmod 644 "$WORK/two10i/data/accounts/$DID2/sessions"
BEFORE10I=$(tree_digest_but_lock "$WORK/two10i/data")
run_until_exit "$WORK/two10i" "$WORK/two10i/data" "$WORK/case10i.out" \
  "$WORK/case10i.err" --hostname "$HOSTNAME" --port 0 --force-lock
[ "$RC" -ne 0 ] || fail 'case 10i: a world-readable sessions file was accepted'
grep -F "sessions file data/accounts/$DID2/sessions is mode 0644" \
  "$WORK/case10i.err" >/dev/null \
  || fail "case 10i: the refusal does not name the sessions file: $(cat "$WORK/case10i.err")"
[ "$(tree_digest_but_lock "$WORK/two10i/data")" = "$BEFORE10I" ] \
  || fail "case 10i: the start refused for $DID2 wrote under data/"
chmod 600 "$WORK/two10i/data/accounts/$DID2/sessions"
serve_once "$WORK/two10i" case10i-fixed --hostname "$HOSTNAME" --port 0 \
  --force-lock
require_owner_only "$WORK/two10i/data/accounts/$DID/credential" \
  'case 10i: the credential the fixed start derived'

# 28. `pds keygen` writes the secrets `serve` will not generate, at a mode
#    `serve` will read back. A key written any wider would be refused by case
#    25's own check on the next start, so the mode is asserted here directly.
#    It runs in a working directory with no `secrets/` yet, which it creates.
KEYGEN_DIR="$WORK/keygen"
mkdir -p "$KEYGEN_DIR"
(cd "$KEYGEN_DIR" && exec "$WORK/pdsd" keygen --key --did "$DID" --handle "$HANDLE" --token-secret) \
  > "$WORK/keygen.out" 2> "$WORK/keygen.err" \
  || {
    cat "$WORK/keygen.err" >&2
    fail 'case 28: keygen exited nonzero'
  }
require_empty "$WORK/keygen.err" 'case 28 keygen'
[ -d "$KEYGEN_DIR/secrets" ] || fail 'case 28: keygen did not create secrets/'
require_owner_only "$KEYGEN_DIR/secrets/accounts/$DID/key.hex" 'case 28: generated signing key'
require_owner_only "$KEYGEN_DIR/secrets/token.hex" 'case 28: generated session-token secret'
grep -E -q '^keygen: did:key did:key:zQ3s[1-9A-HJ-NP-Za-km-z]+$' "$WORK/keygen.out" \
  || fail 'case 28: keygen did not report a secp256k1 did:key'
grep -E -q '^keygen: public key 0[23][0-9a-f]{64}$' "$WORK/keygen.out" \
  || fail 'case 28: keygen did not report a compressed public key'
# The scalar reaches its file and nothing else: what keygen printed must not
# contain the bytes it wrote.
KEYGEN_SECRET=$(tr -d '\n' < "$KEYGEN_DIR/secrets/accounts/$DID/key.hex")
KEYGEN_TOKEN_SECRET=$(tr -d '\n' < "$KEYGEN_DIR/secrets/token.hex")
if grep -F "$KEYGEN_SECRET" "$WORK/keygen.out" "$WORK/keygen.err" >/dev/null 2>&1 \
  || grep -F "$KEYGEN_TOKEN_SECRET" "$WORK/keygen.out" "$WORK/keygen.err" >/dev/null 2>&1
then
  fail 'case 28: keygen printed a secret it generated'
fi
# A second run over the same path must refuse rather than destroy the key.
(cd "$KEYGEN_DIR" && exec "$WORK/pdsd" keygen --key --did "$DID" --handle "$HANDLE") \
  > "$WORK/keygen2.out" 2> "$WORK/keygen2.err" \
  && fail 'case 28: keygen overwrote an existing signing key'
# Exactly one `keygen:` prefix: the wrapper in `pds/serve.mdk` adds it, so a
# message that also carries its own reads `keygen: keygen refuses ...`.
grep -F "keygen: refusing secrets/accounts/$DID/key.hex" "$WORK/keygen2.err" >/dev/null \
  || fail 'case 28: the overwrite refusal did not name the path'
grep -E -q '^keygen: keygen' "$WORK/keygen2.err" \
  && fail 'case 28: the refusal carries a doubled keygen: prefix'
[ "$(tr -d '\n' < "$KEYGEN_DIR/secrets/accounts/$DID/key.hex")" = "$KEYGEN_SECRET" ] \
  || fail 'case 28: the refused second keygen changed the key on disk'
# A run that names one new destination and one that already exists must write
# NEITHER. Refusing after the first write would leave a valid 0600 signing key
# on disk under a failure exit code, and the operator has no way to tell that
# half-finished state from a run that wrote nothing.
KEYGEN3_DIR="$WORK/keygen3"
secrets_root "$KEYGEN3_DIR" - "$KEYGEN_DIR/secrets/token.hex" -
(cd "$KEYGEN3_DIR" && exec "$WORK/pdsd" keygen --key --did "$DID" --handle "$HANDLE" --token-secret) \
  > "$WORK/keygen3.out" 2> "$WORK/keygen3.err" \
  && fail 'case 28: keygen accepted an existing secrets/token.hex destination'
[ ! -e "$KEYGEN3_DIR/secrets/accounts/$DID/key.hex" ] \
  || fail 'case 28: keygen left a signing key behind after refusing the run'
# Neither switch is an error rather than a run that generates nothing.
(cd "$KEYGEN3_DIR" && exec "$WORK/pdsd" keygen) \
  > "$WORK/keygen5.out" 2> "$WORK/keygen5.err" \
  && fail 'case 28: keygen with neither switch exited 0'
grep -F "keygen: name at least one secret to generate" "$WORK/keygen5.err" \
  >/dev/null \
  || fail 'case 28: keygen with neither switch did not say what to name'
# The removed path-valued spelling is refused rather than read as the switch:
# `--key` takes no value now, so the old form leaves a stray argument, and a
# run that dropped it would write the key somewhere nobody asked for.
(cd "$KEYGEN3_DIR" && exec "$WORK/pdsd" keygen --key "$KEYGEN3_DIR/key.hex") \
  > "$WORK/keygen6.out" 2> "$WORK/keygen6.err" \
  && fail 'case 28: keygen accepted a path after --key'
grep -F "keygen: unexpected argument $KEYGEN3_DIR/key.hex" "$WORK/keygen6.err" \
  >/dev/null \
  || fail 'case 28: keygen given a path after --key did not name the stray argument'
[ ! -e "$KEYGEN3_DIR/key.hex" ] && [ ! -e "$KEYGEN3_DIR/secrets/accounts/$DID/key.hex" ] \
  || fail 'case 28: keygen given a path after --key still wrote a key'
# 28a. a key is an account's key: `--key` without the account it is for is
#    refused, and writes nothing (D-b).
(cd "$KEYGEN3_DIR" && exec "$WORK/pdsd" keygen --key) \
  > "$WORK/keygen7.out" 2> "$WORK/keygen7.err" \
  && fail 'case 28a: keygen --key without --did and --handle exited 0'
grep -F "keygen: --key needs --did and --handle" "$WORK/keygen7.err" >/dev/null \
  || fail 'case 28a: keygen --key without an account did not say what to name'
[ -z "$(ls -A "$KEYGEN3_DIR/secrets/accounts/$DID")" ] \
  || fail 'case 28a: keygen --key without an account still wrote a key'
# 28b. and what keygen wrote is what serve accepts: a whole genesis server
#    stands up on the generated key and the generated token secret, which is
#    the only proof that keygen and serve agree on the file format and mode.
#    The password `--init` derives the account's credential from is the one
#    secret keygen does not write.
DATA28="$WORK/data28/data"
mkdir -p "$DATA28"
cp -p "$WORK/password" "$KEYGEN_DIR/secrets/accounts/$DID/password"
(enter_root "$KEYGEN_DIR" "$DATA28" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  > "$WORK/serve28.out" 2> "$WORK/serve28.err" &
SERVER_PID=$!
PORT28=$(wait_for_port "$WORK/serve28.out") \
  || fail 'case 28b: a server on the generated key did not report readiness'
require_empty "$WORK/serve28.err" 'case 28b startup'
client login "$PORT28" "$HANDLE" "$PASSWORD" >/dev/null \
  || fail 'case 28b: login against a server on the generated key'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# 29. the login rehash (#2659 item 2): a credential written at an older
#    iteration count is re-derived onto today's on ONE SUCCESSFUL login, and a
#    FAILED login leaves the record exactly as it was. The stored record's
#    first line is its iteration count, so the file itself is the assertion.
#
#    The old-count record cannot be forged by editing that first line — the
#    derived key is a function of the count — so the client derives a real one
#    at a lower count (`credential-at`), which is the state a data directory
#    bootstrapped before the count moved is in.
DATA29="$WORK/data29/data"
mkdir -p "$DATA29"
(enter_root "$BOOT" "$DATA29" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  > "$WORK/serve29a.out" 2> "$WORK/serve29a.err" &
SERVER_PID=$!
wait_for_port "$WORK/serve29a.out" >/dev/null \
  || fail 'case 29: the bootstrap server did not report readiness'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
SHIPPED_ITERATIONS=$(head -1 "$DATA29/accounts/$DID/credential")
OLD_ITERATIONS=$((SHIPPED_ITERATIONS / 2))
[ "$OLD_ITERATIONS" -ge 1 ] || fail 'case 29: the shipped iteration count is too low to halve'
client credential-at "$OLD_ITERATIONS" "$PASSWORD" > "$WORK/credential29.old" \
  || fail 'case 29: the client could not derive an old-count credential'
[ "$(head -1 "$WORK/credential29.old")" = "$OLD_ITERATIONS" ] \
  || fail 'case 29: the derived credential does not name the old count'
cp "$WORK/credential29.old" "$DATA29/accounts/$DID/credential"
chmod 600 "$DATA29/accounts/$DID/credential"
(enter_root "$RUN" "$DATA29" && exec "$WORK/pdsd" --hostname "$HOSTNAME" \
  --port 0) \
  > "$WORK/serve29b.out" 2> "$WORK/serve29b.err" &
SERVER_PID=$!
PORT29B=$(wait_for_port "$WORK/serve29b.out") \
  || fail 'case 29: the resumed server did not report readiness'
client login-refused "$PORT29B" "$HANDLE" 'not the account password' \
  || fail 'case 29: a wrong password was not refused'
cmp "$WORK/credential29.old" "$DATA29/accounts/$DID/credential" \
  || fail 'case 29: a FAILED login rewrote the stored credential'
client login "$PORT29B" "$HANDLE" "$PASSWORD" >/dev/null \
  || fail 'case 29: the login that should migrate the credential failed'
[ "$(head -1 "$DATA29/accounts/$DID/credential")" = "$SHIPPED_ITERATIONS" ] \
  || fail 'case 29: one successful login did not re-derive at the shipped count'
require_owner_only "$DATA29/accounts/$DID/credential" 'case 29: the re-derived credential'
client login "$PORT29B" "$HANDLE" "$PASSWORD" >/dev/null \
  || fail 'case 29: the migrated credential does not verify the same password'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve29b.err" 'case 29 resumed server'

# ── a fourth, independent data dir: no --bind flag ───────────────────────
# 30. the server listens on loopback and nowhere else, and no flag chooses the
#    address: an old invocation that still passes `--bind` is refused by the
#    argument parser before anything is read or written, rather than having
#    the address it named silently ignored. A password file is present so
#    that the missing-credential refusal cannot be the one that fires.
DATA30="$WORK/data30/data"
mkdir -p "$DATA30"
run_until_exit "$BOOT" "$DATA30" "$WORK/serve30.out" "$WORK/serve30.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --bind 127.0.0.1 --init
[ "$RC" -ne 0 ] || fail 'case 30: an invocation passing --bind was accepted'
grep -F -e "unrecognized flag '--bind'" "$WORK/serve30.err" >/dev/null \
  || fail 'case 30: --bind was not refused as an unknown flag'
if grep -F 'serve: listening on' "$WORK/serve30.out" >/dev/null 2>&1; then
  fail 'case 30: the listener bound despite --bind'
fi
[ ! -e "$DATA30/session-secret" ] \
  || fail 'case 30: a run refused for --bind left a generated session secret behind'
[ ! -e "$DATA30/accounts/$DID/head" ] \
  || fail 'case 30: a run refused for --bind still created a repository'

# ── a dedicated data dir: the event stream (#2891, #1697) ───────────────
# `com.atproto.sync.subscribeRepos` gets a server of its own rather than
# riding on the first instance, for two reasons that are both about isolation
# rather than tidiness: the ceiling case below holds 32 connections open at
# once and would otherwise spend the first instance's per-identity connection
# budget, and every cursor case is graded against exact SEQUENCE NUMBERS, so
# it needs an event log nothing else has written to.

DATASUB="$WORK/data-subscribe/data"
mkdir -p "$DATASUB"
(enter_root "$BOOT" "$DATASUB" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/servesub.out" 2>"$WORK/servesub.err" &
SERVER_PID=$!
PORTSUB=$(wait_for_port "$WORK/servesub.out") || {
  cat "$WORK/servesub.err" >&2
  fail 'subscription server did not report readiness'
}
require_empty "$WORK/servesub.err" 'subscription server startup'

# 33d. (#2937) the repository's CREATION announces itself. This server's
#    data directory was created by the run that is now serving it, and a
#    subscriber attached at cursor 0 before any write has happened receives
#    exactly the four events com.atproto.sync.subscribeRepos opens a
#    repository with — #identity, #account, #commit, #sync — numbered 1
#    through 4, with the #sync CAR rooted at and holding only the genesis
#    commit the #commit event named. Without them a relay's stream begins
#    mid-story: a #commit whose `since` is null, for a DID it was never told
#    about.
#
#    The genesis #commit's OWN blocks CAR is opened as well, and has to hold
#    two blocks: the commit and the MST node the commit names as its data
#    root. A CAR of the commit alone announces a repository whose data root
#    the subscriber has no block for, which the reference's own verifyRepo
#    refuses — the #sync CAR passing is no evidence either way, because that
#    one is the commit alone by design.
#
#    This runs before case 34's login, which is the atomicity claim and not
#    just tidiness: the four are staged inside `configure`, before the
#    listener binds, so the first connection this server can possibly accept
#    already sees all four promoted. The driver's silence probe after the
#    fourth is what turns "four events" into "these four and nothing else".
subclient genesis "$PORTSUB" \
  || fail 'case 33d: a fresh repository did not announce its creation'

SUBLOGIN=$(client login "$PORTSUB" "$HANDLE" "$PASSWORD") \
  || fail 'case 34: login against the subscription server'
SUBACCESS=${SUBLOGIN%% *}

# 34. the live stream: a subscription opened with no cursor receives the
#    events of writes made AFTER it opened, in order. Two writes, not one —
#    a stream that delivered its first event and then stopped tailing would
#    pass a one-event case, and the consecutive sequence numbers are what
#    show the second arrived as a new event rather than as a replay.
#    This also plants events 5 and 6, which every cursor case below is
#    graded against — 5 and 6 rather than 1 and 2 because case 33d's four
#    creation events already hold 1 through 4.
subclient live "$PORTSUB" "$SUBACCESS" "$DID" "$COLLECTION" sublive \
  || fail 'case 34: live event delivery'

# 35. a cursor naming an event this server has never emitted is REFUSED, by
#    atproto's own name for it. Silence and a replay of something else are
#    both wrong answers that a status-only assertion would accept.
subclient future-cursor "$PORTSUB" 9999 \
  || fail 'case 35: a future cursor was not refused'

# 35b. #2907: a NEGATIVE cursor is refused by the handshake rather than
#    carried into arithmetic that has no meaning below zero — `toInt` accepts
#    "-5" happily, and a future cursor is caught by a comparison this one
#    passes. Refused with a 400 and never upgraded, which is a different shape
#    from case 35's error FRAME over a completed subscription.
subclient refused-cursor "$PORTSUB" -5 'must not be negative' \
  || fail 'case 35b: a negative cursor was not refused'

# 35c. and the refusal is DISTINGUISHABLE from the one a syntactically bad
#    cursor already got. Both are 400s on the same parameter, so a single
#    wording for the two would tell a client with an arithmetic bug and a
#    client with a serialization bug the same untrue thing. This asserts the
#    other message against the other input, which is what makes 35b's
#    assertion mean the pair differ rather than merely that some text matched.
subclient refused-cursor "$PORTSUB" notanumber 'is not a sequence number' \
  || fail 'case 35c: an unparsable cursor lost its own refusal wording'

# 36. a cursor at exactly the newest delivered event replays NOTHING and then
#    receives the next live event once: no duplicate of what the cursor
#    named, no gap over what followed it. The silence is graded BEFORE the
#    write, so a duplicate cannot hide behind the live event. Plants event 7.
subclient exact-cursor "$PORTSUB" 6 "$SUBACCESS" "$DID" "$COLLECTION" subexact \
  || fail 'case 36: a cursor at the newest delivered event'

# 36b. com.atproto.identity.updateHandle naming the CURRENT handle
#    re-announces it: 200 with an empty body and exactly one #identity event
#    naming the configured handle, for the handle as configured and for a
#    differently-cased spelling of it. Every other call in between is refused
#    and emits nothing: a different valid handle (InvalidRequest "DID is not
#    properly configured for handle"), a reserved TLD (InvalidHandle), and the
#    hostile spellings (trailing dot, surrounding spaces, Cyrillic a, U+212A,
#    U+0130), which the handle syntax check refuses before any case folding.
#    A write afterwards is announced with the very next sequence number, so an
#    extra, missing or skipped emit anywhere in the run moves it. Plants
#    events 8, 9 and 10.
subclient update-handle "$PORTSUB" "$SUBACCESS" "$DID" "$HANDLE" "$COLLECTION" subhandle \
  || fail 'case 36b: updateHandle did not announce exactly once per accepted call'

# 37. a cursor whose next events have left the retention window is answered
#    `#info` `OutdatedCursor` and then replayed from what the log still
#    holds — the subscriber learns it has a gap rather than inferring one.
#    The window is emptied by hand, the way cases 15-18 introduce blob
#    residue by hand: `eventLogSweep` drops entries by AGE, so no drivable
#    sequence of requests can put a log this young into that state.
rm "$DATASUB"/events/entries/0000000000000001-* \
  || fail 'case 37: could not find the first event entry'
rm "$DATASUB"/events/entries/0000000000000002-* \
  || fail 'case 37: could not find the second event entry'
subclient outdated-cursor "$PORTSUB" 0 \
  || fail 'case 37: an outdated cursor was not told it has a gap'

# 38. #2816 one shape further on: a subscription is held open by design and
#    is reaped by no timeout, so without a ceiling of its own it is a denial
#    strictly cheaper than the un-framed flood case 8b already defends
#    against. Open `maxConcurrentSubscriptions` of them from one identity,
#    hold them silent, and require BOTH halves: the next attempt refused
#    cheaply (an ordinary HTTP error, never a completed upgrade) and an
#    ordinary route still ANSWERED on a fresh connection. The second half is
#    the claim that matters — a ceiling that shut the server down instead of
#    the attempt that crossed it would pass the first half alone.
subclient ceiling "$PORTSUB" 32 "$DID" \
  || fail 'case 38: the subscription ceiling did not bound one identity cheaply'

# 39. a subscriber silent for longer than `requestTimeout` (60s) is still
#    there afterwards. The 70s hold is the discriminator and is why this
#    case costs real wall time: a subscription still governed by the request
#    lifecycle is reaped during it, and the write afterwards then reaches
#    nobody. `writeTimeout` is unaffected and still bounds every event write.
subclient hold "$PORTSUB" 70 "$SUBACCESS" "$DID" "$COLLECTION" subhold \
  || fail 'case 39: a long-held subscriber was reaped'

# 40. RFC 6455 §5.4: a data message split across continuation frames is
#    REASSEMBLED. A completed message is still ignored — a subscriber has
#    nothing this lexicon can read — so the observable is that the connection
#    is neither closed nor wedged behind the fragments, which the ping after
#    them grades.
subclient fragment "$PORTSUB" \
  || fail 'case 40: a fragmented client message was not reassembled'

# 41. §5.4's two orderings that are protocol VIOLATIONS, each 1002. They are
#    invisible to a reader that handles one frame at a time and forgets it,
#    which is what makes them the discriminator for case 40's state: a server
#    that merely ignored every data frame would pass case 40 and neither of
#    these.
subclient stray-continuation "$PORTSUB" \
  || fail 'case 41a: a continuation frame with nothing open was not refused'
subclient overlapped-message "$PORTSUB" \
  || fail 'case 41b: a data frame inside an open message was not refused'

# 42. The ceiling reassembly needs and a per-FRAME bound cannot supply: every
#    frame here is inside `maxClientFrameBytes` and the message they build is
#    not, which is the shape that grows a buffer without bound. 1009.
subclient oversize-message "$PORTSUB" \
  || fail 'case 42: an unbounded reassembled message was not refused'

# 43. §5.5.1's close handshake: the code the peer sent is the code it is
#    answered with (3000, an application code the wire permits), and a close
#    payload that does not parse is 1002 — not a normal close, and not the
#    unparsable value echoed back.
subclient close-echo "$PORTSUB" 3000 \
  || fail 'case 43a: the client close code was not echoed'
subclient close-malformed "$PORTSUB" \
  || fail 'case 43b: a malformed close payload was not answered 1002'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servesub.err" 'subscription server (post-run)'

# ── fifth, independent data dir: rate limiting (#2612) ───────────────────
# `--trusted-proxy` is also on here — every case in that block above the
# rate-limit one runs the untrusted, single-bucket identity path, and this
# is the one place that needs two DISTINCT identities to prove a limit
# refuses one without refusing the other.

DATARL="$WORK/data-ratelimit/data"
mkdir -p "$DATARL"
(enter_root "$BOOT" "$DATARL" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --trusted-proxy) \
  >"$WORK/serverl.out" 2>"$WORK/serverl.err" &
SERVER_PID=$!
PORTRL=$(wait_for_port "$WORK/serverl.out") || {
  cat "$WORK/serverl.err" >&2
  fail 'rate-limit server did not report readiness'
}
require_empty "$WORK/serverl.err" 'rate-limit server startup'

# Every class below is windowed by the ABSOLUTE Unix-epoch minute
# (`now / rateLimitWindowSeconds`, `pds/lib/ratelimit.mdk`), not by when
# this gate happened to start driving it — a flood begun near a window
# boundary can cross it mid-flight and silently observe a fresh budget
# instead of the ceiling, which reads as "the ceiling does not refuse".
# Called before each group of cases below, not once for all of them: a group
# that starts 50s into the window is the hazard, whichever group it is.
wait_for_window_room() {
  i=0
  while [ "$(($(date +%s) % 60))" -gt 20 ] && [ "$i" -lt 600 ]; do
    i=$((i + 1))
    sleep 0.1
  done
}

# For a flood too long to be sure of finishing in the forty seconds
# `wait_for_window_room` leaves: wait for the first seconds of a window. A flood
# that crosses into the next window has part of its count carried at a
# truncated share (`slidingUsed`), so its last call can be admitted.
wait_for_window_start() {
  i=0
  while [ "$(($(date +%s) % 60))" -gt 2 ] && [ "$i" -lt 700 ]; do
    i=$((i + 1))
    sleep 0.1
  done
}

wait_for_window_room

# 22. createSession class: login itself is rate-limited, independent of
#    every other class. It runs before any other login here, and its flood
#    presents a WRONG password: the class is charged when a request routes to
#    createSession, before the password is graded, so a refused login spends
#    the budget exactly as an accepted one does. That keeps every login in the
#    flood graded against the count-4 record this directory was seeded with.
#    The second identity's login is the first right-password one, and it is
#    what re-derives that record at the shipped count.
client rl-session "$PORTRL" 203.0.113.31 31 429 "$HANDLE" 'not the account password' \
  || fail 'case 22: createSession class did not refuse at its ceiling'
client rl-session "$PORTRL" 203.0.113.32 1 200 "$HANDLE" "$PASSWORD" \
  || fail "case 22: a second identity was refused by the first one's ceiling"

RLLOGIN=$(client login "$PORTRL" "$HANDLE" "$PASSWORD") || fail 'case 19: rate-limit login'
RLACCESS=${RLLOGIN%% *}

# 19. connections class: one identity opens one connection past its ceiling
#    and is refused 429 carrying the RateLimit-* headers and RateLimitExceeded;
#    a SECOND identity, still under budget in the same window, is served
#    normally right afterward — proving the ceiling is per-identity, not a
#    blanket refusal (the check that actually matters here).
client rl-conn "$PORTRL" 203.0.113.1 121 429 \
  || fail 'case 19: connections class did not refuse at its ceiling'
client rl-conn "$PORTRL" 203.0.113.2 1 200 \
  || fail "case 19: a second identity was refused by the first one's ceiling"

# 20. requests class, same shape, one connection per identity reused across
#    every request sent on it.
client rl-req "$PORTRL" 203.0.113.11 3001 429 \
  || fail 'case 20: requests class did not refuse at its ceiling'
client rl-req "$PORTRL" 203.0.113.12 1 200 \
  || fail "case 20: a second identity was refused by the first one's ceiling"

# 21. writes class: createRecord is rate-limited independently of the plain
#    requests ceiling above it. The ceiling driven here is the shipped
#    `maxWritesPerWindow`, not a gate-scoped override — there is none. It is
#    low enough that a real signed write's cost (MST update, commit signing,
#    disk persistence) fits many multiples of the ceiling inside one window,
#    which is also what makes this case drivable: a ceiling whose flood
#    outlasts the window can never be reached, since the count resets
#    mid-flood (measured: 301 writes take ~72s against a 60s window).
client rl-write "$PORTRL" 203.0.113.21 61 429 "$RLACCESS" "$DID" "$COLLECTION" rl-a \
  || fail 'case 21: writes class did not refuse at its ceiling'
client rl-write "$PORTRL" 203.0.113.22 1 200 "$RLACCESS" "$DID" "$COLLECTION" rl-b \
  || fail "case 21: a second identity was refused by the first one's ceiling"

# 23. repo-export class: `com.atproto.sync.getRepo` serializes the whole
#    repository, so its cost is bounded by `maxCarBytes` per call and not by
#    any count of requests — it therefore has a ceiling of its own. Driven
#    over ONE connection (the connections class is charged once per
#    connection, so a connection-per-request flood would observe THAT ceiling
#    instead), and followed by a plain read from the SAME identity: the class
#    has to be independent, not merely a lower global number.
wait_for_window_room
client rl-repo "$PORTRL" 203.0.113.41 101 429 "$DID" \
  || fail 'case 23: repo-export class did not refuse at its ceiling'
client rl-req "$PORTRL" 203.0.113.41 1 200 \
  || fail 'case 23: a plain read was refused by the repo-export ceiling'
client rl-repo "$PORTRL" 203.0.113.42 1 200 "$DID" \
  || fail "case 23: a second identity was refused by the first one's ceiling"

# 23b. updateHandle is limited per ACCOUNT, as the reference limits it: 10
#    per 5 minutes for the authenticated DID, charged only once the
#    credential and the handle syntax pass. Fifteen unauthenticated calls
#    come first, from the same client, and are answered 401 without spending
#    the account's allowance, so all ten authenticated calls after them are
#    accepted. The per-client floor (`maxHandleUpdatesPerWindow`, 30) admits
#    all 26 calls from that client, so the eleventh authenticated call is
#    refused by the per-account limit, and its message says so. A second
#    client identity is then refused too: the limit belongs to the DID.
wait_for_window_room
client rl-update-handle "$PORTRL" 203.0.113.61 15 401 '' "$HANDLE" \
  || fail 'case 23b: an unauthenticated updateHandle burst was not answered 401'
n=1
while [ "$n" -le 10 ]; do
  client rl-update-handle "$PORTRL" 203.0.113.61 1 200 "$RLACCESS" "$HANDLE" \
    || fail "case 23b: authenticated updateHandle $n was refused after an unauthenticated burst"
  n=$((n + 1))
done
client update-handle "$PORTRL" 203.0.113.61 "$RLACCESS" "{\"handle\":\"$HANDLE\"}" \
  429 RateLimitExceeded 'handle updates for this account' \
  || fail 'case 23b: the eleventh updateHandle was not refused by the per-account limit'
client rl-update-handle "$PORTRL" 203.0.113.62 1 429 "$RLACCESS" "$HANDLE" \
  || fail "case 23b: a second client identity escaped the account's limit"

# 23c. updateHandle is gated and shape-checked: no token is 401, a token
#    that does not verify is 401, and a body with no handle, or a handle that
#    is not a string, is 400 InvalidRequest. Each call has its own identity so
#    none of them spends a per-client floor. The two body refusals come after
#    case 23b spent the account's allowance and are still 400, not 429: a
#    malformed call is refused before the per-account charge.
client update-handle "$PORTRL" 203.0.113.63 '' "{\"handle\":\"$HANDLE\"}" \
  401 AuthenticationRequired 'Authentication Required' \
  || fail 'case 23c: an unauthenticated updateHandle was not refused 401'
client update-handle "$PORTRL" 203.0.113.64 not-a-token "{\"handle\":\"$HANDLE\"}" \
  401 InvalidToken 'Token could not be verified' \
  || fail 'case 23c: an updateHandle with a bad token was not refused 401'
client update-handle "$PORTRL" 203.0.113.65 "$RLACCESS" '{}' \
  400 InvalidRequest "Request field 'handle' is required" \
  || fail 'case 23c: an updateHandle with no handle was not refused'
client update-handle "$PORTRL" 203.0.113.66 "$RLACCESS" '{"handle":5}' \
  400 InvalidRequest "Request field 'handle' must be a string" \
  || fail 'case 23c: an updateHandle with a non-string handle was not refused'

# 24. requests the server answers 400 are charged too, in both shapes: one
#    that frames and fails to parse, and one no framer can complete. Neither
#    can be attributed to a client, so both are charged to the shared `direct`
#    identity — the same bucket every request without a trusted
#    `X-Forwarded-For` already uses. Before this, either shape was an
#    unmetered channel: 300 of them cost their sender nothing and left its
#    budget whole.
#
#    These run LAST because they exhaust `direct` for the rest of the window,
#    and the two shapes share that one bucket: the first flood proves the
#    shape it drives is CHARGED (400 up to the ceiling, 429 past it), and the
#    single request after it proves the other shape reads the SAME bucket
#    rather than a second free one.
wait_for_window_room
client rl-malformed "$PORTRL" framed 150 429 \
  || fail 'case 24: an unparseable request was not charged'
client rl-malformed "$PORTRL" unframed 1 429 \
  || fail 'case 24: an unframeable request was not charged against the same bucket'
# ...and a well-formed request from an identified client is still served, so
# metering garbage did not become a self-inflicted outage.
client rl-req "$PORTRL" 203.0.113.51 1 200 \
  || fail 'case 24: an identified client was refused by the malformed-traffic ceiling'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serverl.err" 'rate-limit server (post-run)'

# ── sixth data dir: the X-Forwarded-For byte/token caps (#2949) ──────────
# `--trusted-proxy` is on, matching the identity path this exercises: the
# byte-length and token-count caps in `lastHopToken` (`pds/lib/ratelimit.mdk`)
# REFUSE the request — 400 InvalidRequest — rather than demoting it to the
# shared `direct` identity, and the server goes on serving everyone else
# rather than wedging on the oversized value.
DATAXFF="$WORK/data-xff/data"
mkdir -p "$DATAXFF"
(enter_root "$BOOT" "$DATAXFF" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --trusted-proxy) \
  >"$WORK/servexff.out" 2>"$WORK/servexff.err" &
SERVER_PID=$!
PORTXFF=$(wait_for_port "$WORK/servexff.out") || {
  cat "$WORK/servexff.err" >&2
  fail 'x-forwarded-for cap server did not report readiness'
}
require_empty "$WORK/servexff.err" 'x-forwarded-for cap server startup'

# 24a. an over-cap X-Forwarded-For is REFUSED, not demoted to the shared
#    bucket. Driven as the escape hatch itself, because a status-only "it was
#    answered" assertion passes just as well against a check that does
#    nothing: demotion answered 200 out of a bucket the sender had never
#    touched, which is a fresh allowance handed to whoever asks.
#
#    The setup is what makes the two outcomes tell apart. One identity spends
#    its OWN connections allowance (120 per window, the cheapest class to
#    reach), leaving `direct` on this freshly-started server untouched. That
#    same identity then sends its address behind an over-cap pad: demotion
#    lands it on the fresh `direct` bucket and is served, while a refusal is
#    400 InvalidRequest whatever any bucket says. Asserting 400 exactly — not
#    "some 4xx" — is also what keeps a coincidental 429 from passing this.
#
#    Both ceilings are driven, since either alone leaves the other's arm
#    unexercised: 8192 bytes of padding for `maxXffHeaderBytes`, and 64 short
#    hops ahead of the address for `maxXffTokens` (141 bytes, well under the
#    byte ceiling, so it can only be the token one that refuses it).
XFFCLIENT=203.0.113.202
XFFPAD=$(head -c 8192 /dev/zero | tr '\0' 'a')
XFFHOPS=$(head -c 64 /dev/zero | tr '\0' '1' | sed 's/./&,/g')
wait_for_window_room
client rl-conn "$PORTXFF" "$XFFCLIENT" 121 429 \
  || fail "case 24a: the client's own connections class did not refuse at its ceiling"
client rl-req "$PORTXFF" "${XFFPAD},${XFFCLIENT}" 1 400 \
  || fail 'case 24a: an over-cap X-Forwarded-For escaped to the shared bucket'
client rl-req "$PORTXFF" "${XFFHOPS}${XFFCLIENT}" 1 400 \
  || fail 'case 24a: an over-token X-Forwarded-For escaped to the shared bucket'
# ...and a different, honest client is still served, so refusing the padded
# header is not a server-wide outage.
client rl-req "$PORTXFF" 203.0.113.201 1 200 \
  || fail 'case 24a: the request after an over-cap X-Forwarded-For was refused'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servexff.err" 'x-forwarded-for cap server (post-run)'

# ── seventh and eighth data dirs: the appview proxy (#2912) ───────────────
# A proxied read is the first thing this server does that makes an OUTBOUND call
# and the first thing that signs with the account's repo key for an audience a
# CLIENT named. Both halves are graded: what a forwarded call carries and what it
# cost (cases 44, 45, 47), and what a silent upstream can do to everything else
# the process is in the middle of (case 46).
#
# Two stubs and two servers, because one stub must never answer and a server's
# egress port is fixed when it starts.

"$WORK/appview" answer 0 "$WORK/stub.log" "$STUB_STATUS" \
  >"$WORK/stub.out" 2>"$WORK/stub.err" &
STUB_ANSWER_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_ANSWER_PID"
STUBPORT=$(wait_for_stub_port "$WORK/stub.out" "$STUB_ANSWER_PID") || {
  cat "$WORK/stub.err" >&2
  fail 'the stub appview did not report readiness'
}

# The SECOND audience's egress proxy, on its own port and with its own log.
# Two separate logs are the whole apparatus for cases 54-57: "the chat call
# reached the chat service" and "the appview never saw it" are two claims, and
# one shared log could not carry the second.
"$WORK/appview" answer 0 "$WORK/chatstub.log" "$STUB_STATUS" \
  >"$WORK/chatstub.out" 2>"$WORK/chatstub.err" &
STUB_CHAT_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_CHAT_PID"
CHATPORT=$(wait_for_stub_port "$WORK/chatstub.out" "$STUB_CHAT_PID") || {
  cat "$WORK/chatstub.err" >&2
  fail 'the stub chat service did not report readiness'
}

# 58. ALL OR NONE, PER ROW. An additional audience is a DID and a port, and a
#    row carrying only one of them is a startup refusal, exactly as
#    `--appview-did` without `--egress-port` already was. An operator who
#    believes a second service is configured and is wrong learns it here rather
#    than from a 400 on a header they expected to be honored.
#
#    Each refusal names the flag and the shape it wants, and none of them binds:
#    the same ordering every other configuration refusal keeps (#2659 item 4).
DATA58="$WORK/data58/data"
mkdir -p "$DATA58"
for BADROW in "$CHAT_DID" "$CHAT_DID=" "=3129"; do
  run_until_exit "$BOOT" "$DATA58" "$WORK/serve58.out" "$WORK/serve58.err" \
    --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
    --port 0 --init \
    --appview-did "$APPVIEW_DID" --egress-port 3128 \
    --proxy-audience "$BADROW"
  [ "$RC" -ne 0 ] \
    || fail "case 58: --proxy-audience '$BADROW' was accepted"
  grep -F 'DID=PORT' "$WORK/serve58.err" >/dev/null \
    || fail "case 58: the refusal of '$BADROW' did not name the shape it wants"
  if grep -F 'serve: listening on' "$WORK/serve58.out" >/dev/null 2>&1; then
    fail "case 58: the listener bound before --proxy-audience '$BADROW' was graded"
  fi
done

# 58b. an additional audience with no DEFAULT pair is refused rather than
#    promoted to the default: a header-absent read has to go somewhere, and
#    which of an operator's audiences receives it is not this program's choice.
run_until_exit "$BOOT" "$DATA58" "$WORK/serve58b.out" "$WORK/serve58b.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --proxy-audience "$CHAT_DID=3129"
[ "$RC" -ne 0 ] \
  || fail 'case 58b: --proxy-audience with no default audience was accepted'
grep -F -- '--proxy-audience requires --appview-did and --egress-port' \
  "$WORK/serve58b.err" >/dev/null \
  || fail 'case 58b: the refusal did not name the flags it requires'

# 58c. the same audience twice is refused. Two rows for one DID are two ports a
#    token minted for it could be sent to, and picking between them is picking
#    which upstream an operator's credential reaches.
run_until_exit "$BOOT" "$DATA58" "$WORK/serve58c.out" "$WORK/serve58c.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port 3128 \
  --proxy-audience "$APPVIEW_DID=3129"
[ "$RC" -ne 0 ] \
  || fail 'case 58c: one DID configured as two audiences was accepted'
grep -F "$APPVIEW_DID is configured as an audience twice" "$WORK/serve58c.err" \
  >/dev/null \
  || fail 'case 58c: the refusal did not name the repeated audience'

DATAPX="$WORK/data-proxy/data"
mkdir -p "$DATAPX"
# `--trusted-proxy` is on for case 47 alone, which needs two distinct client
# identities to show the proxied-read ceiling refuses one without refusing the
# other. Cases 44-46 send no `X-Forwarded-For` and so share the one `direct`
# bucket, exactly as they would on a server without the flag.
(enter_root "$BOOT" "$DATAPX" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --trusted-proxy \
  --appview-did "$APPVIEW_DID" --egress-port "$STUBPORT" \
  --proxy-audience "$CHAT_DID=$CHATPORT") \
  >"$WORK/servepx.out" 2>"$WORK/servepx.err" &
SERVER_PID=$!
PORTPX=$(wait_for_port "$WORK/servepx.out") || {
  cat "$WORK/servepx.err" >&2
  fail 'proxy server did not report readiness'
}
require_empty "$WORK/servepx.err" 'proxy server startup'

# One session for every proxy case below. A forward is made on behalf of the
# logged-in account and carries the ACCOUNT's own signature, so a proxied read is
# an `AuthenticatedRoute` like any write: the caller must present an access
# token of its own, and case 44d is the one case here that presents none.
PXLOGIN=$(client login "$PORTPX" "$HANDLE" "$PASSWORD") \
  || fail 'case 44: login against the proxy server'
PXACCESS=${PXLOGIN%% *}
[ -n "$PXACCESS" ] || fail 'case 44: createSession issued an empty access token'

# 44. a proxied read end to end: the answer a client gets back is the stub
#    appview's own — its status code, not a 200 this server composed — and the
#    credential it was reached with names the configured audience and the
#    requested method. The `aud`/`lxm` assertion is made TWICE over, on two
#    sides: in the stub's log, which is what the appview saw, and in the body
#    the stub echoed them into, which is what the client saw. A PDS that
#    answered a proxied read out of its own state would fail both.
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '"lxm":"app.bsky.feed.getTimeline"' \
  || fail 'case 44: a proxied read did not return the appview answer'
grep -F -q "call aud=$APPVIEW_DID lxm=app.bsky.feed.getTimeline iss=$DID" \
  "$WORK/stub.log" || {
  cat "$WORK/stub.log" >&2
  fail 'case 44: the credential the appview received did not name the configured audience and the requested method'
}
grep -F -q "target=$TIMELINE" "$WORK/stub.log" \
  || fail 'case 44: the forwarded target was not the client'"'"'s own'

# 44a. the allow-origin header (S-cors, #2938) reaches a PROXIED response too —
#    `lib.proxy`'s `proxyUpstreamResponse` builds this one, and it never
#    reaches `lib.server_core`'s `handle`, so nothing puts the header on it for
#    free.
client proxy-read-cors "$PORTPX" "$PXACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" \
  || fail 'case 44a: a proxied response did not carry the allow-origin header'

# 44b. a header naming a SERVICE OF the configured DID (`did:web:x#bsky_appview`)
#    is proxied, and the credential's audience is the BARE DID: `aud` is a DID,
#    and the service id is not part of it. A peer checking `aud` against its own
#    DID would refuse a token carrying the fragment, so this is the difference
#    between a proxied read that works against a real appview and one that 401s.
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID#bsky_appview" \
  "$TIMELINE" "$STUB_STATUS" '"appview":"stub"' \
  || fail 'case 44b: a header naming a service of the configured DID was not proxied'
if grep -F -q '#bsky_appview' "$WORK/stub.log"; then
  cat "$WORK/stub.log" >&2
  fail 'case 44b: the service fragment reached the credential the appview was handed'
fi

# 44c. every credential has its own `jti`, 32 hex characters of it. A constant
#    one is a replayable credential, and a gate that only asserted the claim was
#    PRESENT would accept one.
JTI1=$(sed -n 's/^call .* jti=\([0-9a-f]*\) .*/\1/p' "$WORK/stub.log" | sed -n 1p)
JTI2=$(sed -n 's/^call .* jti=\([0-9a-f]*\) .*/\1/p' "$WORK/stub.log" | sed -n 2p)
[ "${#JTI1}" -eq 32 ] \
  || fail "case 44c: jti is ${#JTI1} characters wide, expected 32"
[ "$JTI1" != "$JTI2" ] \
  || fail 'case 44c: two proxied reads were signed with the same jti'

# 44d. AN ANONYMOUS CALLER. The header is correctly audienced, the method is
#    forwardable, the verb is GET — everything case 44 sends — and the one thing
#    missing is the caller's own access token. A server that forwarded this would
#    be signing with the ACCOUNT's repo key on behalf of whoever asked, which is
#    the confused deputy with the deputy's own identity lent out wholesale. The
#    live oracle answers 401 `AuthenticationRequired` to exactly this request.
#
#    Graded on the error CODE and not just the status, and on the stub's call log
#    being unmoved: "refused" and "refused before anything was minted or sent"
#    are different claims, and only the second one is the defense.
CALLS_PRE_ANON=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" '' "$APPVIEW_DID" "$TIMELINE" 401 \
  'AuthenticationRequired' \
  || fail 'case 44d: an unauthenticated proxied read was not refused 401'
CALLS_POST_ANON=$(stub_calls "$WORK/stub.log")
[ "$CALLS_PRE_ANON" = "$CALLS_POST_ANON" ] || {
  cat "$WORK/stub.log" >&2
  fail "case 44d: an unauthenticated proxied read still reached the appview ($CALLS_PRE_ANON -> $CALLS_POST_ANON calls)"
}

# 44e. the same request WITH a credential still forwards, sent immediately after
#    44d so the 401 above is the credential's absence and not a server that
#    stopped proxying. Its `lxm` is the CANONICAL spelling of the method and
#    not the client's: the authority half of an NSID is compared
#    case-insensitively (`lib.nsid`'s `canonicalNsid`), so `App.Bsky.Feed.`
#    names the same method, and a claim signed for the client's bytes would name
#    a value this server never graded.
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" \
  '/xrpc/App.Bsky.Feed.getTimeline?limit=2' "$STUB_STATUS" \
  '"lxm":"app.bsky.feed.getTimeline"' \
  || fail 'case 44e: a proxied read spelled with an upper-case nsid authority was not forwarded'
grep -F -q "call aud=$APPVIEW_DID lxm=app.bsky.feed.getTimeline iss=$DID" \
  "$WORK/stub.log" || {
  cat "$WORK/stub.log" >&2
  fail 'case 44e: the credential did not carry the canonical method name'
}
if grep -F -q 'lxm=App.Bsky.Feed.getTimeline' "$WORK/stub.log"; then
  cat "$WORK/stub.log" >&2
  fail "case 44e: the credential carried the CLIENT's spelling of the method"
fi

# 45. THE CONFUSED DEPUTY (#2912's S0). `atproto-proxy` is client-controlled and
#    it names the audience a credential is minted for, so both refusals here
#    must carry NOTHING SIGNED: a service this server does not proxy to, and a
#    method it neither serves nor forwards. Each is graded on the refusal's own
#    MESSAGE and not just its status — both are 400 InvalidRequest, so a
#    status-only assertion could not tell which defense fired, or whether any
#    did.
#
#    The third request is the ruling-R1 arm and is NOT a refusal: a method this
#    server REGISTERS is answered by this server, and the header asking for it
#    to be proxied does not override that. It sits in this block because it
#    makes the same claim the other two do — nothing was minted, nothing left
#    the box — by a different route, and because the call count below covers all
#    three together.
#
#    "Nothing was signed" is asserted structurally by the pure cells
#    (`pds/test/read_routes_all_engines_test.mdk`: a refusal carries no claim set, and
#    the `proxy-foreign-audience` mutation proves that cell discriminates). What
#    is added here is that no call LEFT this box — and the final read is what
#    makes that absence mean something: it proves the stub's log was live and
#    writable at that moment, so the three missing lines are three calls that
#    were never made rather than three lines that could not be written.
CALLS_BEFORE=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" "$PXACCESS" "$ATTACKER_DID" "$TIMELINE" 400 \
  'atproto-proxy names a service this server does not proxy to' \
  || fail 'case 45: a header naming another service was not refused'
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" \
  '/xrpc/com.atproto.server.getSession' 200 "$DID" \
  || fail 'case 45: a method this server registers was not served locally under an atproto-proxy header'
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" \
  '/xrpc/com.atproto.admin.deleteAccount' 400 \
  'No service configured for com.atproto.admin.deleteAccount' \
  || fail 'case 45: a method this server neither serves nor forwards was not refused'
CALLS_AFTER=$(stub_calls "$WORK/stub.log")
[ "$CALLS_BEFORE" = "$CALLS_AFTER" ] || {
  cat "$WORK/stub.log" >&2
  fail "case 45: a refused request still reached the appview ($CALLS_BEFORE -> $CALLS_AFTER calls)"
}
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '"appview":"stub"' \
  || fail 'case 45: the proxy stopped working after a refusal'
CALLS_LIVE=$(stub_calls "$WORK/stub.log")
[ "$CALLS_LIVE" -eq $((CALLS_AFTER + 1)) ] \
  || fail 'case 45: the stub log did not record the call that immediately followed the refusals, so its silence during them proves nothing'

# 52. A PROXIED WRITE (ruling R1). A POST to a method this server does not
#    register, carrying a body and the inbound fields a forward relays for one.
#    Three of the four claims here are invisible to every GET case: the body
#    reached the upstream, the `content-type` that describes it went with it,
#    and `accept-language` — content negotiation the CLIENT chose — did too. A
#    forward that dropped any of them would still answer this client with the
#    upstream's own reply, so all three are read off the stub's log, which is
#    what the appview actually saw.
#
#    The fourth claim runs the other way: `atproto-repo-rev` is a response field
#    only the upstream sets, so a client that sees it saw the upstream's own
#    fields relayed back rather than a response this server composed.
CALLS_PRE_WRITE=$(stub_calls "$WORK/stub.log")
client proxy-write "$PORTPX" "$PXACCESS" "$APPVIEW_DID" \
  '/xrpc/app.bsky.notification.updateSeen' \
  '{"seenAt":"2026-09-12T00:00:00.000Z"}' "$STUB_STATUS" '"appview":"stub"' \
  'atproto-repo-rev: 3lstubrev0000' \
  || fail 'case 52: a proxied write did not return the appview answer with the upstream response field relayed back'
grep -F -q 'verb=POST content-type=application/json accept-language=de-DE body={"seenAt":"2026-09-12T00:00:00.000Z"}' \
  "$WORK/stub.log" || {
  cat "$WORK/stub.log" >&2
  fail 'case 52: the appview did not receive the POST body, its content-type and the client'"'"'s accept-language'
}
CALLS_POST_WRITE=$(stub_calls "$WORK/stub.log")
[ "$CALLS_POST_WRITE" -eq $((CALLS_PRE_WRITE + 1)) ] \
  || fail 'case 52: the proxied write did not reach the appview exactly once'

# 53. the header-ABSENT arm: the same read case 44 sends, with no
#    `atproto-proxy` field at all, forwarded to the appview this operator
#    configured. That is the catch-all the official implementation takes when
#    `parseProxyInfo` finds no header, and it is what makes an app that never
#    sends one usable against this server.
CALLS_PRE_DEFAULT=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" "$PXACCESS" '' "$TIMELINE" "$STUB_STATUS" \
  '"lxm":"app.bsky.feed.getTimeline"' \
  || fail 'case 53: a read with no atproto-proxy header was not forwarded to the configured appview'
CALLS_POST_DEFAULT=$(stub_calls "$WORK/stub.log")
[ "$CALLS_POST_DEFAULT" -eq $((CALLS_PRE_DEFAULT + 1)) ] \
  || fail 'case 53: the header-absent read did not reach the appview exactly once'

# 54. THE SECOND AUDIENCE, END TO END. A `chat.bsky.*` read with a header naming
#    the chat DID reaches the CHAT egress proxy and not the appview's, and the
#    credential it arrives with is audienced for the chat service. Both stubs
#    are live and identical apart from their port, so what distinguishes them is
#    the routing and nothing else.
#
#    The appview's call count must not move. That is the half no assertion about
#    the claim set can make: a credential minted for the chat service and handed
#    to the appview's proxy carries a perfectly correct `aud`, so "the right
#    service was named" and "the right service received it" are different
#    claims, and only the second is the confused-deputy defense on this axis.
CALLS_PRE_CHAT=$(stub_calls "$WORK/stub.log")
CHAT_PRE=$(stub_calls "$WORK/chatstub.log")
client proxy-read "$PORTPX" "$PXACCESS" "$CHAT_DID" "$LISTCONVOS" \
  "$STUB_STATUS" '"lxm":"chat.bsky.convo.listConvos"' \
  || fail 'case 54: a read audienced for the second configured service was not proxied'
grep -F -q "call aud=$CHAT_DID lxm=chat.bsky.convo.listConvos iss=$DID" \
  "$WORK/chatstub.log" || {
  cat "$WORK/chatstub.log" >&2
  fail 'case 54: the chat service did not receive a credential naming itself and the requested method'
}
CHAT_POST=$(stub_calls "$WORK/chatstub.log")
[ "$CHAT_POST" -eq $((CHAT_PRE + 1)) ] \
  || fail 'case 54: the chat read did not reach the chat egress proxy exactly once'
CALLS_POST_CHAT=$(stub_calls "$WORK/stub.log")
[ "$CALLS_PRE_CHAT" = "$CALLS_POST_CHAT" ] || {
  cat "$WORK/stub.log" >&2
  fail "case 54: the chat read also reached the APPVIEW ($CALLS_PRE_CHAT -> $CALLS_POST_CHAT calls)"
}

# 55. THE CONVERSE. A timeline read audienced for the appview reaches only the
#    appview. Without it case 54 would be satisfied by a server that sent every
#    forward to the chat proxy, which is the same defect pointing the other way.
CHAT_PRE_TL=$(stub_calls "$WORK/chatstub.log")
CALLS_PRE_TL=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '"lxm":"app.bsky.feed.getTimeline"' \
  || fail 'case 55: a read audienced for the default service was not proxied'
CALLS_POST_TL=$(stub_calls "$WORK/stub.log")
[ "$CALLS_POST_TL" -eq $((CALLS_PRE_TL + 1)) ] \
  || fail 'case 55: the appview read did not reach the appview exactly once'
CHAT_POST_TL=$(stub_calls "$WORK/chatstub.log")
[ "$CHAT_PRE_TL" = "$CHAT_POST_TL" ] || {
  cat "$WORK/chatstub.log" >&2
  fail "case 55: the appview read also reached the CHAT service ($CHAT_PRE_TL -> $CHAT_POST_TL calls)"
}

# 56. A `chat.bsky.*` method with the header naming the APPVIEW goes to the
#    appview. The two axes are independent: the namespace decides whether a
#    method may be forwarded at all and the header decides to whom, so a server
#    that routed on the method's namespace would send this to the chat proxy.
CHAT_PRE_X=$(stub_calls "$WORK/chatstub.log")
CALLS_PRE_X=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" "$PXACCESS" "$APPVIEW_DID" "$LISTCONVOS" \
  "$STUB_STATUS" '"aud":"'"$APPVIEW_DID"'"' \
  || fail 'case 56: a chat.bsky.* method audienced for the appview was not proxied'
CALLS_POST_X=$(stub_calls "$WORK/stub.log")
[ "$CALLS_POST_X" -eq $((CALLS_PRE_X + 1)) ] \
  || fail 'case 56: the appview-audienced chat method did not reach the appview'
CHAT_POST_X=$(stub_calls "$WORK/chatstub.log")
[ "$CHAT_PRE_X" = "$CHAT_POST_X" ] || {
  cat "$WORK/chatstub.log" >&2
  fail "case 56: a chat.bsky.* method was routed by its NAMESPACE rather than by the audience the header named"
}

# 57. an audience NEITHER row holds is still refused with nothing signed, and
#    neither stub is reached. The set grew; it did not stop being a set.
CHAT_PRE_F=$(stub_calls "$WORK/chatstub.log")
CALLS_PRE_F=$(stub_calls "$WORK/stub.log")
client proxy-read "$PORTPX" "$PXACCESS" "$ATTACKER_DID" "$LISTCONVOS" 400 \
  'atproto-proxy names a service this server does not proxy to' \
  || fail 'case 57: a header naming an unconfigured service was not refused'
[ "$CHAT_PRE_F" = "$(stub_calls "$WORK/chatstub.log")" ] \
  || fail 'case 57: a refused request still reached the chat service'
[ "$CALLS_PRE_F" = "$(stub_calls "$WORK/stub.log")" ] \
  || fail 'case 57: a refused request still reached the appview'

# 58. THE CREDENTIAL ITSELF. `com.atproto.server.getServiceAuth` is the same
#    seam pointed the other way: the client asks for the token rather than for
#    a call made with one, and keeps it. The audience asked for is the SECOND
#    configured one, so the answer also says the route grades against the
#    configured SET and not against the default row alone.
#
#    What makes this more than a 200 is the second half: the client spends the
#    token on the chat service directly, and the stub decodes the bearer it was
#    handed and echoes the `aud` and `lxm` it found. Those two values therefore
#    come from the credential's own bytes, read by the party the credential
#    names — which is the only reading of it that is not this implementation
#    grading itself.
#
#    The last assertion is the one the pure cells cannot make: the minted
#    credential must not appear in this server's OWN output. A bearer token in a
#    log is a bearer token anyone who can read the log may spend, and the text
#    to look for is only knowable from the client's side.
CHAT_PRE_SA=$(stub_calls "$WORK/chatstub.log")
SA_OUT=$(client service-auth "$PORTPX" "$PXACCESS" "$CHAT_DID" \
  'chat.bsky.convo.listConvos' "$CHATPORT") \
  || fail 'case 58: getServiceAuth did not yield a credential the chat service could read'
SA_TOKEN=${SA_OUT##*token=}
[ -n "$SA_TOKEN" ] || fail 'case 58: the client reported no minted credential'
case "$SA_TOKEN" in
  *.*.*) ;;
  *) fail 'case 58: what came back is not a compact JWS' ;;
esac
grep -F -q "call aud=$CHAT_DID lxm=chat.bsky.convo.listConvos iss=$DID" \
  "$WORK/chatstub.log" || {
  cat "$WORK/chatstub.log" >&2
  fail 'case 58: the chat service did not read the minted credential as naming itself and the requested method'
}
CHAT_POST_SA=$(stub_calls "$WORK/chatstub.log")
[ "$CHAT_POST_SA" -eq $((CHAT_PRE_SA + 1)) ] \
  || fail 'case 58: the minted credential was not spent on the chat service exactly once'
if grep -F -q "$SA_TOKEN" "$WORK/servepx.err" "$WORK/servepx.out"; then
  fail 'case 58: the minted credential appears in the server'"'"'s own output'
fi
# Reported without the credential in it, for the reason the case exists: this
# transcript is a log too.
echo "SERVICEAUTH: PASS the chat service read back the minted credential's own aud and lxm; ${#SA_TOKEN} characters, absent from the server's output"

# 58a. A REAL BROWSER PREFLIGHT on a proxied route (S-cors-fix, #2938). A
#    browser sends `OPTIONS` with no `Authorization` header before every
#    non-simple call, so this is the exact shape every proxied `app.bsky.*` /
#    `chat.bsky.*` call from the web arrives as. It must be answered 204 with
#    the five CORS headers, and it must not be forwarded.
#
#    It is driven HERE, over the live socket, and not as a `read_routes_
#    all_engines` cell: those call `lib.server_core`'s `handleBytes` directly,
#    which sits BELOW the three shell classifications (`upgradeDecision`,
#    `proxyDecisionFor`, `serviceAuthDecisionFor`) whose ordering is what this
#    fix changed. `proxyDecisionFor` resolves a credential before it looks at
#    the verb, so before the fix this exact request was answered 401 by
#    `admitForwardable` and `handleBytes` was never reached at all — a cell
#    below that seam cannot tell the two behaviors apart.
CALLS_PRE_PF=$(stub_calls "$WORK/stub.log")
CHAT_PRE_PF=$(stub_calls "$WORK/chatstub.log")
client preflight "$PORTPX" '/xrpc/app.bsky.feed.getTimeline' authorization \
  204 authorization \
  || fail 'case 58a: an unauthenticated preflight on a proxied app.bsky route was not answered 204'
client preflight "$PORTPX" '/xrpc/chat.bsky.convo.listConvos' authorization \
  204 authorization \
  || fail 'case 58a: an unauthenticated preflight on a proxied chat.bsky route was not answered 204'
[ "$CALLS_PRE_PF" = "$(stub_calls "$WORK/stub.log")" ] \
  || fail 'case 58a: a preflight was forwarded to the appview'
[ "$CHAT_PRE_PF" = "$(stub_calls "$WORK/chatstub.log")" ] \
  || fail 'case 58a: a preflight was forwarded to the chat service'

# 58b. THE PREFLIGHT VALUE IS CLIENT BYTES. `Access-Control-Request-Headers`
#    reaches this server through `http`'s inbound `validFieldValue`, which
#    admits TAB and every byte above 127; the outbound `validResponseValue`
#    admits only `32..126`. Before this fix the gap was a `panic` in
#    `lib.cors`'s `preflightResponse` — a single TAB byte from an
#    unauthenticated client killed the whole server process, and every
#    subsequent case on that server got nothing at all.
#
#    Both shapes must answer 204 with an EMPTY allow-headers value: the value
#    is dropped whole rather than echoed or stripped, so the answer allows no
#    extra request headers and the browser refuses the real call. The status is
#    asserted together with the value, because a 204 that echoed the bytes back
#    would satisfy a status-only check and is the shape that crashed.
#
#    The case AFTER each is the point: an ordinary request on the SAME server,
#    proving the process is still alive.
client preflight "$PORTPX" '/' tab 204 - \
  || fail 'case 58b: a TAB-bearing preflight was not answered 204 with an empty allow-headers'
client cors-get PREFLIGHTSURVIVEDTAB "$PORTPX" '' '/.well-known/atproto-did' \
  200 || fail 'case 58b: the server did not survive a TAB-bearing preflight'
client preflight "$PORTPX" '/' high 204 - \
  || fail 'case 58b: a high-byte preflight was not answered 204 with an empty allow-headers'
client cors-get PREFLIGHTSURVIVEDHIGH "$PORTPX" '' '/.well-known/atproto-did' \
  200 || fail 'case 58b: the server did not survive a high-byte preflight'
client preflight "$PORTPX" '/' none 204 - \
  || fail 'case 58b: a preflight asking for no headers was not answered 204'

# 58c. ALLOW-ORIGIN ON THE SHELL'S OWN EXITS (S-cors-fix, #2938). Eleven shell
#    responses are built and serialized without ever passing through
#    `lib.server_core`'s `handle`, which is the only thing that appends the
#    header for free. Two of them are graded here: `getServiceAuth`'s 200,
#    this sprint's own new browser-facing route, whose bytes come from
#    `mintedTokenBytes`; and the `ServiceAuthRefused` exit the same route takes
#    with no `Authorization` header. Neither may carry
#    `Access-Control-Allow-Credentials` — that header and `origin: *` are
#    mutually exclusive, and this server never issues the credentialed form.
client cors-get SERVICEAUTHCORS "$PORTPX" "$PXACCESS" \
  "/xrpc/com.atproto.server.getServiceAuth?aud=$CHAT_DID&lxm=chat.bsky.convo.listConvos" \
  200 \
  || fail 'case 58c: the getServiceAuth 200 did not carry the allow-origin header'
client cors-get SERVICEAUTHREFUSEDCORS "$PORTPX" '' \
  "/xrpc/com.atproto.server.getServiceAuth?aud=$CHAT_DID&lxm=chat.bsky.convo.listConvos" \
  401 \
  || fail 'case 58c: the getServiceAuth refusal did not carry the allow-origin header'

# 47. the proxied-read class: one inbound request became one outbound call, so
#    the amplification is metered. Driven over ONE connection (the connections
#    class is charged per connection and its ceiling is lower, so a
#    connection-per-request flood would observe that one instead), followed by a
#    plain read from the SAME identity and a proxied read from a SECOND one —
#    the class has to be independent and per-identity, not merely a lower global
#    number. The count is `maxProxiedCallsPerWindow` (`pds/lib/resource_limits.mdk`)
#    plus one. Every admitted call signs a service token, so the flood takes tens
#    of seconds and starts at the top of a window.
wait_for_window_start
client rl-proxy "$PORTPX" 203.0.113.61 "$PXACCESS" "$APPVIEW_DID" \
  "$TIMELINE" 301 429 \
  || fail 'case 47: the proxied-read class did not refuse at its ceiling'
client rl-req "$PORTPX" 203.0.113.61 1 200 \
  || fail 'case 47: a plain read was refused by the proxied-read ceiling'
client rl-proxy "$PORTPX" 203.0.113.62 "$PXACCESS" "$APPVIEW_DID" \
  "$TIMELINE" 1 "$STUB_STATUS" \
  || fail "case 47: a second identity was refused by the first one's ceiling"

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servepx.err" 'proxy server (post-run)'
require_empty "$WORK/stub.err" 'stub appview'
require_empty "$WORK/chatstub.err" 'stub chat service'

# 46. HEAD-OF-LINE BLOCKING. The outbound call runs on the same cooperative
#    scheduler as the accept loop, so an upstream that accepts and never answers
#    is a denial of service against everything else in flight unless every wait
#    on that call parks. Three things must keep working while one connection is
#    stuck on a silent appview: an open `subscribeRepos` subscription (which must
#    still receive live events, so the writes that produce them must also still
#    be accepted and persisted), an unrelated plain read, and the stalled call
#    itself, which is owed its own answer — a 502 — rather than being held
#    forever.
#
#    The discriminator is the `kill -0`: the unrelated work is required to have
#    completed WHILE the proxied call was still outstanding. A server that
#    serialized them would finish the stalled call first, and that check is what
#    this case would otherwise be unable to distinguish.
"$WORK/appview" stall 0 >"$WORK/stall.out" 2>"$WORK/stall.err" &
STUB_STALL_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_STALL_PID"
STALLPORT=$(wait_for_stub_port "$WORK/stall.out" "$STUB_STALL_PID") || {
  cat "$WORK/stall.err" >&2
  fail 'case 46: the stalling stub appview did not report readiness'
}

DATAHOL="$WORK/data-proxy-stall/data"
mkdir -p "$DATAHOL"
(enter_root "$BOOT" "$DATAHOL" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port "$STALLPORT") \
  >"$WORK/servehol.out" 2>"$WORK/servehol.err" &
SERVER_PID=$!
PORTHOL=$(wait_for_port "$WORK/servehol.out") || {
  cat "$WORK/servehol.err" >&2
  fail 'case 46: the stalled-upstream server did not report readiness'
}
require_empty "$WORK/servehol.err" 'case 46 startup'

HOLLOGIN=$(client login "$PORTHOL" "$HANDLE" "$PASSWORD") \
  || fail 'case 46: login against the stalled-upstream server'
HOLACCESS=${HOLLOGIN%% *}

client proxy-read "$PORTHOL" "$HOLACCESS" "$APPVIEW_DID" "$TIMELINE" 502 '' \
  >"$WORK/stalled.out" 2>&1 &
STALLED_PID=$!
# Long enough for the request to have been received and the outbound connection
# dialed, and far short of the outbound call's own budget.
sleep 0.5

subclient live "$PORTHOL" "$HOLACCESS" "$DID" "$COLLECTION" pxlive \
  || fail 'case 46: a subscription stopped receiving live events while a proxied call was stalled'
client query "$PORTHOL" "$DID" \
  || fail 'case 46: an unrelated read was not answered while a proxied call was stalled'

kill -0 "$STALLED_PID" 2>/dev/null || {
  cat "$WORK/stalled.out" >&2
  fail 'case 46: the stalled proxied call had already finished, so nothing was proven about what runs alongside one — either the server serialized them, or the unrelated work took longer than the outbound silence budget'
}
wait "$STALLED_PID" || {
  cat "$WORK/stalled.out" >&2
  fail 'case 46: a stalled upstream was not answered 502'
}
# Its own graded line, which went to a file rather than this transcript because
# it was driven in the background. Printed here so the run reads in order.
cat "$WORK/stalled.out"

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servehol.err" 'case 46 (post-run)'

# 46a. AN UPSTREAM THAT ANSWERS AND DOES NOT CLOSE (#3097). Case 46's upstream
#    never answers and its 502 is correct. This one answers COMPLETELY and then
#    holds the socket open, which is what the first live deployment's egress
#    proxy did on roughly one proxied read in three hundred. A reader whose only
#    terminator is the peer's close cannot tell those two upstreams apart: it
#    spends the whole outbound silence budget waiting on a response already in
#    its own buffer, and the client is answered 502 over an appview answer that
#    arrived seconds earlier.
#
#    Graded on the STATUS the client sees — the stub's own, not a 502 — so no
#    timing threshold has to be chosen for a box under unknown load.
"$WORK/appview" linger 0 "$WORK/linger.log" "$STUB_STATUS" \
  >"$WORK/linger.out" 2>"$WORK/linger.err" &
STUB_LINGER_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_LINGER_PID"
LINGERPORT=$(wait_for_stub_port "$WORK/linger.out" "$STUB_LINGER_PID") || {
  cat "$WORK/linger.err" >&2
  fail 'case 46a: the lingering stub appview did not report readiness'
}

DATALNG="$WORK/data-proxy-linger/data"
mkdir -p "$DATALNG"
(enter_root "$BOOT" "$DATALNG" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port "$LINGERPORT") \
  >"$WORK/servelng.out" 2>"$WORK/servelng.err" &
SERVER_PID=$!
PORTLNG=$(wait_for_port "$WORK/servelng.out") || {
  cat "$WORK/servelng.err" >&2
  fail 'case 46a: the lingering-upstream server did not report readiness'
}
require_empty "$WORK/servelng.err" 'case 46a startup'

LNGLOGIN=$(client login "$PORTLNG" "$HANDLE" "$PASSWORD") \
  || fail 'case 46a: login against the lingering-upstream server'
LNGACCESS=${LNGLOGIN%% *}

client proxy-read "$PORTLNG" "$LNGACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '"appview":"stub"' \
  || fail 'case 46a: an upstream that answered and did not close was not relayed to the client'
grep -F -q "call aud=$APPVIEW_DID lxm=app.bsky.feed.getTimeline iss=$DID" \
  "$WORK/linger.log" || {
  cat "$WORK/linger.log" >&2
  fail 'case 46a: the lingering upstream never saw the forwarded call'
}

# A SECOND call over a second connection: a reader that stops at a response's
# end must leave nothing behind it, and a first call that succeeded by
# abandoning its connection would be this same defect wearing a success.
client proxy-read "$PORTLNG" "$LNGACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '"appview":"stub"' \
  || fail 'case 46a: a second proxied read against the same lingering upstream was not relayed'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servelng.err" 'case 46a (post-run)'

# ── eighth data dir: a proxy that cannot be reached at all (F3) ───────────
# Case 46's upstream ACCEPTS and then says nothing, so the PDS's own connect
# completed and only its reads had to park. The dial itself is the other half,
# and a worse one: a loopback listener whose accept queue is FULL does not
# refuse a dial - the kernel drops the handshake and `connect(2)` waits on SYN
# retries for minutes - so a blocking connect wedges the one thread this
# scheduler has, taking every unrelated request and every open subscription
# with it. The `deaf` stub mode manufactures exactly that state and says so on
# stdout once it holds.
"$WORK/appview" deaf 0 >"$WORK/deaf.out" 2>"$WORK/deaf.err" &
STUB_DEAF_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_DEAF_PID"
DEAFPORT=$(wait_for_stub_port "$WORK/deaf.out" "$STUB_DEAF_PID") || {
  cat "$WORK/deaf.err" >&2
  fail 'case 50: the deaf stub appview did not report readiness'
}
# Readiness is the LISTEN; the queue is full a moment later. Pointing a server
# at the port before that line appears would grade a dial that completed.
i=0
while [ "$i" -lt 200 ]; do
  if grep -F 'appview-stub: accept queue full' "$WORK/deaf.out" >/dev/null 2>&1
  then
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
grep -F -q 'appview-stub: accept queue full' "$WORK/deaf.out" || {
  cat "$WORK/deaf.out" "$WORK/deaf.err" >&2
  fail 'case 50: the deaf stub never filled its own accept queue'
}

DATADEAF="$WORK/data-proxy-deaf/data"
mkdir -p "$DATADEAF"
(enter_root "$BOOT" "$DATADEAF" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port "$DEAFPORT") \
  >"$WORK/servedeaf.out" 2>"$WORK/servedeaf.err" &
SERVER_PID=$!
PORTDEAF=$(wait_for_port "$WORK/servedeaf.out") || {
  cat "$WORK/servedeaf.err" >&2
  fail 'case 50: the unreachable-proxy server did not report readiness'
}
require_empty "$WORK/servedeaf.err" 'case 50 startup'

DEAFLOGIN=$(client login "$PORTDEAF" "$HANDLE" "$PASSWORD") \
  || fail 'case 50: login against the unreachable-proxy server'
DEAFACCESS=${DEAFLOGIN%% *}

# 50. THE CONNECT PARKS. One proxied read is left stuck mid-handshake while an
#    unrelated plain read is asked for and answered, and the stuck call is then
#    owed its own answer - a 502 once its connect budget runs out, not a
#    connection held until the inbound lifecycle gives up.
#
#    The `kill -0` is the discriminator, as in case 46: the unrelated read has
#    to have been answered WHILE the dial was still outstanding. A server whose
#    connect blocked the thread would answer it only after the dial finished,
#    and nothing else here could tell the two apart.
client proxy-read "$PORTDEAF" "$DEAFACCESS" "$APPVIEW_DID" "$TIMELINE" 502 '' \
  >"$WORK/deafstalled.out" 2>&1 &
DEAF_STALLED_PID=$!
# Long enough for the request to have been received and the dial started, and
# far short of the outbound connect budget.
sleep 0.5

client query "$PORTDEAF" "$DID" \
  || fail 'case 50: an unrelated read was not answered while a proxied call was stuck connecting'

kill -0 "$DEAF_STALLED_PID" 2>/dev/null || {
  cat "$WORK/deafstalled.out" >&2
  fail 'case 50: the stuck proxied call had already finished, so nothing was proven about what runs alongside one - either the server serialized them, or the unrelated read took longer than the outbound connect budget'
}
wait "$DEAF_STALLED_PID" || {
  cat "$WORK/deafstalled.out" >&2
  fail 'case 50: a proxied call to an unreachable proxy was not answered 502'
}
# Its own graded line, which went to a file rather than this transcript because
# it was driven in the background. Printed here so the run reads in order.
cat "$WORK/deafstalled.out"

# 51. THE AMPLIFICATION CEILING. One in-flight proxied call accumulates its
#    upstream response in a `Vector Int` - a tagged word per logical byte - so
#    `maxHttpClientWireBytes` bounds one call's buffer at about six megabytes
#    of logical bytes and an order of magnitude more of resident memory. What
#    bounds the NUMBER of them is `maxConcurrentProxiedCalls`
#    (`pds/shell/server.mdk`), which this case reads as the literal 8 below:
#    eight dials are left stuck against the deaf proxy, so no ninth call can be
#    admitted while they hold their slots.
#
#    What the ninth gets is the ADMISSION QUEUE's answer, not the ceiling's
#    (#3100): it waits, and it is refused only because these eight hold their
#    slots for the whole of a connect budget that outlasts `proxyQueueWait`.
#    That is why this case proves the ceiling and case 51c proves the refusal -
#    a call refused HERE has spent the queue's deadline first, and this case
#    cannot tell a queue that refuses promptly from one that never admits.
#
#    Graded on the error CODE and not just the status: 503 is also what the
#    subscription ceiling answers, and a status-only assertion could not tell
#    which ceiling fired. An ordinary read is asked for alongside it, because a
#    ceiling on proxied calls that refused unrelated traffic would be an outage
#    rather than a bound.
PROXY_CEILING=8
i=1
CEILING_PIDS=""
while [ "$i" -le "$PROXY_CEILING" ]; do
  client proxy-read "$PORTDEAF" "$DEAFACCESS" "$APPVIEW_DID" "$TIMELINE" 502 '' \
    >"$WORK/ceiling.$i.out" 2>&1 &
  CEILING_PIDS="$CEILING_PIDS $!"
  i=$((i + 1))
done
# Every one of the eight has to be IN FLIGHT before the ninth is sent - each
# holds its slot for the whole of its connect budget, so a second is ample.
sleep 1

client proxy-read "$PORTDEAF" "$DEAFACCESS" "$APPVIEW_DID" "$TIMELINE" 503 \
  ProxyLimitExceeded \
  || fail 'case 51: a proxied read past the concurrency ceiling was not refused 503 ProxyLimitExceeded'
client query "$PORTDEAF" "$DID" \
  || fail 'case 51: an ordinary read was refused by the proxied-call ceiling'

for pid in $CEILING_PIDS; do
  wait "$pid" || {
    cat "$WORK"/ceiling.*.out >&2
    fail 'case 51: one of the eight in-flight proxied calls was not answered 502'
  }
done
# The eight graded lines, driven in the background like case 50's.
cat "$WORK"/ceiling.*.out

# The slots the eight held are given back, so the ceiling bounds what is in
# flight and not what has ever been sent: a call made after they finish is
# forwarded like any other and answered 502 by the same deaf proxy.
client proxy-read "$PORTDEAF" "$DEAFACCESS" "$APPVIEW_DID" "$TIMELINE" 502 '' \
  || fail 'case 51: the ceiling did not give its slots back - a later proxied call was still refused'

# 51c. OVERLOAD IS STILL REFUSED, AND REFUSED PROMPTLY (#3100). The admission
#    queue turns a legitimate burst into latency; it must NOT turn genuine
#    overload into latency too, or the 503 has been moved rather than removed.
#    `proxy-overload` leaves the ceiling AND the whole queue outstanding - 8 in
#    flight and 16 waiting, all of them against this same deaf proxy - and then
#    asks for three more reads, one at a time, timing each.
#
#    The 300ms budget is the discriminator and is the whole case. A call
#    refused past a FULL queue costs nothing but the decision, while a call
#    that got INTO the queue waits `proxyQueueWait` - 2s - before being
#    refused, and the two are indistinguishable on status and error code alike.
#    A change that simply admitted everything would pass case 51b and fail
#    here; a queue that made every refusal wait out its deadline would pass
#    every status assertion in this file and fail here too.
client proxy-overload "$PORTDEAF" "$DEAFACCESS" "$APPVIEW_DID" "$TIMELINE" \
  24 3 300 \
  || fail 'case 51c: a proxied read past the ceiling AND a full admission queue was not refused 503 ProxyLimitExceeded promptly'
client query "$PORTDEAF" "$DID" \
  || fail 'case 51c: an ordinary read was refused while the admission queue was full'
# The 24 calls 51c left outstanding are still spending their own budgets: the
# queued ones until `proxyQueueWait`, the dialling ones until the connect
# budget. Let them all land before this server is taken down, so that what its
# stderr is graded on below is a server that finished its work rather than one
# interrupted in the middle of it.
sleep 6

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servedeaf.err" 'case 50/51 (post-run)'
require_empty "$WORK/deaf.err" 'deaf stub appview'
kill "$STUB_DEAF_PID" 2>/dev/null || true
wait "$STUB_DEAF_PID" 2>/dev/null || true

# ── a dedicated data dir: the egress byte budget (#3264) ──────────────────
# Case 51 bounds how MANY proxied calls are in flight; this one bounds how many
# BYTES of upstream answer they hold between them. A call is charged a whole
# `maxInFlightEgressBytes` (`pds/lib/resource_limits.mdk`) once its answer
# passes `maxUnchargedEgressBytes` (256 KiB), so the budget holds ONE large
# answer at a time. The stub runs in `bulk` mode: it holds two calls, sends
# each 272 KiB of a 384 KiB answer - past the allowance, so both must be
# charged - the first a moment before the second, and then keeps both open a
# byte at a time for seven seconds before finishing them.
"$WORK/appview" bulk 0 "$WORK/bulk.log" "$STUB_STATUS" 2 393216 278528 7000 \
  >"$WORK/bulk.out" 2>"$WORK/bulk.err" &
STUB_BULK_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_BULK_PID"
BULKPORT=$(wait_for_stub_port "$WORK/bulk.out" "$STUB_BULK_PID") || {
  cat "$WORK/bulk.err" >&2
  fail 'case 51d: the bulk stub appview did not report readiness'
}

DATABULK="$WORK/data-proxy-bulk/data"
mkdir -p "$DATABULK"
(enter_root "$BOOT" "$DATABULK" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port "$BULKPORT") \
  >"$WORK/servebulk.out" 2>"$WORK/servebulk.err" &
SERVER_PID=$!
PORTBULK=$(wait_for_port "$WORK/servebulk.out") || {
  cat "$WORK/servebulk.err" >&2
  fail 'case 51d: the egress-budget server did not report readiness'
}
require_empty "$WORK/servebulk.err" 'case 51d startup'

BULKLOGIN=$(client login "$PORTBULK" "$HANDLE" "$PASSWORD") \
  || fail 'case 51d: login against the egress-budget server'
BULKACCESS=${BULKLOGIN%% *}

# 51d. THE EGRESS BYTE BUDGET. Two large answers are in flight together and
#    only one fits: the first call is charged and relayed in full, and the
#    second waits `egressQueueWait` (5s) for headroom that the first never
#    gives back in time, so it is refused `503 ProxyEgressLimitExceeded`. An
#    ordinary read is answered while both are held, and a large call made after
#    the first has finished is charged and relayed like any other.
#
#    The timing is what makes the refusal the budget's. The stub keeps the
#    first answer arriving a byte every half second, so it is never silent
#    long enough for the PDS's own read budgets to end it, and holds it for
#    seven seconds - two past the second call's wait and two short of the
#    first call's ten-second upstream deadline. A PDS that charged nothing
#    would read both answers to the end and relay the second as 203; one that
#    refused on the call COUNT would answer `ProxyLimitExceeded`, which is why
#    the code is graded and not only the status. The `kill -0` proves the first
#    call still held its charge when the second was refused: had it already
#    finished, the second would have been owed headroom and not a refusal.
#
#    The later call is the release. It is charged exactly as the first was, so
#    a charge the first call never gave back would leave it no headroom and it
#    would be refused after its own wait instead of relayed.
client proxy-read "$PORTBULK" "$BULKACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '' >"$WORK/bulkfirst.out" 2>&1 &
BULK_FIRST_PID=$!
# The stub holds its first call until the second arrives, so the first has to
# have been forwarded - and its dial made - before the second is sent.
sleep 0.5
client proxy-read "$PORTBULK" "$BULKACCESS" "$APPVIEW_DID" "$TIMELINE" 503 \
  ProxyEgressLimitExceeded >"$WORK/bulksecond.out" 2>&1 &
BULK_SECOND_PID=$!
# Long enough for both prefixes to have been sent and read, and far short of
# the second call's wait.
sleep 1

client query "$PORTBULK" "$DID" \
  || fail 'case 51d: an ordinary read was not answered while two large proxied answers were in flight'

wait "$BULK_SECOND_PID" || {
  cat "$WORK/bulksecond.out" >&2
  fail 'case 51d: a second large proxied answer past the egress budget was not refused 503 ProxyEgressLimitExceeded'
}
kill -0 "$BULK_FIRST_PID" 2>/dev/null || {
  cat "$WORK/bulkfirst.out" >&2
  fail 'case 51d: the first large proxied call had already finished when the second was refused, so the refusal was not the budget holding one answer in flight'
}
wait "$BULK_FIRST_PID" || {
  cat "$WORK/bulkfirst.out" >&2
  fail 'case 51d: the large proxied answer that held the egress budget was not relayed'
}
cat "$WORK/bulkfirst.out" "$WORK/bulksecond.out"

client proxy-read "$PORTBULK" "$BULKACCESS" "$APPVIEW_DID" "$TIMELINE" \
  "$STUB_STATUS" '' \
  || fail 'case 51d: the egress budget was not given back - a later large proxied answer was refused'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servebulk.err" 'case 51d (post-run)'
require_empty "$WORK/bulk.err" 'bulk stub appview'
kill "$STUB_BULK_PID" 2>/dev/null || true
wait "$STUB_BULK_PID" 2>/dev/null || true

# ── tenth data dir: the admission queue (#3100) ───────────────────────────
# The client this server exists for fans out more proxied reads on a cold start
# than the in-flight ceiling admits - ten measured against a ceiling of eight -
# so a ceiling that refused the excess outright rendered part of a healthy
# app's first screen as an error. Case 51b is that fan-out.
#
# The stub runs in `batch` mode with the ceiling as its count: it answers none
# of the first eight calls until all eight have arrived. That is what makes the
# concurrency this case's own rather than the scheduler's - an upstream that
# answered as it went would let the server finish one call before the next was
# made, and twelve reads could be served with three ever outstanding, which
# looks identical from the client and proves nothing about a ceiling of eight.
"$WORK/appview" batch 0 "$WORK/queue.log" "$STUB_STATUS" 8 \
  >"$WORK/queue.out" 2>"$WORK/queue.err" &
STUB_QUEUE_PID=$!
STUB_PIDS="$STUB_PIDS $STUB_QUEUE_PID"
QUEUEPORT=$(wait_for_stub_port "$WORK/queue.out" "$STUB_QUEUE_PID") || {
  cat "$WORK/queue.err" >&2
  fail 'case 51b: the batching stub appview did not report readiness'
}

DATAQUEUE="$WORK/data-proxy-queue/data"
mkdir -p "$DATAQUEUE"
(enter_root "$BOOT" "$DATAQUEUE" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init \
  --appview-did "$APPVIEW_DID" --egress-port "$QUEUEPORT") \
  >"$WORK/servequeue.out" 2>"$WORK/servequeue.err" &
SERVER_PID=$!
PORTQUEUE=$(wait_for_port "$WORK/servequeue.out") || {
  cat "$WORK/servequeue.err" >&2
  fail 'case 51b: the admission-queue server did not report readiness'
}
require_empty "$WORK/servequeue.err" 'case 51b startup'

QUEUELOGIN=$(client login "$PORTQUEUE" "$HANDLE" "$PASSWORD") \
  || fail 'case 51b: login against the admission-queue server'
QUEUEACCESS=${QUEUELOGIN%% *}

# 51b. TWELVE AT ONCE, ALL OF THEM SERVED. Every request is sent before any
#    answer is read, so the server holds all twelve and its own admission
#    decision - not this client's pacing - settles how many are served. Four of
#    them are past the ceiling and must wait for a slot rather than be refused.
#
#    Graded on the UPSTREAM's status (203) and not on 200, so a server that
#    composed an answer of its own around a forwarded body is not counted as
#    having served the call. Before the queue existed this case read
#    `203=8 503=4`.
client proxy-fanout "$PORTQUEUE" "$QUEUEACCESS" "$APPVIEW_DID" "$TIMELINE" \
  12 "$STUB_STATUS" 12 \
  || fail 'case 51b: a twelve-call fan-out was not served in full - a burst past the in-flight ceiling was refused instead of queued'
client query "$PORTQUEUE" "$DID" \
  || fail 'case 51b: an ordinary read was refused after the fan-out'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servequeue.err" 'case 51b (post-run)'
require_empty "$WORK/queue.err" 'batching stub appview'
kill "$STUB_QUEUE_PID" 2>/dev/null || true
wait "$STUB_QUEUE_PID" 2>/dev/null || true

# ── eighth and ninth data dirs: requestCrawl (S-crawl-routes) ─────────────
# The outbound half of discovery: an unauthenticated POST announcing this
# server's own hostname to a configured relay, fired once at startup,
# best-effort. Case 48 proves what it sends when the relay is there; case 49
# proves startup and ordinary service survive when it isn't.

"$WORK/crawlstub" 0 "$WORK/crawl.log" 200 \
  >"$WORK/crawl.out" 2>"$WORK/crawl.err" &
CRAWL_STUB_PID=$!
STUB_PIDS="$STUB_PIDS $CRAWL_STUB_PID"
CRAWLPORT=$(wait_for_crawl_stub_port "$WORK/crawl.out" "$CRAWL_STUB_PID") || {
  cat "$WORK/crawl.err" >&2
  fail 'the stub relay did not report readiness'
}

DATACRAWL="$WORK/data-crawl/data"
mkdir -p "$DATACRAWL"
(enter_root "$BOOT" "$DATACRAWL" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --relay-port "$CRAWLPORT") \
  >"$WORK/servecrawl.out" 2>"$WORK/servecrawl.err" &
SERVER_PID=$!
PORTCRAWL=$(wait_for_port "$WORK/servecrawl.out") || {
  cat "$WORK/servecrawl.err" >&2
  fail 'case 48: the crawl-announcing server did not report readiness'
}
require_empty "$WORK/servecrawl.err" 'case 48 startup'

# 48. the announce itself: a POST to requestCrawl naming this server's own
#    hostname, with NO authorization header — the reference implementation
#    sends this call unauthenticated, and the stub relay sees it as such. The
#    announce is fired in the background at startup, so give it a moment to
#    land before grading the stub's log.
i=0
while [ "$i" -lt 100 ]; do
  if grep -F -q 'call method=POST target=/xrpc/com.atproto.sync.requestCrawl' \
    "$WORK/crawl.log" 2>/dev/null
  then
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
grep -F -q "call method=POST target=/xrpc/com.atproto.sync.requestCrawl hostname=$HOSTNAME authorization=absent" \
  "$WORK/crawl.log" || {
  cat "$WORK/crawl.log" >&2
  fail "case 48: the stub relay did not see an unauthenticated requestCrawl naming this server's own hostname"
}
client query "$PORTCRAWL" "$DID" \
  || fail 'case 48: the server did not still answer an ordinary request'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servecrawl.err" 'case 48 (post-run)'
kill "$CRAWL_STUB_PID" 2>/dev/null || true
wait "$CRAWL_STUB_PID" 2>/dev/null || true

# 49. the relay is unreachable: startup still succeeds and the server still
#    answers ordinary requests. A throwaway stub reserves a port and exits,
#    exactly the shape `crawl_stub_main.mdk`'s own header describes — no
#    driver mode is needed for "unreachable", only a port nothing is
#    listening on when the announce dials it.
"$WORK/crawlstub" 0 "$WORK/crawl_dead.log" 200 \
  >"$WORK/crawl_dead.out" 2>"$WORK/crawl_dead.err" &
DEAD_STUB_PID=$!
DEADPORT=$(wait_for_crawl_stub_port "$WORK/crawl_dead.out" "$DEAD_STUB_PID") || {
  cat "$WORK/crawl_dead.err" >&2
  fail 'the throwaway stub relay did not report readiness'
}
kill "$DEAD_STUB_PID" 2>/dev/null || true
wait "$DEAD_STUB_PID" 2>/dev/null || true

DATANOCRAWL="$WORK/data-crawl-unreachable/data"
mkdir -p "$DATANOCRAWL"
(enter_root "$BOOT" "$DATANOCRAWL" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --relay-port "$DEADPORT") \
  >"$WORK/servenocrawl.out" 2>"$WORK/servenocrawl.err" &
SERVER_PID=$!
PORTNOCRAWL=$(wait_for_port "$WORK/servenocrawl.out") || {
  cat "$WORK/servenocrawl.err" >&2
  fail 'case 49: startup with an unreachable relay did not succeed'
}
client query "$PORTNOCRAWL" "$DID" \
  || fail 'case 49: the server did not still answer an ordinary request with the relay unreachable'

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/stall.err" 'stalling stub appview'

# 59. `pdsd --version` reports the build it is running. The build above passed
#    --stamp-build, so the three provenance externs read real strings and the
#    version line carries them; without the flag the same binary reports the
#    bare `pdsd 0.1.0`, which is what makes this a test of the stamp rather
#    than of the version constant. The date half is asserted by shape (it is
#    always derivable); the commit half is asserted against THIS checkout's own
#    short hash, and only when git can name one, so a tree with no usable `.git`
#    still grades the rest rather than reddening on its own environment.
VERSION_LINE=$("$WORK/pdsd" --version) \
  || fail 'case 59: pdsd --version exited nonzero'
printf '%s\n' "$VERSION_LINE" \
  | grep -Eq '^pdsd 0\.1\.0 \(.*built [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$' \
  || fail "case 59: pdsd --version carries no build stamp: $VERSION_LINE"
# Seven characters, not `--short`: git widens the abbreviation when the object
# store makes seven ambiguous, and the stamp and this check can disagree on that.
STAMP_COMMIT=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null | cut -c1-7 || true)
if [ -n "$STAMP_COMMIT" ]; then
  # Substring, not equality: a modified tree stamps `<short>-dirty`.
  printf '%s\n' "$VERSION_LINE" | grep -Fq "$STAMP_COMMIT" \
    || fail "case 59: pdsd --version names no commit ($STAMP_COMMIT): $VERSION_LINE"
fi

# 60. the periodic stats line (S-stats-line, #2966): active/un-framed
#    connections, open subscriptions, the account repo's revision, and
#    blocks/blobs already on disk. `--stats-interval-ms` shortens the
#    interval so this case does not wait the 60s default.
DATASTATS="$WORK/data-stats/data"
mkdir -p "$DATASTATS"
(enter_root "$BOOT" "$DATASTATS" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --stats-interval-ms 200) \
  >"$WORK/servestats.out" 2>"$WORK/servestats.err" &
SERVER_PID=$!
PORTSTATS=$(wait_for_port "$WORK/servestats.out") || {
  cat "$WORK/servestats.err" >&2
  fail 'case 60: the stats-line server did not report readiness'
}
require_empty "$WORK/servestats.err" 'case 60 startup'
client query "$PORTSTATS" "$DID" \
  || fail 'case 60: the stats-line server did not answer an ordinary request'

# A freshly-`--init`ed server has zero blobs on disk, which exercises
# `blobFileCount`'s walk only on an empty directory. Uploading a couple of
# blobs here — through the real socket, the same path case 4b uses — drives
# that walk over actual shards and leaves, including its `Err _ => ()`
# drop-the-line arm, before the stats line is read below.
STATSLOGIN=$(client login "$PORTSTATS" "$HANDLE" "$PASSWORD") \
  || fail 'case 60: login on the stats-line server'
STATSTOKEN=${STATSLOGIN%% *}
STATS_BLOB_CID=$(
  client upload-blob "$PORTSTATS" "$STATSTOKEN" "$BLOB_MIME" "$BLOB_TEXT"
) || fail 'case 60: uploadBlob on the stats-line server'
[ -n "$STATS_BLOB_CID" ] \
  || fail 'case 60: uploadBlob on the stats-line server returned an empty CID'
STATS_BLOB2_CID=$(
  client upload-blob "$PORTSTATS" "$STATSTOKEN" "$BLOB2_MIME" "$BLOB2_TEXT"
) || fail 'case 60: second uploadBlob on the stats-line server'
[ -n "$STATS_BLOB2_CID" ] \
  || fail 'case 60: second uploadBlob on the stats-line server returned an empty CID'

# Waits for an account line with a NONZERO blobs field specifically, not merely
# a well-shaped one: the very first tick fires before the two uploads above
# necessarily land, so a shape-only wait can break on that earlier line and
# read it back as "no stats line yet" instead of "blobs not caught up yet".
i=0
while [ "$i" -lt 100 ]; do
  if grep -Eq '^serve: stats account did=\S+ rev=\S+ blocks=[0-9]+ blobs=[1-9][0-9]*$' \
    "$WORK/servestats.out"
  then
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
STATS_LINE=$(grep -E '^serve: stats active=' "$WORK/servestats.out" | tail -1)
[ -n "$STATS_LINE" ] || {
  cat "$WORK/servestats.out" >&2
  fail 'case 60: no stats line was emitted within 10s'
}
printf '%s\n' "$STATS_LINE" \
  | grep -Eq '^serve: stats active=[0-9]+ unframed=[0-9]+ subscriptions=[0-9]+ accounts=1$' \
  || fail "case 60: stats line missing an expected field: $STATS_LINE"
# One account line per hosted account, naming its DID; the server line carries
# no per-repository field.
ACCOUNT_LINE=$(grep -E '^serve: stats account ' "$WORK/servestats.out" | tail -1)
[ -n "$ACCOUNT_LINE" ] || {
  cat "$WORK/servestats.out" >&2
  fail 'case 60: no per-account stats line was emitted within 10s'
}
printf '%s\n' "$ACCOUNT_LINE" \
  | grep -Eq '^serve: stats account did=\S+ rev=\S+ blocks=[0-9]+ blobs=[0-9]+$' \
  || fail "case 60: account stats line missing an expected field: $ACCOUNT_LINE"
printf '%s\n' "$ACCOUNT_LINE" | grep -Fq " did=$DID " \
  || fail "case 60: account stats line does not name the account $DID: $ACCOUNT_LINE"
printf '%s\n' "$ACCOUNT_LINE" | grep -Fq ' rev=- ' \
  && fail "case 60: a configured account repo's stats line carries no revision: $ACCOUNT_LINE"
printf '%s\n' "$ACCOUNT_LINE" | grep -Eq ' blocks=0 ' \
  && fail "case 60: a freshly initialized repository's stats line reports zero blocks: $ACCOUNT_LINE"
printf '%s\n' "$ACCOUNT_LINE" | grep -Eq ' blobs=0$' \
  && fail "case 60: a repo with two uploaded blobs on disk reports zero blobs: $ACCOUNT_LINE"

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servestats.err" 'case 60 (post-run)'

# ── a dedicated data dir: one writer per directory (#3059) ────────────────
# Two servers over one data directory delete each other's work: each start
# sweeps every file under `.staging`, and a file there means residue from a
# prior crash only while no OTHER process is between a write and its `rename`.
# `pds/shell/dirlock.mdk` is what makes that window exclusive, and these four
# cases grade the three states it can be in — held, abandoned, and abandoned
# with a half-finished event-log append still owed.

DATALOCK="$WORK/data-lock/data"
mkdir -p "$DATALOCK"
(enter_root "$BOOT" "$DATALOCK" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/servelock.out" 2>"$WORK/servelock.err" &
SERVER_PID=$!
PORTLOCK=$(wait_for_port "$WORK/servelock.out") || {
  cat "$WORK/servelock.err" >&2
  fail 'case 61: the lock-holding server did not report readiness'
}
require_empty "$WORK/servelock.err" 'case 61 startup'
grep -Fq 'serve: data directory lock: acquired' "$WORK/servelock.out" \
  || fail 'case 61: the holder did not report taking the lock'
client query "$PORTLOCK" "$DID" \
  || fail 'case 61: the lock-holding server did not answer an ordinary request'

# 61. a second process against a LIVE data directory is refused, and refused
#    BEFORE the sweep that would destroy what it was refused for. The file
#    planted below is what a promotion the live server has in flight looks
#    like on disk; that it is STILL THERE afterwards is the ordering claim,
#    which the exit status on its own would not make.
mkdir -p "$DATALOCK/accounts/$DID/blocks/.staging"
printf 'in-flight\n' > "$DATALOCK/accounts/$DID/blocks/.staging/inflight"
# `run_until_exit` binds $SERVER_PID to the process it runs, so the live
# holder's pid is saved across it the way case 4f saves the main instance's.
LOCK_HOLDER_PID="$SERVER_PID"
run_until_exit "$RUN" "$DATALOCK" "$WORK/serve61.out" "$WORK/serve61.err" \
  --hostname "$HOSTNAME" \
  --port 0
SERVER_PID="$LOCK_HOLDER_PID"
[ "$RC" -ne 0 ] \
  || fail 'case 61: a second process over a live data directory was accepted'
grep -Fq 'is already locked by another process' "$WORK/serve61.err" \
  || fail 'case 61: the refusal did not name the lock'
grep -Fq -e '--force-lock' "$WORK/serve61.err" \
  || fail 'case 61: the refusal did not name the remedy'
[ -f "$DATALOCK/accounts/$DID/blocks/.staging/inflight" ] \
  || fail "case 61: the refused process swept the live holder's staged file"
if grep -F 'serve: listening on' "$WORK/serve61.out" >/dev/null 2>&1; then
  fail 'case 61: the refused process bound a listener'
fi
# The live holder is still serving, which is what makes the refusal above a
# refusal of the SECOND process rather than of both.
client query "$PORTLOCK" "$DID" \
  || fail 'case 61: the lock holder stopped answering after refusing a rival'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/servelock.err" 'case 61 (post-run)'

# 62. a `mkdir` lock is not released by a process that is killed, so the lock
#    the holder above left behind is still there and still freshly beaten.
#    `--force-lock` is the documented remedy for an operator who knows it is
#    gone: it takes the lock without waiting the stale window out. The residue
#    planted in case 61 is gone afterwards, which is how this case proves the
#    run went PAST the sweep rather than merely past the lock.
[ -d "$DATALOCK/.lock" ] \
  || fail 'case 62: a killed holder released its lock, so nothing is being tested'
(enter_root "$RUN" "$DATALOCK" && exec "$WORK/pdsd" \
  --hostname "$HOSTNAME" \
  --port 0 --force-lock) \
  >"$WORK/serve62.out" 2>"$WORK/serve62.err" &
SERVER_PID=$!
PORT62=$(wait_for_port "$WORK/serve62.out") || {
  cat "$WORK/serve62.err" >&2
  fail 'case 62: --force-lock did not get past a lock its holder had left behind'
}
require_empty "$WORK/serve62.err" 'case 62 startup'
grep -Fq 'serve: data directory lock: taken with --force-lock' "$WORK/serve62.out" \
  || fail 'case 62: the run did not report forcing the lock'
[ ! -e "$DATALOCK/accounts/$DID/blocks/.staging/inflight" ] \
  || fail 'case 62: the run that took the lock never reached the sweep'
client query "$PORT62" "$DID" \
  || fail 'case 62: the server that forced the lock did not answer a request'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve62.err" 'case 62 (post-run)'

# 63. and with NO flag at all: a lock whose heartbeat has stopped is reclaimed
#    on its own. This is the ordinary restart — a supervisor that had to pass
#    a flag after every kill would be an operator trained to always pass it,
#    which is a lock nobody has.
(enter_root "$RUN" "$DATALOCK" && exec "$WORK/pdsd" \
  --hostname "$HOSTNAME" \
  --port 0) \
  >"$WORK/serve63.out" 2>"$WORK/serve63.err" &
SERVER_PID=$!
PORT63=$(wait_for_port "$WORK/serve63.out") || {
  cat "$WORK/serve63.err" >&2
  fail 'case 63: a restart over a lock left by a killed process never started'
}
require_empty "$WORK/serve63.err" 'case 63 startup'
grep -Fq 'serve: data directory lock: reclaimed after' "$WORK/serve63.out" \
  || fail 'case 63: the restart did not report reclaiming an abandoned lock'
client query "$PORT63" "$DID" \
  || fail 'case 63: the server that reclaimed the lock did not answer a request'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve63.err" 'case 63 (post-run)'

# 64. the startup ORDER the genesis guard depends on, graded rather than
#    documented (F5). A process that died between promoting an event's own
#    file and moving the last-promoted pointer leaves the staged copy behind
#    and the pointer where it stood — here, reconstructed by hand from the log
#    this directory already holds. `configure` plans the genesis events
#    against the log's next sequence as recovery WILL leave it, and applies the
#    recovery BEFORE it emits any of them; only so is this a start rather than
#    a refusal. Planned against the pointer as it stands, the log holds an
#    entry numbered at or past the next sequence, which the genesis plan's
#    lost-pointer refusal (`planAccountsGenesis`) refuses; emitted before the
#    recovery, the staged entry is refused outright.
LOCK_LAST_ENTRY=$(ls -1 "$DATALOCK/events/entries" | tail -1)
[ -n "$LOCK_LAST_ENTRY" ] \
  || fail 'case 64: the event log holds no promoted entry to interrupt'
LOCK_ENTRIES_BEFORE=$(ls -1 "$DATALOCK/events/entries" | wc -l)
cp "$DATALOCK/events/entries/$LOCK_LAST_ENTRY" "$DATALOCK/events/.staged"
rm -f "$DATALOCK/events/.last"
(enter_root "$RUN" "$DATALOCK" && exec "$WORK/pdsd" \
  --hostname "$HOSTNAME" \
  --port 0 --force-lock) \
  >"$WORK/serve64.out" 2>"$WORK/serve64.err" &
SERVER_PID=$!
PORT64=$(wait_for_port "$WORK/serve64.out") || {
  cat "$WORK/serve64.err" >&2
  fail 'case 64: a lost pointer over a recoverable staged entry refused the start'
}
require_empty "$WORK/serve64.err" 'case 64 startup'
grep -Fq 'serve: event log recovery: promoted' "$WORK/serve64.out" \
  || fail 'case 64: the owed entry was not promoted'
[ "$(cat "$DATALOCK/events/.last")" = "$(ls -1 "$DATALOCK/events/entries" | tail -1 | sed 's/^0*\([0-9]*\)-.*/\1/')" ] \
  || fail 'case 64: the recovered pointer does not name the last promoted entry'
[ ! -e "$DATALOCK/events/.staged" ] \
  || fail 'case 64: the pending entry survived its own recovery'
# The quartet was NOT re-minted over the history that already holds it, which
# is the damage the lost-pointer refusal exists to prevent and which a recovery run
# in the wrong order would either cause or falsely refuse.
[ "$(ls -1 "$DATALOCK/events/entries" | wc -l)" = "$LOCK_ENTRIES_BEFORE" ] \
  || fail 'case 64: the genesis quartet was emitted a second time'
client query "$PORT64" "$DID" \
  || fail 'case 64: the recovered server did not answer a request'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve64.err" 'case 64 (post-run)'

# 65. a CROWD of servers started at once over a directory whose holder is gone.
#    Exactly one may come away holding it: two is the corruption the lock
#    exists to prevent, and zero is a directory no restart can recover — and
#    both were reachable before the lock claimed a fresh generation instead of
#    moving the old one aside, because a shared quarantine name every
#    contender's cleanup could remove made one contender's success depend on
#    another's not having run yet. The contenders are
#    `pds/test/dirlock_race_main.mdk` rather than whole servers: a round of
#    eight `pdsd`s would grade this through several seconds of repository
#    startup that has nothing to do with the lock.
RACEDIR="$WORK/data-race"
ROUND=1
while [ "$ROUND" -le 5 ]; do
  RD="$RACEDIR/round$ROUND"
  # An abandoned holder: a heartbeat far enough in the past that every
  # contender grades it stale, which is the state a killed server leaves.
  mkdir -p "$RD/.lock/gen.0"
  printf '1000000000\n' > "$RD/.lock/gen.0/owner"
  C=1
  RACE_PIDS=""
  while [ "$C" -le 8 ]; do
    "$WORK/race" "$RD" wait 600 > "$RD/out.$C" 2>&1 &
    RACE_PIDS="$RACE_PIDS $!"
    C=$((C + 1))
  done
  # Each contender by pid, never a bare `wait`: the stub appviews this script
  # started for the proxy cases are still running, and a bare one would wait
  # for those too and never return.
  for pid in $RACE_PIDS; do
    wait "$pid" 2>/dev/null || true
  done
  HELD=$(cat "$RD"/out.* | grep -c '^HELD' || true)
  [ "$HELD" -eq 1 ] \
    || fail "case 65: round $ROUND left $HELD holders of $RD/.lock, expected exactly 1"
  # The winner must still hold at the end of its own run: a contender that
  # took the lock and had it taken back is the same two-writer window seen
  # from the other side.
  ! grep -lq '^LOST' "$RD"/out.* 2>/dev/null \
    || fail "case 65: round $ROUND had the lock taken back from its winner"
  ROUND=$((ROUND + 1))
done

# 66. a `.lock` an editor, a backup or an rsync left behind. The lock is a
#    DIRECTORY holding one generation per claim, so foreign content beside
#    those generations is ignored rather than refused — a lock whose whole job
#    is to be recoverable must not be wedged by residue it did not write. What
#    cannot be ignored is something that is not a directory at that path, and
#    that is the one case `--force-lock` is about residue rather than about a
#    holder.
WEDGE="$WORK/data-wedge-dir/data"
mkdir -p "$WEDGE/.lock"
printf 'left by something that is not a server\n' > "$WEDGE/.lock/README"
(enter_root "$BOOT" "$WEDGE" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/serve66a.out" 2>"$WORK/serve66a.err" &
SERVER_PID=$!
PORT66=$(wait_for_port "$WORK/serve66a.out") || {
  cat "$WORK/serve66a.err" >&2
  fail 'case 66: a stray file beside the lock refused a start'
}
require_empty "$WORK/serve66a.err" 'case 66 (stray entry) startup'
[ -f "$WEDGE/.lock/README" ] \
  || fail 'case 66: the server deleted a file under .lock it did not write'
client query "$PORT66" "$DID" \
  || fail 'case 66: the server that started beside a stray entry did not answer'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# and the other shape: `.lock` is a plain FILE. No generation can be created
# inside one, so no start ever gets past it — the refusal must name the path
# and the remedy, and `--force-lock` must actually be that remedy.
FWEDGE="$WORK/data-wedge-file/data"
mkdir -p "$FWEDGE"
printf 'not a lock\n' > "$FWEDGE/.lock"
run_until_exit "$BOOT" "$FWEDGE" "$WORK/serve66b.out" "$WORK/serve66b.err" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init
[ "$RC" -ne 0 ] \
  || fail 'case 66: a start over a .lock that is a plain file was accepted'
grep -Fq 'data/.lock' "$WORK/serve66b.err" \
  || fail 'case 66: the refusal did not name the path it is about'
grep -Fq -e '--force-lock' "$WORK/serve66b.err" \
  || fail 'case 66: the refusal did not name the remedy'
[ -f "$FWEDGE/.lock" ] \
  || fail 'case 66: the refused run removed the file it refused over'
(enter_root "$BOOT" "$FWEDGE" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init --force-lock) \
  >"$WORK/serve66c.out" 2>"$WORK/serve66c.err" &
SERVER_PID=$!
PORT66C=$(wait_for_port "$WORK/serve66c.out") || {
  cat "$WORK/serve66c.err" >&2
  fail 'case 66: --force-lock did not get past a .lock that is a plain file'
}
require_empty "$WORK/serve66c.err" 'case 66 (forced) startup'
[ -d "$FWEDGE/.lock" ] \
  || fail 'case 66: --force-lock did not replace the file with a lock directory'
client query "$PORT66C" "$DID" \
  || fail 'case 66: the server that forced past the stray file did not answer'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

# 67. a holder whose lock is taken from it STOPS. `--force-lock` is an
#    operator asserting the recorded holder is gone; when it is not gone, the
#    two servers that assertion creates are exactly the pair this whole module
#    exists to prevent, so the one that lost the directory ends its run rather
#    than going on writing beneath it. This is also what bounds a startup too
#    slow to beat: a lock reclaimed under a still-starting process is noticed
#    at its next beat instead of being written through.
LOSER="$WORK/data-loser/data"
mkdir -p "$LOSER"
(enter_root "$BOOT" "$LOSER" && exec "$WORK/pdsd" \
  --did "$DID" --handle "$HANDLE" --hostname "$HOSTNAME" \
  --port 0 --init) \
  >"$WORK/serve67a.out" 2>"$WORK/serve67a.err" &
SERVER_PID=$!
wait_for_port "$WORK/serve67a.out" >/dev/null || {
  cat "$WORK/serve67a.err" >&2
  fail 'case 67: the first server never started'
}
# Saved across the second start the way case 61 saves the live holder's pid:
# `SERVER_PID` is what the exit trap reaps, and the second server is the one
# that needs reaping from here on.
LOSER_PID="$SERVER_PID"
(enter_root "$RUN" "$LOSER" && exec "$WORK/pdsd" \
  --hostname "$HOSTNAME" \
  --port 0 --force-lock) \
  >"$WORK/serve67b.out" 2>"$WORK/serve67b.err" &
SERVER_PID=$!
wait_for_port "$WORK/serve67b.out" >/dev/null || {
  cat "$WORK/serve67b.err" >&2
  fail 'case 67: the forcing server never started'
}
i=0
while [ "$i" -lt 60 ]; do
  kill -0 "$LOSER_PID" 2>/dev/null || break
  i=$((i + 1))
  sleep 0.1
done
if kill -0 "$LOSER_PID" 2>/dev/null; then
  kill "$LOSER_PID" 2>/dev/null || true
  wait "$LOSER_PID" 2>/dev/null || true
  fail 'case 67: the server whose lock was forced away is still serving'
fi
wait "$LOSER_PID" 2>/dev/null || true
grep -Fq 'lock' "$WORK/serve67a.err" \
  || fail 'case 67: the displaced server ended without saying why'
grep -Fq 'data directory data/' "$WORK/serve67a.err" \
  || fail 'case 67: the displaced server did not name the directory it lost'
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve67b.err" 'case 67 (post-run)'

# 68. The idle server must wake out of the scheduler's otherwise indefinite
# listener poll, close its listener, log the drain and exit well before its
# 95-second forced-stop budget. Use a fresh directory so this test can tell a
# clean stop from a restart made safe by an earlier case's crash recovery.
DATA="$WORK/data-term-idle/data"
mkdir -p "$DATA"
start_server --init "$WORK/serve68.out" "$WORK/serve68.err"
PORT68=$(wait_for_port "$WORK/serve68.out") || fail 'case 68: idle server did not start'
kill -TERM "$SERVER_PID" || fail 'case 68: SIGTERM could not be sent'
i=0
while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
  i=$((i + 1))
  sleep 0.1
done
[ "$i" -lt 100 ] || fail 'case 68: idle server did not exit within 10s'
wait "$SERVER_PID" || fail 'case 68: idle SIGTERM exited nonzero'
SERVER_PID=""
grep -Fq 'serve: SIGTERM received; admission stopped; draining connections' "$WORK/serve68.out" \
  || fail 'case 68: no admission-stop log'
grep -Fq 'serve: shutdown complete; connections drained' "$WORK/serve68.out" \
  || fail 'case 68: no drained-exit log'
require_empty "$WORK/serve68.err" 'case 68 idle shutdown'

# 69. Keep a subscriber open and send all but the last bytes of a signed
# createRecord request. The client sends SIGTERM itself only after both
# sockets have been admitted; it then completes the in-flight write. A
# response 200, a subscriber 1000 Close frame and a post-restart CAR that
# contains the acknowledged record together rule out dropping work on stop.
DATA="$WORK/data-term-active/data"
mkdir -p "$DATA"
start_server --init "$WORK/serve69.out" "$WORK/serve69.err"
PORT69=$(wait_for_port "$WORK/serve69.out") || fail 'case 69: active server did not start'
LOGIN69=$(client login "$PORT69" "$HANDLE" "$PASSWORD") \
  || fail 'case 69: login failed'
TOKEN69=${LOGIN69%% *}
python3 - "$PORT69" "$SERVER_PID" "$TOKEN69" "$DID" "$COLLECTION" "$RECORD_TEXT" <<'PY' \
  || fail 'case 69: in-flight write or subscriber close failed'
import json, os, socket, struct, sys, time
port, pid, token, did, collection, text = sys.argv[1:]
port, pid = int(port), int(pid)

def connect():
    s = socket.create_connection(('127.0.0.1', port), timeout=10)
    s.settimeout(10)
    return s

def exact(s, n):
    out = b''
    while len(out) < n:
        part = s.recv(n - len(out))
        if not part:
            raise AssertionError('subscriber disconnected without a close frame')
        out += part
    return out

sub = connect()
sub.sendall(b'GET /xrpc/com.atproto.sync.subscribeRepos HTTP/1.1\r\n'
            b'Host: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
            b'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
            b'Sec-WebSocket-Version: 13\r\n\r\n')
head = b''
while b'\r\n\r\n' not in head:
    head += sub.recv(4096)
assert head.startswith(b'HTTP/1.1 101'), head[:100]
assert head.endswith(b'\r\n\r\n'), 'unexpected initial event during handshake'
body = json.dumps({'repo': did, 'collection': collection,
                   'rkey': 'term-ack',
                   'record': {'$type': 'app.bsky.feed.post', 'text': text,
                              'createdAt': '2026-09-02T00:00:00.000Z'},
                   'validate': False}).encode()
write = connect()
write.sendall((f'POST /xrpc/com.atproto.repo.createRecord HTTP/1.1\r\n'
               f'Host: 127.0.0.1\r\nAuthorization: Bearer {token}\r\n'
               f'Content-Type: application/json\r\nContent-Length: {len(body)}\r\n'
               f'Connection: close\r\n\r\n').encode() + body[:-2])
time.sleep(0.2)  # the server has time to park on this admitted body
os.kill(pid, 15)
write.sendall(body[-2:])
response = b''
while True:
    part = write.recv(4096)
    if not part:
        break
    response += part
assert response.startswith(b'HTTP/1.1 200'), response[:200]
write.close()
# A commit event may precede the close frame; do not mistake that frame for
# the close handshake. Read frames through the RFC 6455 length encoding.
for _ in range(10):
    hdr = exact(sub, 2)
    size = hdr[1] & 127
    if size == 126:
        size = struct.unpack('!H', exact(sub, 2))[0]
    elif size == 127:
        size = struct.unpack('!Q', exact(sub, 8))[0]
    assert size < 16777216
    payload = exact(sub, size)
    if hdr[0] & 15 == 8:
        assert payload[:2] == b'\x03\xe8', payload
        break
else:
    raise AssertionError('subscriber never received a normal Close frame')
sub.close()
PY
i=0
while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
  i=$((i + 1))
  sleep 0.1
done
[ "$i" -lt 100 ] || fail 'case 69: active server did not drain within 10s'
wait "$SERVER_PID" || fail 'case 69: active SIGTERM exited nonzero'
SERVER_PID=""
grep -Fq 'serve: SIGTERM received; admission stopped; draining connections' "$WORK/serve69.out" \
  || fail 'case 69: no admission-stop log'
grep -Fq 'serve: shutdown complete; connections drained' "$WORK/serve69.out" \
  || fail 'case 69: no drained-exit log'
require_empty "$WORK/serve69.err" 'case 69 active shutdown'
start_server '' "$WORK/serve69restart.out" "$WORK/serve69restart.err"
PORT69R=$(wait_for_port "$WORK/serve69restart.out") \
  || fail 'case 69: restart of acknowledged write did not start'
client sync-get-record "$PORT69R" "$DID" "$COLLECTION" term-ack "$RECORD_TEXT" \
  || fail 'case 69: acknowledged write absent after restart'
kill -TERM "$SERVER_PID"
wait "$SERVER_PID" || fail 'case 69: restarted server did not stop cleanly'
SERVER_PID=""
require_empty "$WORK/serve69restart.err" 'case 69 restart'

# 70. A native binary that never calls pdsSignalStart keeps the ordinary
# SIGTERM disposition (status 128+15), rather than silently intercepting it.
"$WORK/appview" stall 0 >"$WORK/serve70.out" 2>"$WORK/serve70.err" &
CONTROL_PID=$!
wait_for_stub_port "$WORK/serve70.out" "$CONTROL_PID" >/dev/null \
  || fail 'case 70: non-PDS control did not start'
kill -TERM "$CONTROL_PID" || fail 'case 70: control SIGTERM failed'
CONTROL_RC=0
wait "$CONTROL_PID" || CONTROL_RC=$?
[ "$CONTROL_RC" -eq 143 ] \
  || fail "case 70: non-PDS SIGTERM status $CONTROL_RC, expected 143"

# ── a dedicated data dir: login derivations off the store transition (#3372)
# The account's credential is re-derived at a count above the shipped one, so
# one derivation takes long enough (~0.7 s here) to be measured against:
# a request that has to wait out a whole derivation cannot pass for one that
# waited a slice of it. A record is written first, while the shipped-count
# credential is still the one on disk, so there is something to read.
DATA="$WORK/data-kdf/data"
mkdir -p "$DATA"
start_server --init "$WORK/serve71a.out" "$WORK/serve71a.err"
PORT71A=$(wait_for_port "$WORK/serve71a.out") || fail 'case 71: server did not start'
LOGIN71=$(client login "$PORT71A" "$HANDLE" "$PASSWORD") \
  || fail 'case 71: login failed'
client write "$PORT71A" "${LOGIN71%% *}" "$DID" "$COLLECTION" 'kdf-read' 200 \
  || fail 'case 71: the record to read could not be written'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve71a.err" 'case 71 bootstrap server'
SHIPPED71=$(head -1 "$DATA/accounts/$DID/credential")
SLOW_ITERATIONS=100000
client credential-at "$SLOW_ITERATIONS" "$PASSWORD" > "$WORK/credential71.slow" \
  || fail 'case 71: the client could not derive a high-count credential'
cp "$WORK/credential71.slow" "$DATA/accounts/$DID/credential"
chmod 600 "$DATA/accounts/$DID/credential"
start_server '' "$WORK/serve71.out" "$WORK/serve71.err"
PORT71=$(wait_for_port "$WORK/serve71.out") \
  || fail 'case 71: the high-count server did not start'

# 71. An unrelated getRecord sent while a wrong-password login is deriving is
#    answered in under a tenth of the login's own time.
client kdf-yield "$PORT71" "$HANDLE" 'not the account password' \
  "$DID" "$COLLECTION" 'kdf-read' \
  || fail 'case 71: a read waited out a login derivation'

# 72. Eight wrong-password logins at once: four derive and are refused 401,
#    four are refused 429 RateLimitExceeded at the derivation ceiling without
#    deriving, and a read sent meanwhile is still answered promptly.
client kdf-flood "$PORT71" "$HANDLE" 'not the account password' 8 \
  "$DID" "$COLLECTION" 'kdf-read' \
  || fail 'case 72: a login flood past the derivation ceiling'

# 73. Two right-password logins against the high-count record, sent together:
#    both are graded against that record, the first verdict to land re-derives
#    it at the shipped count, and the second, computed against the record that
#    replaced, is refused. The slots the flood above took are free again, or
#    neither would have derived.
client login-race "$PORT71" "$HANDLE" "$PASSWORD" \
  || fail 'case 73: two logins graded against one record'
[ "$(head -1 "$DATA/accounts/$DID/credential")" = "$SHIPPED71" ] \
  || fail 'case 73: the winning login did not re-derive at the shipped count'
client login "$PORT71" "$HANDLE" "$PASSWORD" >/dev/null \
  || fail 'case 73: the re-derived credential does not verify the password'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve71.err" 'cases 71-73'

# ── a --trusted-proxy data dir: the per-identity derivation cap (#3399) ──
# Same high-count credential as cases 71-73, so a wrong-password flood still
# takes long enough to overlap a concurrent login. `--trusted-proxy` is on
# this time, so the flood's forwarded-for address and the legitimate login's
# are two DISTINCT identities rather than both folding into the shared
# `direct` bucket.
DATA74="$WORK/data-kdf-xff/data"
mkdir -p "$DATA74"
DATA="$DATA74"
start_server --init "$WORK/serve74a.out" "$WORK/serve74a.err"
wait_for_port "$WORK/serve74a.out" >/dev/null \
  || fail 'case 74: bootstrap server did not start'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve74a.err" 'case 74 bootstrap server'
client credential-at "$SLOW_ITERATIONS" "$PASSWORD" > "$WORK/credential74.slow" \
  || fail 'case 74: the client could not derive a high-count credential'
cp "$WORK/credential74.slow" "$DATA74/accounts/$DID/credential"
chmod 600 "$DATA74/accounts/$DID/credential"
(enter_root "$RUN" "$DATA74" && exec "$WORK/pdsd" \
  --hostname "$HOSTNAME" \
  --port 0 --trusted-proxy) \
  >"$WORK/serve74.out" 2>"$WORK/serve74.err" &
SERVER_PID=$!
PORT74=$(wait_for_port "$WORK/serve74.out") \
  || fail 'case 74: the trusted-proxy server did not start'
require_empty "$WORK/serve74.err" 'case 74 trusted-proxy server startup'

# 74. Eight wrong-password logins flooded from one forwarded-for identity are
#    capped at the PER-identity ceiling (2 derive and are refused 401, 6 are
#    refused 429 without deriving) — never the whole-server one — leaving a
#    DIFFERENT identity's own login, sent while the flood is in flight, to
#    succeed rather than be locked out behind the attacker's share.
client kdf-flood-xff "$PORT74" 203.0.113.210 "$HANDLE" 'not the account password' 8 \
  203.0.113.211 "$PASSWORD" \
  || fail 'case 74: an attacker flood locked out a different identity'
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
require_empty "$WORK/serve74.err" 'case 74'

# ── two accounts, driven through the built binary ───────────────────────────
#
# Every account here is made by `pdsd account add`, over a data directory that
# no `--init` ever touched: the first on a fresh directory, the second on
# layout 2. Both are `did:web` identities on hostnames of their own, beside
# the server's own `--hostname`. The cases are one server's life in order:
# create, refuse, first start, log in, write, route by Host, page, crash, add
# a third account while stopped, and the stats lines; each prints one PASS
# line carrying the values it graded.

MA="$WORK/multi"
MA_DID_A='did:web:a.two.test'
MA_HOST_A='a.two.test'
MA_DID_B='did:web:b.two.test'
MA_HOST_B='b.two.test'
MA_DID_C='did:web:c.two.test'
MA_HOST_C='c.two.test'
MA_PW_A='alpha two-account password'
MA_PW_B='bravo two-account password'
MA_PW_C='charlie two-account password'
mkdir -p "$MA/data"

ma_pass() {
  printf 'PASS: two accounts, %s\n' "$1"
}

# ma_keygen <dir> <did> <handle> [--token-secret]: the key `account add` reads,
# written the way an operator writes it.
ma_keygen() {
  (cd "$1" && "$WORK/pdsd" keygen --key --did "$2" --handle "$3" ${4:+"$4"}) \
    >"$WORK/ma_keygen.out" 2>"$WORK/ma_keygen.err" \
    || {
      cat "$WORK/ma_keygen.err" >&2
      fail "two accounts: keygen for $2 failed"
    }
}

# ma_password <dir> <did> <text>: the password file `account add` derives the
# credential from and then removes.
ma_password() {
  mkdir -p "$1/secrets/accounts/$2"
  printf '%s\n' "$3" > "$1/secrets/accounts/$2/password"
  chmod 600 "$1/secrets/accounts/$2/password"
}

# ma_add <dir> <label> <did> <handle>: one `pdsd account add`, its status in
# RC and its streams in $WORK/<label>.{out,err}.
ma_add() {
  RC=0
  (cd "$1" && exec "$WORK/pdsd" account add --did "$3" --handle "$4" \
    --hostname "$HOSTNAME") \
    >"$WORK/$2.out" 2>"$WORK/$2.err" || RC=$?
}

# ma_added <label> <did> <handle> <host>: the verb succeeded, said what it
# added and where the hostname must route, and printed no secret.
ma_added() {
  [ "$RC" -eq 0 ] || fail "two accounts: $1 refused: $(cat "$WORK/$1.err")"
  grep -Fq "account add: added $2 with handle $3; secrets/accounts/$2/password was removed, and the next start emits its genesis events" "$WORK/$1.out" \
    || fail "two accounts: $1 did not say what it added: $(cat "$WORK/$1.out")"
  grep -Fq "account add: $2 is a did:web identity, so $4 must route to this server" "$WORK/$1.out" \
    || fail "two accounts: $1 did not name the hostname to route: $(cat "$WORK/$1.out")"
  [ ! -s "$WORK/$1.err" ] || fail "two accounts: $1 wrote to stderr: $(cat "$WORK/$1.err")"
  [ ! -e "$MA/secrets/accounts/$2/password" ] \
    || fail "two accounts: $1 left the password file behind"
}

# ma_state: every byte of the account tree an `account add` may touch, the
# lock aside (a running server rewrites its own heartbeat there) and then
# which lock generations exist: a refusal changes none of it.
ma_state() {
  tree_digest_but_lock "$MA/data"
  tree_digest "$MA/secrets"
  ls "$MA/data/.lock" 2>/dev/null || true
}

# ma_refused <label> <needle> <did> <handle>: `account add` is refused, names
# <needle>, claims nothing was added, and leaves data/ and secrets/ as found.
ma_refused() {
  mrbefore=$(ma_state)
  ma_add "$MA" "$1" "$3" "$4"
  [ "$RC" -ne 0 ] || fail "two accounts: $1 was accepted: $(cat "$WORK/$1.out")"
  grep -Fq -e "$2" "$WORK/$1.err" \
    || fail "two accounts: $1 does not say '$2': $(cat "$WORK/$1.err")"
  if grep -Fq 'account add: added' "$WORK/$1.out"; then
    fail "two accounts: $1 said it added the account"
  fi
  [ "$(ma_state)" = "$mrbefore" ] \
    || fail "two accounts: the refused $1 changed data/ or secrets/"
}

# ma_start <label> <flags...>: start pdsd over $MA; its port in MA_PORT.
ma_start() {
  mslabel=$1
  shift
  (cd "$MA" && exec "$WORK/pdsd" --hostname "$HOSTNAME" --port 0 \
    --stats-interval-ms 300 "$@") \
    >"$WORK/$mslabel.out" 2>"$WORK/$mslabel.err" &
  SERVER_PID=$!
  MA_PORT=$(wait_for_port "$WORK/$mslabel.out") || {
    cat "$WORK/$mslabel.err" >&2
    fail "two accounts: the $mslabel server did not report readiness"
  }
}

ma_stop() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

# ma_quartet <first seq> <did>: the four events an account's creation emits.
ma_quartet() {
  printf 'event %s #identity %s\nevent %s #account %s\nevent %s #commit %s\nevent %s #sync %s\n' \
    "$1" "$2" "$(($1 + 1))" "$2" "$(($1 + 2))" "$2" "$(($1 + 3))" "$2"
}

# ma_events <label> <cursor> <count> [quiet]: the next <count> events of a
# subscription on the running server, as `event <seq> <kind> <did>` lines.
ma_events() {
  melabel=$1
  merc=0
  subclient events "$MA_PORT" "$2" "$3" ${4:+"$4"} \
    >"$WORK/$melabel.out" 2>"$WORK/$melabel.err" || merc=$?
  [ "$merc" -eq 0 ] \
    || fail "two accounts: reading $3 events ($melabel) failed: $(cat "$WORK/$melabel.out" "$WORK/$melabel.err")"
  grep '^event ' "$WORK/$melabel.out" > "$WORK/$melabel.events" || true
}

# ma_write <token> <did> <rkey> <want>: one createRecord and its status.
ma_write() {
  client write "$MA_PORT" "$1" "$2" "$COLLECTION" "$3" "$4" >/dev/null \
    || fail "two accounts: createRecord $3 into $2 was not answered $4"
}

# ma_live <label> <token> <did> <rkey>: a live subscription opened BEFORE the
# write, which must deliver that write's #commit as its one event.
ma_live() {
  mllabel=$1
  subclient events "$MA_PORT" "" 1 >"$WORK/$mllabel.out" 2>"$WORK/$mllabel.err" &
  mlpid=$!
  mli=0
  until grep -Fq 'subscriber ready' "$WORK/$mllabel.out" 2>/dev/null; do
    mli=$((mli + 1))
    [ "$mli" -lt 100 ] || fail "two accounts: the $mllabel subscription never opened"
    sleep 0.1
  done
  ma_write "$2" "$3" "$4" 200
  mlrc=0
  wait "$mlpid" || mlrc=$?
  [ "$mlrc" -eq 0 ] \
    || fail "two accounts: $mllabel saw no event after the write: $(cat "$WORK/$mllabel.out")"
  grep '^event ' "$WORK/$mllabel.out" > "$WORK/$mllabel.events" || true
}

# Create. Account A is the first thing in a data/ that holds nothing, so
#    the verb writes `layout` itself; B joins the layout-2 directory A made.
ma_keygen "$MA" "$MA_DID_A" "$MA_HOST_A" --token-secret
ma_password "$MA" "$MA_DID_A" "$MA_PW_A"
[ -z "$(ls -A "$MA/data")" ] || fail 'two accounts: data/ was not fresh'
ma_add "$MA" ma_add_a "$MA_DID_A" "$MA_HOST_A"
ma_added ma_add_a "$MA_DID_A" "$MA_HOST_A" "$MA_HOST_A"
[ "$(cat "$MA/data/layout")" = 2 ] \
  || fail 'two accounts: adding to a fresh directory did not write layout 2'
ma_keygen "$MA" "$MA_DID_B" "$MA_HOST_B"
ma_password "$MA" "$MA_DID_B" "$MA_PW_B"
ma_add "$MA" ma_add_b "$MA_DID_B" "$MA_HOST_B"
ma_added ma_add_b "$MA_DID_B" "$MA_HOST_B" "$MA_HOST_B"
for MA_DID in "$MA_DID_A" "$MA_DID_B"; do
  [ "$(cat "$MA/data/accounts/$MA_DID/genesis")" = unplanned ] \
    || fail "two accounts: $MA_DID is not awaiting its genesis events"
  require_owner_only "$MA/data/accounts/$MA_DID/credential" "two accounts: $MA_DID credential"
done
if grep -F -e "$MA_PW_A" -e "$MA_PW_B" -e "$(tr -d '\n' < "$MA/secrets/accounts/$MA_DID_A/key.hex")" \
  "$WORK"/ma_add_a.out "$WORK"/ma_add_b.out >/dev/null 2>&1
then
  fail 'two accounts: account add printed a secret'
fi
ma_pass "created: A on a fresh directory (layout 2 written) and B on layout 2, each unplanned with a 0600 credential, both passwords removed, no secret printed"

# Refusals, with the server stopped. Each names its own reason alone: the
#    account is fully provisioned (key and password) except for the one fault,
#    so a build that stopped refusing it would add the account instead.
ma_refused ma_ref_hosted 'is already hosted' "$MA_DID_A" "$MA_HOST_A"
MA_DID_CASE='did:web:A.two.test'
ma_keygen "$MA" "$MA_DID_CASE" "$MA_HOST_A"
ma_password "$MA" "$MA_DID_CASE" "$MA_PW_A"
ma_refused ma_ref_did_case 'did:web:A.two.test is a did:web identity this server can never serve' "$MA_DID_CASE" a2.two.test
MA_DID_R1='did:web:r1.two.test'
ma_keygen "$MA" "$MA_DID_R1" r1.two.test
ma_password "$MA" "$MA_DID_R1" "$MA_PW_A"
ma_refused ma_ref_handle_case 'handles compare ignoring case' "$MA_DID_R1" 'A.Two.Test'
MA_DID_R2='did:web:r2.two.test'
ma_keygen "$MA" "$MA_DID_R2" r2.two.test
ma_refused ma_ref_no_password "secrets/accounts/$MA_DID_R2/password" "$MA_DID_R2" r2.two.test
MA_DID_R3='did:web:r3.two.test'
ma_keygen "$MA" "$MA_DID_R3" r3.two.test
ma_password "$MA" "$MA_DID_R3" "$MA_PW_A"
chmod 644 "$MA/secrets/accounts/$MA_DID_R3/key.hex"
ma_refused ma_ref_key_mode 'is mode 0644' "$MA_DID_R3" r3.two.test
ma_pass "refused, with data/ and secrets/ byte-identical each time: a hosted DID, a did:web DID with an upper-case host, a handle in another case (A.Two.Test for a.two.test), a missing password file, a key at mode 0644"
rm -rf "$MA/secrets/accounts/$MA_DID_CASE" "$MA/secrets/accounts/$MA_DID_R1" \
  "$MA/secrets/accounts/$MA_DID_R2" "$MA/secrets/accounts/$MA_DID_R3"

# First start: each account's genesis quartet, A's then B's, in one log.
ma_start ma_serve1
require_empty "$WORK/ma_serve1.err" 'two accounts: first start'
grep -Fq 'serve: config accounts=2 ' "$WORK/ma_serve1.out" \
  || fail "two accounts: the start did not host two accounts: $(cat "$WORK/ma_serve1.out")"
ma_events ma_first 0 8 quiet
{ ma_quartet 1 "$MA_DID_A"; ma_quartet 5 "$MA_DID_B"; } > "$WORK/ma_first.want"
cmp -s "$WORK/ma_first.events" "$WORK/ma_first.want" \
  || fail "two accounts: the firehose from cursor 0 is not A's quartet then B's: $(cat "$WORK/ma_first.events")"
ma_pass "first start: the firehose from cursor 0 holds eight events, seq 1..8 contiguous and nothing after, A's quartet at 1..4 and B's at 5..8, each naming its own DID"

# Refusal, with the server running: the data lock refuses `account add`.
MA_DID_R4='did:web:r4.two.test'
ma_keygen "$MA" "$MA_DID_R4" r4.two.test
ma_password "$MA" "$MA_DID_R4" "$MA_PW_A"
ma_refused ma_ref_lock 'is already locked by another process' "$MA_DID_R4" r4.two.test
[ ! -e "$MA/data/accounts/$MA_DID_R4" ] || fail 'two accounts: the add under a live lock created the account'
kill -0 "$SERVER_PID" 2>/dev/null || fail 'two accounts: the refused add stopped the running server'
rm -rf "$MA/secrets/accounts/$MA_DID_R4"
ma_pass "refused while the server runs: the data lock names the holder, the server is still up, data/ and secrets/ unchanged"

# Logins, by handle and by DID. Each token must name its own account.
TOKEN_A=''
TOKEN_B=''
for MA_ID in "$MA_HOST_A" "$MA_DID_A"; do
  MA_LOGIN=$(client login "$MA_PORT" "$MA_ID" "$MA_PW_A") \
    || fail "two accounts: login as $MA_ID"
  client get-session "$MA_PORT" "${MA_LOGIN%% *}" "$MA_DID_A" >/dev/null \
    || fail "two accounts: the token for $MA_ID does not name $MA_DID_A"
  TOKEN_A=${MA_LOGIN%% *}
done
for MA_ID in "$MA_HOST_B" "$MA_DID_B"; do
  MA_LOGIN=$(client login "$MA_PORT" "$MA_ID" "$MA_PW_B") \
    || fail "two accounts: login as $MA_ID"
  client get-session "$MA_PORT" "${MA_LOGIN%% *}" "$MA_DID_B" >/dev/null \
    || fail "two accounts: the token for $MA_ID does not name $MA_DID_B"
  TOKEN_B=${MA_LOGIN%% *}
done
client login-refused "$MA_PORT" "$MA_HOST_A" "$MA_PW_B" >/dev/null \
  || fail "two accounts: B's password logged in as A"
ma_pass "logins: createSession by handle and by DID for each account, each token's getSession naming its own DID, B's password refused for A"

# Writes: each account's createRecord is its own #commit on a live
#    subscription, and one account's token does nothing in the other's repo.
MA_B_DIGEST=$(tree_digest "$MA/data/accounts/$MA_DID_B")
ma_live ma_live_a "$TOKEN_A" "$MA_DID_A" e2ea1
[ "$(cat "$WORK/ma_live_a.events")" = "event 9 #commit $MA_DID_A" ] \
  || fail "two accounts: A's write was not A's #commit at seq 9: $(cat "$WORK/ma_live_a.events")"
ma_write "$TOKEN_A" "$MA_DID_B" e2eintruder 401
[ "$(tree_digest "$MA/data/accounts/$MA_DID_B")" = "$MA_B_DIGEST" ] \
  || fail "two accounts: A's write, or A's token in B's repo, changed accounts/$MA_DID_B/"
MA_A_DIGEST=$(tree_digest "$MA/data/accounts/$MA_DID_A")
ma_live ma_live_b "$TOKEN_B" "$MA_DID_B" e2eb1
[ "$(cat "$WORK/ma_live_b.events")" = "event 10 #commit $MA_DID_B" ] \
  || fail "two accounts: B's write was not B's #commit at seq 10: $(cat "$WORK/ma_live_b.events")"
[ "$(tree_digest "$MA/data/accounts/$MA_DID_A")" = "$MA_A_DIGEST" ] \
  || fail "two accounts: B's write changed accounts/$MA_DID_A/"
[ "$(tree_digest "$MA/data/accounts/$MA_DID_B")" != "$MA_B_DIGEST" ] \
  || fail "two accounts: B's own write left accounts/$MA_DID_B/ unchanged"
ma_pass "writes: A's createRecord arrived as #commit seq 9 for A and B's as seq 10 for B on live subscriptions; A's token into B's repo was 401, and accounts/$MA_DID_B/ stayed byte-identical through A's writes (and A's through B's)"

# Well-knowns, by the Host the request carries.
ma_get() {
  client get "$MA_PORT" "$1" "$2" > "$WORK/ma_get.out" \
    || fail "two accounts: GET $2 at Host $1"
}
for MA_PAIR in "$MA_HOST_A $MA_DID_A" "$MA_HOST_B $MA_DID_B"; do
  set -- $MA_PAIR
  ma_get "$1" /.well-known/did.json
  [ "$(sed -n 1p "$WORK/ma_get.out")" = status=200 ] \
    || fail "two accounts: did.json at $1: $(cat "$WORK/ma_get.out")"
  grep -Fq "\"id\":\"$2\"" "$WORK/ma_get.out" \
    || fail "two accounts: did.json at Host $1 is not $2's: $(cat "$WORK/ma_get.out")"
  ma_get "$1" /.well-known/atproto-did
  [ "$(cat "$WORK/ma_get.out")" = "status=200
$2" ] || fail "two accounts: atproto-did at Host $1 is not $2: $(cat "$WORK/ma_get.out")"
done
ma_get "$MA_HOST_A" /.well-known/did.json
if grep -Fq "$MA_DID_B" "$WORK/ma_get.out"; then
  fail "two accounts: A's did.json names B"
fi
ma_get "$HOSTNAME" /.well-known/did.json
[ "$(sed -n 1p "$WORK/ma_get.out")" = status=200 ] \
  || fail "two accounts: the server's own did.json: $(cat "$WORK/ma_get.out")"
grep -Fq "\"id\":\"did:web:$HOSTNAME\"" "$WORK/ma_get.out" \
  || fail "two accounts: did.json at the server's hostname is not the server's: $(cat "$WORK/ma_get.out")"
ma_get "$HOSTNAME" /.well-known/atproto-did
[ "$(sed -n 1p "$WORK/ma_get.out")" = status=404 ] \
  || fail "two accounts: atproto-did at the server's own hostname named an account: $(cat "$WORK/ma_get.out")"
ma_pass "well-knowns by Host: did.json and atproto-did at $MA_HOST_A and $MA_HOST_B each answer their own DID (200), did.json at $HOSTNAME is the server's own document, and atproto-did there is 404"

# Paging, by the handler's own cursor.
ma_get "$HOSTNAME" '/xrpc/com.atproto.sync.listRepos?limit=1'
MA_PAGE1=$(sed -n 2p "$WORK/ma_get.out")
[ "$(sed -n 1p "$WORK/ma_get.out")" = status=200 ] || fail "two accounts: listRepos page 1: $(cat "$WORK/ma_get.out")"
grep -Fq "\"did\":\"$MA_DID_A\"" "$WORK/ma_get.out" \
  || fail "two accounts: listRepos page 1 is not A: $MA_PAGE1"
if grep -Fq "$MA_DID_B" "$WORK/ma_get.out"; then
  fail "two accounts: listRepos?limit=1 returned B beside A: $MA_PAGE1"
fi
MA_CURSOR=$(printf '%s' "$MA_PAGE1" | sed -n 's/.*"cursor":"\([^"]*\)".*/\1/p')
[ -n "$MA_CURSOR" ] || fail "two accounts: listRepos page 1 carries no cursor: $MA_PAGE1"
ma_get "$HOSTNAME" "/xrpc/com.atproto.sync.listRepos?limit=1&cursor=$MA_CURSOR"
MA_PAGE2=$(sed -n 2p "$WORK/ma_get.out")
grep -Fq "\"did\":\"$MA_DID_B\"" "$WORK/ma_get.out" \
  || fail "two accounts: listRepos page 2 is not B: $MA_PAGE2"
if grep -Fq "\"did\":\"$MA_DID_A\"" "$WORK/ma_get.out"; then
  fail "two accounts: listRepos page 2 repeats A: $MA_PAGE2"
fi
if grep -Fq '"cursor"' "$WORK/ma_get.out"; then
  fail "two accounts: listRepos page 2 carries a further cursor: $MA_PAGE2"
fi
ma_pass "paging: listRepos?limit=1 gives $MA_DID_A with cursor $MA_CURSOR, and that cursor gives $MA_DID_B alone with no further cursor"

# Stats (read before the crash, while this server's lines are fresh): one
#    `serve: stats account` line per account in each report.
MA_I=0
until [ "$(grep -c '^serve: stats active=' "$WORK/ma_serve1.out")" -ge 2 ]; do
  MA_I=$((MA_I + 1))
  [ "$MA_I" -lt 100 ] || fail 'two accounts: no second stats report within 10s'
  sleep 0.1
done
awk '/^serve: stats active=/ { n += 1 } n == 1 && /^serve: stats account / { print }' \
  "$WORK/ma_serve1.out" > "$WORK/ma_stats.lines"
[ "$(wc -l < "$WORK/ma_stats.lines" | tr -d ' ')" -eq 2 ] \
  || fail "two accounts: the first stats report does not carry one line per account: $(cat "$WORK/ma_stats.lines")"
grep -Eq "^serve: stats account did=$MA_DID_A rev=[^ ]+ blocks=[0-9]+ blobs=[0-9]+\$" "$WORK/ma_stats.lines" \
  || fail "two accounts: no stats line for A: $(cat "$WORK/ma_stats.lines")"
grep -Eq "^serve: stats account did=$MA_DID_B rev=[^ ]+ blocks=[0-9]+ blobs=[0-9]+\$" "$WORK/ma_stats.lines" \
  || fail "two accounts: no stats line for B: $(cat "$WORK/ma_stats.lines")"
grep -Eq '^serve: stats active=[0-9]+ unframed=[0-9]+ subscriptions=[0-9]+ accounts=2$' "$WORK/ma_serve1.out" \
  || fail 'two accounts: the server stats line does not say accounts=2'
ma_pass "stats: the first report carries the server line (accounts=2) and exactly one 'serve: stats account' line each for $MA_DID_A and $MA_DID_B"

# Crash and restart: SIGKILL after writes from both accounts.
ma_write "$TOKEN_A" "$MA_DID_A" e2ea2 200
ma_write "$TOKEN_B" "$MA_DID_B" e2eb2 200
kill -9 "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
ma_start ma_serve2
grep -Eq '^serve: event log recovery: ' "$WORK/ma_serve2.out" \
  || fail "two accounts: the restart did not report its event-log recovery: $(cat "$WORK/ma_serve2.out")"
MA_RECOVERY=$(grep -E '^serve: event log recovery: ' "$WORK/ma_serve2.out")
ma_events ma_replay 0 12 quiet
{
  ma_quartet 1 "$MA_DID_A"
  ma_quartet 5 "$MA_DID_B"
  printf 'event 9 #commit %s\nevent 10 #commit %s\nevent 11 #commit %s\nevent 12 #commit %s\n' \
    "$MA_DID_A" "$MA_DID_B" "$MA_DID_A" "$MA_DID_B"
} > "$WORK/ma_replay.want"
cmp -s "$WORK/ma_replay.events" "$WORK/ma_replay.want" \
  || fail "two accounts: the log after SIGKILL is not both quartets and four commits: $(cat "$WORK/ma_replay.events")"
[ "$(grep -c '#identity' "$WORK/ma_replay.events")" -eq 2 ] \
  || fail 'two accounts: the restart emitted a second quartet'
ma_pass "crash: after SIGKILL the restart reports '${MA_RECOVERY#serve: }', and the log from 0 is exactly 12 events (two quartets at 1..8, four commits at 9..12), no second #identity and nothing after"

# A third account, added while the server is stopped, follows once.
ma_stop
ma_keygen "$MA" "$MA_DID_C" "$MA_HOST_C"
ma_password "$MA" "$MA_DID_C" "$MA_PW_C"
ma_add "$MA" ma_add_c "$MA_DID_C" "$MA_HOST_C"
ma_added ma_add_c "$MA_DID_C" "$MA_HOST_C" "$MA_HOST_C"
grep -Fq 'account add: data directory lock: reclaimed after 3s with no heartbeat from the previous holder' "$WORK/ma_add_c.out" \
  || fail "two accounts: the add after a stopped server did not reclaim its stale lock (A13): $(cat "$WORK/ma_add_c.out")"
ma_start ma_serve3
grep -Fq 'serve: config accounts=3 ' "$WORK/ma_serve3.out" \
  || fail "two accounts: the start did not host three accounts: $(cat "$WORK/ma_serve3.out")"
ma_events ma_third 0 16 quiet
{ cat "$WORK/ma_replay.want"; ma_quartet 13 "$MA_DID_C"; } > "$WORK/ma_third.want"
cmp -s "$WORK/ma_third.events" "$WORK/ma_third.want" \
  || fail "two accounts: C's quartet does not follow the log at 13..16: $(cat "$WORK/ma_third.events")"
ma_stop
ma_start ma_serve4
ma_events ma_fourth 0 16 quiet
cmp -s "$WORK/ma_fourth.events" "$WORK/ma_third.want" \
  || fail "two accounts: a further restart changed the log: $(cat "$WORK/ma_fourth.events")"
ma_stop
ma_pass "third account: C added while stopped, the next start appended its quartet at seq 13..16 behind the twelve, and a second restart added nothing (16 events, one #identity for C)"

# A third account added while another holds an OPEN genesis plan resolves
#    the open plan first, though the new DID sorts before it. The open plan is
#    composed by hand (a start cut between a step's plan and its emission
#    cannot be timed from outside); every other file is the binary's.
MA_SAVED="$MA"
MA="$WORK/multi-open"
mkdir -p "$MA/data"
MA_DID_OA='did:web:a.open.test'
MA_DID_OB='did:web:z.open.test'
MA_DID_OC='did:web:m.open.test'
ma_keygen "$MA" "$MA_DID_OA" a.open.test --token-secret
ma_password "$MA" "$MA_DID_OA" "$MA_PW_A"
ma_add "$MA" ma_open_add_a "$MA_DID_OA" a.open.test
ma_added ma_open_add_a "$MA_DID_OA" a.open.test a.open.test
ma_start ma_open1
ma_events ma_open_first 0 4 quiet
ma_quartet 1 "$MA_DID_OA" > "$WORK/ma_open_first.want"
cmp -s "$WORK/ma_open_first.events" "$WORK/ma_open_first.want" \
  || fail "two accounts: the open-plan directory's first quartet: $(cat "$WORK/ma_open_first.events")"
ma_stop
ma_keygen "$MA" "$MA_DID_OB" z.open.test
ma_password "$MA" "$MA_DID_OB" "$MA_PW_B"
ma_add "$MA" ma_open_add_b "$MA_DID_OB" z.open.test
ma_added ma_open_add_b "$MA_DID_OB" z.open.test z.open.test
printf 'planned 1 5\n' > "$MA/data/accounts/$MA_DID_OB/genesis"
ma_keygen "$MA" "$MA_DID_OC" m.open.test
ma_password "$MA" "$MA_DID_OC" "$MA_PW_C"
ma_add "$MA" ma_open_add_c "$MA_DID_OC" m.open.test
ma_added ma_open_add_c "$MA_DID_OC" m.open.test m.open.test
[ "$(cat "$MA/data/accounts/$MA_DID_OA/genesis")" = complete ] \
  && [ "$(cat "$MA/data/accounts/$MA_DID_OB/genesis")" = 'planned 1 5' ] \
  && [ "$(cat "$MA/data/accounts/$MA_DID_OC/genesis")" = unplanned ] \
  || fail 'two accounts: the open-plan directory is not complete / planned 1 5 / unplanned'
ma_start ma_open2
ma_events ma_open_second 0 12 quiet
{
  ma_quartet 1 "$MA_DID_OA"
  ma_quartet 5 "$MA_DID_OB"
  ma_quartet 9 "$MA_DID_OC"
} > "$WORK/ma_open_second.want"
cmp -s "$WORK/ma_open_second.events" "$WORK/ma_open_second.want" \
  || fail "two accounts: the open plan did not resolve before the added account's quartet: $(cat "$WORK/ma_open_second.events")"
ma_stop
for MA_DID in "$MA_DID_OA" "$MA_DID_OB" "$MA_DID_OC"; do
  [ "$(cat "$MA/data/accounts/$MA_DID/genesis")" = complete ] \
    || fail "two accounts: $MA_DID is not complete after the start"
done
MA="$MA_SAVED"
ma_pass "open plan: with $MA_DID_OB holding 'planned 1 5' and $MA_DID_OC (sorting before it) added, one start emitted $MA_DID_OB at seq 5..8 first and $MA_DID_OC at 9..12, all three complete"

# A12: `account add --force-lock` over a LIVE server takes the lock from under
#    it. The add succeeds; the server finds the directory held by a later
#    generation at its next beat and ends its run with a refusal naming both
#    generations; a restart hosts the added account's quartet once.
MA_SAVED="$MA"
MA="$WORK/multi-force"
mkdir -p "$MA/data"
MA_DID_FA='did:web:a.force.test'
MA_DID_FB='did:web:b.force.test'
ma_keygen "$MA" "$MA_DID_FA" a.force.test --token-secret
ma_password "$MA" "$MA_DID_FA" "$MA_PW_A"
ma_add "$MA" ma_force_add_a "$MA_DID_FA" a.force.test
ma_added ma_force_add_a "$MA_DID_FA" a.force.test a.force.test
ma_start ma_force1
ma_events ma_force_first 0 4 quiet
ma_quartet 1 "$MA_DID_FA" > "$WORK/ma_force_first.want"
cmp -s "$WORK/ma_force_first.events" "$WORK/ma_force_first.want" \
  || fail "two accounts: the force-lock directory's first quartet: $(cat "$WORK/ma_force_first.events")"
ma_keygen "$MA" "$MA_DID_FB" b.force.test
ma_password "$MA" "$MA_DID_FB" "$MA_PW_B"
RC=0
(cd "$MA" && exec "$WORK/pdsd" account add --did "$MA_DID_FB" \
  --handle b.force.test --hostname "$HOSTNAME" --force-lock) \
  >"$WORK/ma_force_add_b.out" 2>"$WORK/ma_force_add_b.err" || RC=$?
ma_added ma_force_add_b "$MA_DID_FB" b.force.test b.force.test
grep -Fq 'account add: data directory lock: taken with --force-lock' "$WORK/ma_force_add_b.out" \
  || fail "two accounts: the forced add did not say it took the lock: $(cat "$WORK/ma_force_add_b.out")"
MA_FORCE_START=$(date +%s)
MA_FORCE_I=0
while kill -0 "$SERVER_PID" 2>/dev/null && [ "$MA_FORCE_I" -lt 100 ]; do
  sleep 0.1
  MA_FORCE_I=$((MA_FORCE_I + 1))
done
if kill -0 "$SERVER_PID" 2>/dev/null; then
  fail 'two accounts: the server still ran ten seconds after its lock was taken'
fi
MA_FORCE_SECONDS=$(($(date +%s) - MA_FORCE_START))
MA_FORCE_RC=0
wait "$SERVER_PID" || MA_FORCE_RC=$?
SERVER_PID=""
[ "$MA_FORCE_RC" -ne 0 ] \
  || fail 'two accounts: the server whose lock was taken exited 0'
grep -Fq 'this process held data/.lock/gen.1, and data/.lock/gen.2 now holds the directory' "$WORK/ma_force1.err" \
  || fail "two accounts: the server's refusal did not name both generations: $(cat "$WORK/ma_force1.err")"
ma_start ma_force2
grep -Fq 'serve: config accounts=2 ' "$WORK/ma_force2.out" \
  || fail "two accounts: the restart did not host two accounts: $(cat "$WORK/ma_force2.out")"
ma_events ma_force_second 0 8 quiet
{ ma_quartet 1 "$MA_DID_FA"; ma_quartet 5 "$MA_DID_FB"; } > "$WORK/ma_force_second.want"
cmp -s "$WORK/ma_force_second.events" "$WORK/ma_force_second.want" \
  || fail "two accounts: the restart did not emit B's quartet once, after A's: $(cat "$WORK/ma_force_second.events")"
ma_stop
MA="$MA_SAVED"
ma_pass "force-lock over a live server: the add succeeded ('taken with --force-lock'), the server exited $MA_FORCE_RC within ${MA_FORCE_SECONDS}s naming gen.1 and gen.2, and the restart emitted B's quartet once at seq 5..8 behind A's"

# Usage. `account` takes six sub-verbs: another, or none, is a usage error
#    that writes nothing.
mubefore=$(ma_state)
for MA_ARGS in 'bogus' ''; do
  MA_RC=0
  (cd "$MA" && exec "$WORK/pdsd" account $MA_ARGS) \
    >"$WORK/ma_usage.out" 2>"$WORK/ma_usage.err" || MA_RC=$?
  [ "$MA_RC" -eq 1 ] || fail "two accounts: 'account $MA_ARGS' exited $MA_RC, not 1"
  grep -Fq 'the sub-verbs are `account add --did <did> --handle <handle> --hostname <host> [--force-lock]`, `account deactivate --did <did> [--force-lock]`, `account activate --did <did> [--force-lock]`, `account delete --did <did> [--force-lock]`, `account export --did <did> [--force-lock]` and `account import --did <did> --hostname <host> [--force-lock]`' "$WORK/ma_usage.err" \
    || fail "two accounts: 'account $MA_ARGS' did not name the six sub-verbs: $(cat "$WORK/ma_usage.err")"
  [ ! -s "$WORK/ma_usage.out" ] || fail "two accounts: 'account $MA_ARGS' printed to stdout"
done
[ "$(ma_state)" = "$mubefore" ] || fail 'two accounts: an unknown account sub-verb changed the tree'
ma_pass "usage: 'pdsd account bogus' and bare 'pdsd account' exit 1 naming add, deactivate, activate, delete, export and import, print nothing on stdout and change nothing"

# ── an account stops being hosted, driven through the built binary ──────────
#
# Three accounts made by `pdsd account add`, then the three operator verbs run
# with the server stopped, each followed by the start that emits its event.
# Every case that grades what a start emitted also grades the serving path
# through the same binary for the same account, because the event log and the
# routes read the status from different places. The firehose is read with the
# `events-detail` mode, which states the hosting status an `#account` event
# carries; each case prints one PASS line carrying the values it graded.

SA_T0=$(date +%s)
MA="$WORK/multi-stop"
SA_PW_A='alpha stop-account password'
SA_PW_B='bravo stop-account password'
SA_PW_C='charlie stop-account password'
SA_PW_C2='charlie again stop-account password'
SA_DID_A='did:web:a.stop.test'
SA_DID_B='did:web:b.stop.test'
SA_DID_C='did:web:c.stop.test'
SA_TOMB_C="data/accounts/.deleted/$SA_DID_C"
mkdir -p "$MA/data"

sa_pass() {
  printf 'PASS: an account stops being hosted, %s\n' "$1"
}

# sa_verb <label> <verb> <did> [flags...]: one `pdsd account <verb> --did <did>`
# over $MA; its status in RC and its streams in $WORK/<label>.{out,err}.
sa_verb() {
  savlabel=$1
  savverb=$2
  savdid=$3
  shift 3
  RC=0
  (cd "$MA" && exec "$WORK/pdsd" account "$savverb" --did "$savdid" "$@") \
    >"$WORK/$savlabel.out" 2>"$WORK/$savlabel.err" || RC=$?
}

# sa_done <label> <verb> <did> <what>: the verb succeeded, said <what> on its
# one line, wrote nothing to stderr and printed no secret.
sa_done() {
  [ "$RC" -eq 0 ] || fail "account status: $1 refused: $(cat "$WORK/$1.err")"
  grep -Fq "account $2: $3 $4" "$WORK/$1.out" \
    || fail "account status: $1 did not say '$3 $4': $(cat "$WORK/$1.out")"
  [ ! -s "$WORK/$1.err" ] || fail "account status: $1 wrote to stderr: $(cat "$WORK/$1.err")"
  if grep -Fq -e key.hex -e "$SA_PW_A" -e "$SA_PW_B" -e "$SA_PW_C" "$WORK/$1.out"; then
    fail "account status: $1 printed a secret: $(cat "$WORK/$1.out")"
  fi
}

# sa_whole: every byte of data/ and secrets/, the lock included.
sa_whole() {
  tree_digest "$MA/data"
  tree_digest "$MA/secrets"
}

# sa_refused <label> <needle> <verb> <did> [flags...]: the verb is refused,
# names <needle>, prints no success line, and leaves data/ and secrets/ as
# found. The lock's heartbeat is left out (a running server rewrites it), then
# which generations exist.
sa_refused() {
  srlabel=$1
  srneedle=$2
  shift 2
  srbefore=$(ma_state)
  sa_verb "$srlabel" "$@"
  [ "$RC" -ne 0 ] || fail "account status: $srlabel was accepted: $(cat "$WORK/$srlabel.out")"
  grep -Fq -e "$srneedle" "$WORK/$srlabel.err" \
    || fail "account status: $srlabel does not say '$srneedle': $(cat "$WORK/$srlabel.err")"
  [ ! -s "$WORK/$srlabel.out" ] || fail "account status: refused $srlabel printed to stdout: $(cat "$WORK/$srlabel.out")"
  [ "$(ma_state)" = "$srbefore" ] \
    || fail "account status: the refused $srlabel changed data/ or secrets/"
}

# sa_noop <label> <verb> <did> <state>: "already in that state" is exit 0, said
# so, and not one byte of data/ or secrets/ (the lock included) differs.
sa_noop() {
  snbefore=$(sa_whole)
  sa_verb "$1" "$2" "$3"
  [ "$RC" -eq 0 ] || fail "account status: $1 refused: $(cat "$WORK/$1.err")"
  grep -Fq "account $2: $3 is already $4; nothing was written" "$WORK/$1.out" \
    || fail "account status: $1 did not say '$3 is already $4': $(cat "$WORK/$1.out")"
  [ "$(sa_whole)" = "$snbefore" ] || fail "account status: the no-op $1 changed the tree"
}

# sa_quartet <first seq> <did>: an account's creation events as the detailed
# subscription prints them.
sa_quartet() {
  printf 'event %s #identity %s\nevent %s #account %s active=true\nevent %s #commit %s\nevent %s #sync %s\n' \
    "$1" "$2" "$(($1 + 1))" "$2" "$(($1 + 2))" "$2" "$(($1 + 3))" "$2"
}

# sa_events <label> <cursor> <count> [quiet]: the next <count> events, as
# `event <seq> <kind> <did>` plus an `#account` event's `active` and `status`.
sa_events() {
  saelabel=$1
  saerc=0
  subclient events-detail "$MA_PORT" "$2" "$3" ${4:+"$4"} \
    >"$WORK/$saelabel.out" 2>"$WORK/$saelabel.err" || saerc=$?
  [ "$saerc" -eq 0 ] \
    || fail "account status: reading $3 events ($saelabel) failed: $(cat "$WORK/$saelabel.out" "$WORK/$saelabel.err")"
  grep '^event ' "$WORK/$saelabel.out" > "$WORK/$saelabel.events" || true
}

# sa_log <label> <want file>: the whole log from cursor 0 is <want file>, and
# nothing follows it.
sa_log() {
  sa_events "$1" 0 "$(wc -l < "$2" | tr -d ' ')" quiet
  cmp -s "$WORK/$1.events" "$2" \
    || fail "account status: the log ($1) is not the expected one: $(cat "$WORK/$1.events") (wanted $(cat "$2"))"
}

# sa_get <label> <path>: a GET at the server's own host; the `status=<n>` line
# and the body are in $WORK/<label>.got.
sa_get() {
  client get "$MA_PORT" "$HOSTNAME" "$2" > "$WORK/$1.got" \
    || fail "account status: GET $2 ($1)"
}

# sa_graded <label> <status> <needle> [absent]: <label>'s answer has that
# status and its body names <needle>, and does not name [absent].
sa_graded() {
  [ "$(sed -n 1p "$WORK/$1.got")" = "status=$2" ] \
    || fail "account status: $1 is not status $2: $(cat "$WORK/$1.got")"
  grep -Fq -e "$3" "$WORK/$1.got" \
    || fail "account status: $1 does not say '$3': $(cat "$WORK/$1.got")"
  if [ -n "${4:-}" ] && grep -Fq -e "$4" "$WORK/$1.got"; then
    fail "account status: $1 says '$4': $(cat "$WORK/$1.got")"
  fi
}

# sa_login <label> <identifier> <password>: createSession; the status line and
# body are in $WORK/<label>.got.
sa_login() {
  printf '{"identifier":"%s","password":"%s"}' "$2" "$3" > "$WORK/sa_login.json"
  client post-body "$MA_PORT" '' /xrpc/com.atproto.server.createSession "$WORK/sa_login.json" \
    > "$WORK/$1.got" || fail "account status: createSession ($1)"
}

# sa_token <label>: the access token a 200 login put in <label>.got.
sa_token() {
  sed -n 's/.*"accessJwt":"\([^"]*\)".*/\1/p' "$WORK/$1.got" | head -1
}

# sa_create <label> <did> <host> <password> [--token-secret]: key, password,
# then `account add`, the way an operator does it.
sa_create() {
  ma_keygen "$MA" "$2" "$3" ${5:+"$5"}
  ma_password "$MA" "$2" "$4"
  ma_add "$MA" "$1" "$2" "$3"
  ma_added "$1" "$2" "$3" "$3"
}

# sa_stats <label>: the first stats report of the server whose output is
# $WORK/<label>.out; the DIDs of its `serve: stats account` lines go to
# $WORK/<label>.stats.
sa_stats() {
  sai=0
  until [ "$(grep -c '^serve: stats active=' "$WORK/$1.out")" -ge 1 ]; do
    sai=$((sai + 1))
    [ "$sai" -lt 100 ] || fail "account status: no stats report from $1 within 10s"
    sleep 0.1
  done
  sleep 0.4
  awk '/^serve: stats active=/ { n += 1 } n == 1 && /^serve: stats account / { print $4 }' \
    "$WORK/$1.out" > "$WORK/$1.stats"
}

# ── create three accounts and start ─────────────────────────────────────────
sa_create sa_add_a "$SA_DID_A" a.stop.test "$SA_PW_A" --token-secret
sa_create sa_add_b "$SA_DID_B" b.stop.test "$SA_PW_B"
sa_create sa_add_c "$SA_DID_C" c.stop.test "$SA_PW_C"
ma_start sa_serve1
require_empty "$WORK/sa_serve1.err" 'account status: first start'
{ sa_quartet 1 "$SA_DID_A"; sa_quartet 5 "$SA_DID_B"; sa_quartet 9 "$SA_DID_C"; } > "$WORK/sa_want"
sa_log sa_first "$WORK/sa_want"
sa_get sa_b_before "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_B"
sa_graded sa_b_before 200 '"active":true'
grep -Fq '"rev":"' "$WORK/sa_b_before.got" \
  || fail "account status: an active account's getRepoStatus carries no rev: $(cat "$WORK/sa_b_before.got")"
ma_stop
sa_pass "created by account add: A, B and C each emitted one quartet on the first start, seq 1..12 contiguous and nothing after, every #account active=true, and B's getRepoStatus said active with a rev"

# ── 1. deactivate B, then the start ─────────────────────────────────────────
sa_verb sa_deact_b deactivate "$SA_DID_B"
sa_done sa_deact_b deactivate "$SA_DID_B" 'is deactivated; the next start emits #account active=false status=deactivated'
grep -Fq 'account deactivate: data directory lock: ' "$WORK/sa_deact_b.out" \
  || fail "account status: deactivate did not say what it did with the lock: $(cat "$WORK/sa_deact_b.out")"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'deactivated unplanned' ] \
  || fail "account status: B's status file is not 'deactivated unplanned': $(cat "$MA/data/accounts/$SA_DID_B/status")"
[ ! -e "$MA/data/accounts/$SA_DID_A/status" ] && [ ! -e "$MA/data/accounts/$SA_DID_C/status" ] \
  || fail 'account status: deactivating B wrote a status file for another account'
ma_start sa_serve2
require_empty "$WORK/sa_serve2.err" 'account status: the start after deactivate'
printf 'event 13 #account %s active=false status=deactivated\n' "$SA_DID_B" >> "$WORK/sa_want"
sa_log sa_deact_log "$WORK/sa_want"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'deactivated complete' ] \
  || fail "account status: B's status file after the start is not 'deactivated complete': $(cat "$MA/data/accounts/$SA_DID_B/status")"
# The same account through the serving path of the same binary.
sa_get sa_b_status "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_B"
[ "$(sed -n 2p "$WORK/sa_b_status.got")" = "{\"did\":\"$SA_DID_B\",\"active\":false,\"status\":\"deactivated\"}" ] \
  || fail "account status: getRepoStatus for the deactivated B: $(cat "$WORK/sa_b_status.got")"
sa_graded sa_b_status 200 '"status":"deactivated"' '"rev"'
for SA_PATH in "/xrpc/com.atproto.sync.getRepo?did=$SA_DID_B" "/xrpc/com.atproto.sync.getLatestCommit?did=$SA_DID_B" \
  "/xrpc/com.atproto.repo.getRecord?repo=$SA_DID_B&collection=$COLLECTION&rkey=anything" \
  "/xrpc/com.atproto.repo.describeRepo?repo=$SA_DID_B"; do
  sa_get sa_b_content "$SA_PATH"
  sa_graded sa_b_content 400 '"error":"RepoDeactivated"'
done
sa_get sa_listed '/xrpc/com.atproto.sync.listRepos'
sa_graded sa_listed 200 "{\"did\":\"$SA_DID_B\""
grep -o "{\"did\":\"$SA_DID_B\"[^}]*}" "$WORK/sa_listed.got" | grep -Fq '"active":false,"status":"deactivated"' \
  || fail "account status: B's listRepos row does not say deactivated: $(cat "$WORK/sa_listed.got")"
grep -o "{\"did\":\"$SA_DID_A\"[^}]*}" "$WORK/sa_listed.got" | grep -Fq '"active":true' \
  || fail "account status: A's listRepos row does not say active: $(cat "$WORK/sa_listed.got")"
sa_login sa_b_login "$SA_DID_B" "$SA_PW_B"
sa_graded sa_b_login 200 '"active":false'
grep -Fq '"status":"deactivated"' "$WORK/sa_b_login.got" \
  || fail 'account status: the deactivated B'"'"'s login does not carry status deactivated'
SA_TOKEN_B=$(sa_token sa_b_login)
client get-auth "$MA_PORT" "$SA_TOKEN_B" /xrpc/com.atproto.server.getSession > "$WORK/sa_b_session.got" \
  || fail 'account status: getSession for the deactivated B'
sa_graded sa_b_session 200 '"active":false'
SA_B_DIGEST=$(tree_digest "$MA/data/accounts/$SA_DID_B")
printf '{"repo":"%s","collection":"%s","rkey":"e2estopb","record":{"$type":"app.bsky.feed.post","text":"refused","createdAt":"2026-09-02T00:00:00.000Z"},"validate":false}' \
  "$SA_DID_B" "$COLLECTION" > "$WORK/sa_write_b.json"
client post-body "$MA_PORT" "$SA_TOKEN_B" /xrpc/com.atproto.repo.createRecord "$WORK/sa_write_b.json" > "$WORK/sa_b_write.got" \
  || fail 'account status: createRecord for the deactivated B'
sa_graded sa_b_write 401 '"error":"AccountDeactivated"'
sa_login sa_a_login "$SA_DID_A" "$SA_PW_A"
sa_graded sa_a_login 200 '"accessJwt"' '"active":false'
SA_TOKEN_A=$(sa_token sa_a_login)
ma_live sa_live_a "$SA_TOKEN_A" "$SA_DID_A" e2estopa1
[ "$(cat "$WORK/sa_live_a.events")" = "event 14 #commit $SA_DID_A" ] \
  || fail "account status: A's write was not A's #commit at seq 14: $(cat "$WORK/sa_live_a.events")"
[ "$(tree_digest "$MA/data/accounts/$SA_DID_B")" = "$SA_B_DIGEST" ] \
  || fail "account status: B's refused write, or A's write, changed accounts/$SA_DID_B/"
printf 'event 14 #commit %s\n' "$SA_DID_A" >> "$WORK/sa_want"
sa_stats sa_serve2
ma_stop
mv "$WORK/sa_serve2.stats" "$WORK/sa_stats_deactivated"
ma_start sa_serve3
sa_log sa_deact_again "$WORK/sa_want"
ma_stop
sa_pass "deactivate B: the next start emitted '#account active=false status=deactivated' for B once at seq 13 behind the three quartets (B's status file went deactivated unplanned -> deactivated complete) and a further start added nothing; through the same binary getRepoStatus said active:false/deactivated with no rev, getRepo, getLatestCommit, getRecord and describeRepo were RepoDeactivated 400, listRepos kept B's row as active:false/deactivated beside A's active:true, B's login and getSession said active:false, B's createRecord was 401 AccountDeactivated, A's write landed as #commit seq 14, and accounts/B/ stayed byte-identical through both"

# ── 2. activate B, then the start ───────────────────────────────────────────
sa_verb sa_act_b activate "$SA_DID_B"
sa_done sa_act_b activate "$SA_DID_B" 'is active'
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'active unplanned' ] \
  || fail "account status: B's status file is not 'active unplanned': $(cat "$MA/data/accounts/$SA_DID_B/status")"
ma_start sa_serve4
require_empty "$WORK/sa_serve4.err" 'account status: the start after activate'
printf 'event 15 #account %s active=true\nevent 16 #identity %s\nevent 17 #sync %s\n' "$SA_DID_B" "$SA_DID_B" "$SA_DID_B" >> "$WORK/sa_want"
sa_log sa_act_log "$WORK/sa_want"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'active complete' ] \
  || fail "account status: B's status file after the start is not 'active complete': $(cat "$MA/data/accounts/$SA_DID_B/status")"
sa_get sa_b_status2 "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_B"
sa_graded sa_b_status2 200 '"active":true' '"status"'
grep -Fq '"rev":"' "$WORK/sa_b_status2.got" \
  || fail "account status: the reactivated B's getRepoStatus has no rev: $(cat "$WORK/sa_b_status2.got")"
sa_get sa_b_commit "/xrpc/com.atproto.sync.getLatestCommit?did=$SA_DID_B"
sa_graded sa_b_commit 200 '"cid"' 'RepoDeactivated'
sa_login sa_b_login2 "$SA_DID_B" "$SA_PW_B"
sa_graded sa_b_login2 200 '"accessJwt"' '"active":false'
SA_TOKEN_B=$(sa_token sa_b_login2)
ma_live sa_live_b "$SA_TOKEN_B" "$SA_DID_B" e2estopb1
[ "$(cat "$WORK/sa_live_b.events")" = "event 18 #commit $SA_DID_B" ] \
  || fail "account status: B's write after activation was not B's #commit at seq 18: $(cat "$WORK/sa_live_b.events")"
printf 'event 18 #commit %s\n' "$SA_DID_B" >> "$WORK/sa_want"
ma_stop
sa_pass "activate B: the next start emitted '#account active=true', '#identity' and '#sync' for B at seq 15, 16 and 17 (status file active unplanned -> active complete); getRepoStatus said active:true with a rev, getLatestCommit was served, B's login no longer said active:false, and B's createRecord landed as #commit seq 18"

# ── 3. delete C, then the start ─────────────────────────────────────────────
SA_C_KEY_OLD=$(cat "$MA/secrets/accounts/$SA_DID_C/key.hex")
sa_verb sa_del_c delete "$SA_DID_C"
sa_done sa_del_c delete "$SA_DID_C" "is deleted: its content, key and password are removed, and $SA_TOMB_C/ is its tombstone; the next start emits #account active=false status=deleted"
[ ! -e "$MA/secrets/accounts/$SA_DID_C" ] || fail 'account status: delete left secrets/accounts/C behind'
[ ! -e "$MA/data/accounts/$SA_DID_C" ] || fail 'account status: delete left data/accounts/C in the hosted listing'
[ "$(ls -A "$MA/$SA_TOMB_C")" = status ] \
  || fail "account status: the tombstone holds more than its status file: $(ls -A "$MA/$SA_TOMB_C")"
[ "$(cat "$MA/$SA_TOMB_C/status")" = 'deleted unplanned' ] \
  || fail "account status: the tombstone's status is not 'deleted unplanned': $(cat "$MA/$SA_TOMB_C/status")"
# Run again: already deleted is exit 0 and nothing written; a status verb over
# a deleted DID is refused.
sa_noop sa_del_c_again delete "$SA_DID_C" deleted
sa_refused sa_deact_c 'was deleted' deactivate "$SA_DID_C"
ma_start sa_serve5
require_empty "$WORK/sa_serve5.err" 'account status: the start after delete'
grep -Fq 'serve: config accounts=2 ' "$WORK/sa_serve5.out" \
  || fail "account status: the start after delete did not host two accounts: $(cat "$WORK/sa_serve5.out")"
printf 'event 19 #account %s active=false status=deleted\n' "$SA_DID_C" >> "$WORK/sa_want"
sa_log sa_del_log "$WORK/sa_want"
[ "$(cat "$MA/$SA_TOMB_C/status")" = 'deleted complete' ] \
  || fail "account status: the tombstone's status after the start is not 'deleted complete': $(cat "$MA/$SA_TOMB_C/status")"
for SA_PATH in "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_C" "/xrpc/com.atproto.sync.getRepo?did=$SA_DID_C" \
  "/xrpc/com.atproto.repo.getRecord?repo=$SA_DID_C&collection=$COLLECTION&rkey=anything"; do
  sa_get sa_c_content "$SA_PATH"
  sa_graded sa_c_content 400 '"error":"RepoNotFound"' 'Deactivated'
done
for SA_PATH in /.well-known/did.json /.well-known/atproto-did; do
  client get "$MA_PORT" c.stop.test "$SA_PATH" > "$WORK/sa_c_wk.got" || fail "account status: GET $SA_PATH at C's host"
  [ "$(sed -n 1p "$WORK/sa_c_wk.got")" = status=404 ] \
    || fail "account status: $SA_PATH at C's host is not 404: $(cat "$WORK/sa_c_wk.got")"
done
for SA_ID in c.stop.test "$SA_DID_C"; do
  sa_login sa_c_login "$SA_ID" "$SA_PW_C"
  sa_graded sa_c_login 401 '"error":"AuthenticationRequired"'
  sa_login sa_nobody_login "$(printf '%s' "$SA_ID" | sed 's/c\.stop\.test/nobody.stop.test/')" "$SA_PW_C"
  cmp -s "$WORK/sa_c_login.got" "$WORK/sa_nobody_login.got" \
    || fail "account status: C's login by $SA_ID is not byte-identical to an unknown identifier's: $(cat "$WORK/sa_c_login.got") / $(cat "$WORK/sa_nobody_login.got")"
done
sa_get sa_listed2 '/xrpc/com.atproto.sync.listRepos'
sa_graded sa_listed2 200 "{\"did\":\"$SA_DID_B\"" "$SA_DID_C"
grep -Fq "\"did\":\"$SA_DID_A\"" "$WORK/sa_listed2.got" \
  || fail "account status: listRepos lost A: $(cat "$WORK/sa_listed2.got")"
sa_stats sa_serve5
mv "$WORK/sa_serve5.stats" "$WORK/sa_stats_deleted"
ma_stop
ma_start sa_serve6
sa_log sa_del_again "$WORK/sa_want"
ma_stop
sa_pass "delete C: the verb removed secrets/accounts/C and left a tombstone holding only its status (deleted unplanned), running it again was 'already deleted' with a byte-identical tree, and deactivate over the tombstone was refused; the next start emitted '#account active=false status=deleted' for C once at seq 19 (tombstone status deleted complete) and a further start added nothing; through the binary getRepoStatus, getRepo and getRecord for C were RepoNotFound 400, did.json and atproto-did at C's host were 404, C's login by handle and by DID was byte-identical to an unknown identifier's, and listRepos omitted C"

# ── 4. re-add C ─────────────────────────────────────────────────────────────
ma_keygen "$MA" "$SA_DID_C" c.stop.test
ma_password "$MA" "$SA_DID_C" "$SA_PW_C2"
[ "$(cat "$MA/secrets/accounts/$SA_DID_C/key.hex")" != "$SA_C_KEY_OLD" ] \
  || fail 'account status: keygen after the delete wrote the deleted account'"'"'s key again'
ma_refused sa_readd_refused "was deleted from this server, and $SA_TOMB_C/ is its tombstone" "$SA_DID_C" c.stop.test
rm -rf "$MA/data/accounts/.deleted/$SA_DID_C"
ma_add "$MA" sa_readd "$SA_DID_C" c.stop.test
ma_added sa_readd "$SA_DID_C" c.stop.test c.stop.test
ma_start sa_serve7
require_empty "$WORK/sa_serve7.err" 'account status: the start after the re-add'
grep -Fq 'serve: config accounts=3 ' "$WORK/sa_serve7.out" \
  || fail "account status: the start after the re-add did not host three accounts: $(cat "$WORK/sa_serve7.out")"
sa_quartet 20 "$SA_DID_C" >> "$WORK/sa_want"
sa_log sa_readd_log "$WORK/sa_want"
sa_login sa_c_login2 "$SA_DID_C" "$SA_PW_C2"
sa_graded sa_c_login2 200 '"accessJwt"' '"active":false'
sa_get sa_c_status2 "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_C"
sa_graded sa_c_status2 200 '"active":true'
ma_stop
sa_pass "re-add C: account add was refused naming $SA_TOMB_C/ with data/ and secrets/ byte-identical; once that tombstone was removed by hand, and a new key made by keygen, the add succeeded and the next start emitted C's new quartet at seq 20..23 behind the deleted event; C logged in with the new password and getRepoStatus said active:true"

# ── 5. the refusals ─────────────────────────────────────────────────────────
# Each leaves data/ and secrets/ byte-identical. (The verbs against a running
# server are graded in case 6, whose restart leaves B deactivated: a verb that
# is already done exits 0 before it asks for the lock.)
# A staged event-log entry refuses delete: recovery must run before a
# directory is removed.
SA_LAST=$(ls -1 "$MA/data/events/entries" | tail -1)
cp "$MA/data/events/entries/$SA_LAST" "$MA/data/events/.staged"
SA_STAGED_BEFORE=$(sa_whole)
sa_refused sa_staged 'data/events/.staged holds an event-log entry the last start did not finish promoting' delete "$SA_DID_B"
[ "$(sa_whole)" = "$SA_STAGED_BEFORE" ] || fail 'account status: the delete refused over a staged entry changed the tree'
rm -f "$MA/data/events/.staged"
# An account's own open plan: a genesis plan refuses delete, and a status plan
# refuses all three verbs. Hand-composed, since a start cut between a plan and
# its emission cannot be timed from outside.
cp -p "$MA/data/accounts/$SA_DID_B/genesis" "$WORK/sa_genesis.saved"
cp -p "$MA/data/accounts/$SA_DID_B/status" "$WORK/sa_status.saved"
printf 'planned 1 23\n' > "$MA/data/accounts/$SA_DID_B/genesis"
sa_refused sa_open_genesis "$SA_DID_B's genesis file holds a planned event the last start did not finish announcing" delete "$SA_DID_B"
cp -p "$WORK/sa_genesis.saved" "$MA/data/accounts/$SA_DID_B/genesis"
printf 'deactivated planned 1 23\n' > "$MA/data/accounts/$SA_DID_B/status"
for SA_VERB in deactivate activate delete; do
  sa_refused "sa_open_status_$SA_VERB" "$SA_DID_B's status file holds a planned event the last start did not finish announcing" "$SA_VERB" "$SA_DID_B"
done
cp -p "$WORK/sa_status.saved" "$MA/data/accounts/$SA_DID_B/status"
# A DID this server never hosted.
for SA_VERB in deactivate activate delete; do
  sa_refused "sa_unknown_$SA_VERB" 'did:web:nobody.stop.test is not hosted here' "$SA_VERB" did:web:nobody.stop.test
done
# Already in that state: exit 0 and not one byte differs. B's deactivation
# changes the tree once; a second run follows, then each verb over a status
# no start has announced, which is refused.
sa_noop sa_act_a_again activate "$SA_DID_A" active
sa_verb sa_deact_b2 deactivate "$SA_DID_B"
sa_done sa_deact_b2 deactivate "$SA_DID_B" 'is deactivated'
sa_noop sa_deact_b_again deactivate "$SA_DID_B" deactivated
sa_refused sa_unannounced_activate "$SA_DID_B's status file holds deactivated, which no start has announced yet" activate "$SA_DID_B"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'deactivated unplanned' ] \
  || fail "account status: the refused activate left '$(cat "$MA/data/accounts/$SA_DID_B/status")', not 'deactivated unplanned'"
cp -p "$MA/data/accounts/$SA_DID_B/status" "$WORK/sa_status.unplanned"
printf 'active unplanned\n' > "$MA/data/accounts/$SA_DID_B/status"
sa_refused sa_unannounced_deactivate "$SA_DID_B's status file holds active, which no start has announced yet" deactivate "$SA_DID_B"
cp -p "$WORK/sa_status.unplanned" "$MA/data/accounts/$SA_DID_B/status"
sa_pass "refusals, each leaving data/ and secrets/ byte-identical: delete over a staged event-log entry, delete over B's open genesis plan, all three verbs over B's open status plan, and an unknown DID for each verb; 'already in that state' exits 0 with the whole tree (lock included) byte-identical for activate over active A and a second deactivate of B; and, over a status no start has announced, activate over B's deactivated unplanned and deactivate over an active unplanned, each refused as unannounced"

# ── 6. SIGKILL during the start that emits a status event ───────────────────
# sa_kill_start <label> <status before>: start pdsd over $MA and SIGKILL it as
# soon as B's status file stops reading <status before> (the start has written
# its plan and is emitting), or after 6s; B's status file and the number of
# promoted entries the kill left are in SA_KILLED.
sa_kill_start() {
  (cd "$MA" && exec "$WORK/pdsd" --hostname "$HOSTNAME" --port 0 \
    --stats-interval-ms 300) \
    >"$WORK/$1.out" 2>"$WORK/$1.err" &
  SERVER_PID=$!
  ski=0
  while [ "$(cat "$MA/data/accounts/$SA_DID_B/status" 2>/dev/null)" = "$2" ] && [ "$ski" -lt 600 ]; do
    ski=$((ski + 1))
    sleep 0.01
  done
  kill -9 "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
  SA_KILLED="'$(cat "$MA/data/accounts/$SA_DID_B/status")' with $(ls -1 "$MA/data/events/entries" | wc -l | tr -d ' ') entries"
}
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'deactivated unplanned' ] \
  || fail "account status: B's status file is not the unannounced deactivation section 5 left: $(cat "$MA/data/accounts/$SA_DID_B/status")"
sa_kill_start sa_kill1 'deactivated unplanned'
SA_KILLS="[$SA_KILLED]"
ma_start sa_kill1b
printf 'event 24 #account %s active=false status=deactivated\n' "$SA_DID_B" >> "$WORK/sa_want"
sa_log sa_kill1_log "$WORK/sa_want"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'deactivated complete' ] \
  || fail "account status: after the kill and restart B's status is not 'deactivated complete': $(cat "$MA/data/accounts/$SA_DID_B/status")"
sa_get sa_kill_status "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_B"
sa_graded sa_kill_status 200 '"active":false,"status":"deactivated"' '"rev"'
sa_get sa_kill_repo "/xrpc/com.atproto.sync.getRepo?did=$SA_DID_B"
sa_graded sa_kill_repo 400 '"error":"RepoDeactivated"'
# The verbs against this running server: its lock refuses each one that has
# something to write (B is deactivated, so activate and delete do; A is active,
# so deactivate does).
sa_refused sa_lock_activate 'is already locked by another process' activate "$SA_DID_B"
sa_refused sa_lock_delete 'is already locked by another process' delete "$SA_DID_B"
sa_refused sa_lock_deactivate 'is already locked by another process' deactivate "$SA_DID_A"
kill -0 "$SERVER_PID" 2>/dev/null || fail 'account status: a refused verb stopped the running server'
sa_pass "refused against a running server: activate and delete over the deactivated B and deactivate over the active A each said 'is already locked by another process', the server stayed up, and data/ and secrets/ were byte-identical (lock heartbeat aside) each time"
ma_stop
sa_verb sa_kill_act activate "$SA_DID_B"
sa_done sa_kill_act activate "$SA_DID_B" 'is active'
sa_kill_start sa_kill2 'active unplanned'
SA_KILLS="$SA_KILLS [$SA_KILLED]"
ma_start sa_kill2b
printf 'event 25 #account %s active=true\nevent 26 #identity %s\nevent 27 #sync %s\n' "$SA_DID_B" "$SA_DID_B" "$SA_DID_B" >> "$WORK/sa_want"
sa_log sa_kill2_log "$WORK/sa_want"
[ "$(cat "$MA/data/accounts/$SA_DID_B/status")" = 'active complete' ] \
  || fail "account status: after the kill and restart B's status is not 'active complete': $(cat "$MA/data/accounts/$SA_DID_B/status")"
sa_get sa_kill_status2 "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID_B"
sa_graded sa_kill_status2 200 '"active":true' '"status"'
ma_stop
sa_pass "SIGKILL during the start that emits a status event: killed with B's status file and the promoted entries at $SA_KILLS, a restart converged each time and the log from 0 holds '#account active=false status=deactivated' for B once (seq 24), then '#account active=true', '#identity' and '#sync' once each (seq 25, 26, 27), nothing after; each status file ended complete, and the restarted server served B as deactivated, then as active"

# ── 7. stats ────────────────────────────────────────────────────────────────
# Read from the first report of the start with B deactivated (a hosted account
# keeps its line) and of the start after C's delete (a tombstone has none).
[ "$(sort "$WORK/sa_stats_deactivated" | tr '\n' ' ')" = "did=$SA_DID_A did=$SA_DID_B did=$SA_DID_C " ] \
  || fail "account status: the stats report with B deactivated is not one line per hosted account: $(cat "$WORK/sa_stats_deactivated")"
[ "$(sort "$WORK/sa_stats_deleted" | tr '\n' ' ')" = "did=$SA_DID_A did=$SA_DID_B " ] \
  || fail "account status: the stats report after C's delete is not one line for A and one for B: $(cat "$WORK/sa_stats_deleted")"
grep -Eq '^serve: stats active=[0-9]+ unframed=[0-9]+ subscriptions=[0-9]+ accounts=2$' "$WORK/sa_serve5.out" \
  || fail 'account status: the stats line after the delete does not say accounts=2'
sa_pass "stats: the first report with B deactivated carries one 'serve: stats account' line for each of A, B and C (a deactivated account is still hosted), and the first report after C's delete carries one each for A and B, none for the tombstone, and says accounts=2"

# ── 8. an open plan resolves first, across kinds ────────────────────────────
# B holds an open status plan (composed by hand: a start cut between a plan and
# its emission cannot be timed from outside) while A, which sorts before it,
# owes a one-step status event. B's plan keeps the next sequence number: were A
# to take it, B would read the following number as already emitted and its
# event would be lost without a refusal.
MA_SAVED="$MA"
MA="$WORK/multi-stop-open"
mkdir -p "$MA/data"
SA_DID_XA='did:web:a.xo.test'
SA_DID_XB='did:web:b.xo.test'
SA_DID_XC='did:web:c.xo.test'
sa_create sa_xo_add_a "$SA_DID_XA" a.xo.test "$SA_PW_A" --token-secret
sa_create sa_xo_add_b "$SA_DID_XB" b.xo.test "$SA_PW_B"
sa_create sa_xo_add_c "$SA_DID_XC" c.xo.test "$SA_PW_C"
ma_start sa_xo1
{ sa_quartet 1 "$SA_DID_XA"; sa_quartet 5 "$SA_DID_XB"; sa_quartet 9 "$SA_DID_XC"; } > "$WORK/sa_xo_want"
sa_log sa_xo_first "$WORK/sa_xo_want"
ma_stop
sa_verb sa_xo_deact_a deactivate "$SA_DID_XA"
sa_done sa_xo_deact_a deactivate "$SA_DID_XA" 'is deactivated'
printf 'deactivated planned 1 13\n' > "$MA/data/accounts/$SA_DID_XB/status"
ma_start sa_xo2
require_empty "$WORK/sa_xo2.err" 'account status: the open-plan start'
printf 'event 13 #account %s active=false status=deactivated\nevent 14 #account %s active=false status=deactivated\n' \
  "$SA_DID_XB" "$SA_DID_XA" >> "$WORK/sa_xo_want"
sa_log sa_xo_second "$WORK/sa_xo_want"
for SA_DID in "$SA_DID_XA" "$SA_DID_XB"; do
  [ "$(cat "$MA/data/accounts/$SA_DID/status")" = 'deactivated complete' ] \
    || fail "account status: $SA_DID is not 'deactivated complete' after the start"
  sa_get sa_xo_status "/xrpc/com.atproto.sync.getRepoStatus?did=$SA_DID"
  sa_graded sa_xo_status 200 '"active":false,"status":"deactivated"'
done
ma_stop
MA="$MA_SAVED"
sa_pass "open plan first across kinds: with B holding 'deactivated planned 1 13' and A, which sorts before it, deactivated by the verb, one start emitted B's '#account active=false status=deactivated' at seq 13 and A's at seq 14, both status files complete and both served as deactivated, nothing lost"
echo "serve_e2e: the account-status section took $(($(date +%s) - SA_T0))s"

# ── one account is backed up and restored, driven through the built binary ──
#
# Three accounts made by `pdsd account add`, each scenario run with the server
# stopped between its verbs, as an operator runs them. Every scenario that
# grades what a start emitted also grades the serving path through the same
# binary for the same account, because the event log and the routes read the
# account's state from different places. The firehose is read with the
# `events-revs` mode, which states an `#account` event's hosting status and the
# revision a `#commit` or `#sync` event carries; each scenario prints one PASS
# line carrying the values it graded.

BK_T0=$(date +%s)
BK="$WORK/backup-one"
BK2="$WORK/backup-two"
BK_DID_A='did:web:a.bk.test'
BK_DID_B='did:web:b.bk.test'
BK_DID_C='did:web:c.bk.test'
BK_PW_A='alpha backup password'
BK_PW_B='bravo backup password'
BK_PW_C='charlie backup password'
mkdir -p "$BK/data"
MA="$BK"

bk_pass() {
  printf 'PASS: one account is backed up and restored, %s\n' "$1"
}

# bk_state: what a refused verb must leave as found: data/ (the lock aside, a
# running server rewrites its heartbeat), secrets/ and exports/.
bk_state() {
  ma_state
  if [ -d "$MA/exports" ]; then
    tree_digest "$MA/exports/"
  else
    echo 'no exports/'
  fi
}

# bk_content: data/ without its lock, secrets/ and exports/: what a verb that
# only reads the account leaves as found, the lock generation it takes aside.
bk_content() {
  tree_digest_but_lock "$MA/data"
  tree_digest "$MA/secrets"
  if [ -d "$MA/exports" ]; then
    tree_digest "$MA/exports/"
  else
    echo 'no exports/'
  fi
}

# bk_refused <label> <needle> <verb> <did> [flags...]: the verb is refused,
# names <needle>, prints nothing on stdout, and leaves data/, secrets/ and
# exports/ as found.
bk_refused() {
  brlabel=$1
  brneedle=$2
  shift 2
  brbefore=$(bk_state)
  sa_verb "$brlabel" "$@"
  [ "$RC" -ne 0 ] || fail "backup: $brlabel was accepted: $(cat "$WORK/$brlabel.out")"
  grep -Fq -e "$brneedle" "$WORK/$brlabel.err" \
    || fail "backup: $brlabel does not say '$brneedle': $(cat "$WORK/$brlabel.err")"
  [ ! -s "$WORK/$brlabel.out" ] || fail "backup: refused $brlabel printed to stdout: $(cat "$WORK/$brlabel.out")"
  [ "$(bk_state)" = "$brbefore" ] \
    || fail "backup: the refused $brlabel changed data/, secrets/ or exports/"
}

# bk_done <label> <what>: the verb succeeded, said how it took the data lock
# and <what> on its stdout, wrote nothing to stderr and printed no secret.
bk_done() {
  [ "$RC" -eq 0 ] || fail "backup: $1 refused: $(cat "$WORK/$1.err")"
  grep -Fq -e "$2" "$WORK/$1.out" \
    || fail "backup: $1 did not say '$2': $(cat "$WORK/$1.out")"
  grep -Eq '^account (export|import): data directory lock: [a-z]' "$WORK/$1.out" \
    || fail "backup: $1 did not say how it took the data lock: $(cat "$WORK/$1.out")"
  [ ! -s "$WORK/$1.err" ] || fail "backup: $1 wrote to stderr: $(cat "$WORK/$1.err")"
  if grep -Fq -e key.hex -e "$BK_PW_A" -e "$BK_PW_B" -e "$BK_PW_C" "$WORK/$1.out"; then
    fail "backup: $1 printed a secret: $(cat "$WORK/$1.out")"
  fi
}

# bk_log <label> <want file>: the whole log from cursor 0 is <want file> once
# each line's rev= and since= are set aside, and nothing follows it. The
# revisions are in $WORK/<label>.full, for bk_field.
bk_log() {
  blcount=$(wc -l < "$2" | tr -d ' ')
  blrc=0
  subclient events-revs "$MA_PORT" 0 "$blcount" quiet \
    >"$WORK/$1.out" 2>"$WORK/$1.err" || blrc=$?
  [ "$blrc" -eq 0 ] \
    || fail "backup: reading $blcount events ($1) failed: $(cat "$WORK/$1.out" "$WORK/$1.err")"
  grep '^event ' "$WORK/$1.out" > "$WORK/$1.full" || true
  sed -e 's/ rev=[^ ]*//' -e 's/ since=[^ ]*//' "$WORK/$1.full" > "$WORK/$1.events"
  cmp -s "$WORK/$1.events" "$2" \
    || fail "backup: the log ($1) is not the expected one: $(cat "$WORK/$1.events") (wanted $(cat "$2"))"
}

# bk_field <label> <seq> <field>: the value of <field> (rev or since) on event
# <seq> of the log bk_log read as <label>.
bk_field() {
  awk -v s="$2" -v f="$3=" '$2 == s { for (i = 1; i <= NF; i++) if (index($i, f) == 1) print substr($i, length(f) + 1) }' \
    "$WORK/$1.full"
}

# bk_status_rev <label>: the rev a getRepoStatus answer (sa_get) carries.
bk_status_rev() {
  sed -n 's/.*"rev":"\([^"]*\)".*/\1/p' "$WORK/$1.got" | head -1
}

# bk_serves <label> <did> <host or -> <password> <getRepo digest>: the serving
# path answers for an ACTIVE account the way its record says: getRepo's digest
# is <digest>, getRepoStatus is active with a rev (in $WORK/<label>.rev),
# did.json and atproto-did answer at <host> (a did:web account's), and the
# password logs in by DID, the access and refresh tokens it returns in
# BK_ACCESS and BK_REFRESH.
bk_serves() {
  bsrepo=$(client repo-digest "$MA_PORT" "$2") \
    || fail "backup: $1: getRepo for $2 failed"
  [ "$bsrepo" = "$5" ] \
    || fail "backup: $1: getRepo for $2 is '$bsrepo', not the '$5' it was before"
  sa_get "$1_status" "/xrpc/com.atproto.sync.getRepoStatus?did=$2"
  sa_graded "$1_status" 200 '"active":true' '"status"'
  bk_status_rev "$1_status" > "$WORK/$1.rev"
  [ -s "$WORK/$1.rev" ] || fail "backup: $1: getRepoStatus for $2 carries no rev: $(cat "$WORK/$1_status.got")"
  if [ "$3" != - ]; then
    client get "$MA_PORT" "$3" /.well-known/did.json > "$WORK/$1.didjson" \
      || fail "backup: $1: GET did.json at $3"
    [ "$(sed -n 1p "$WORK/$1.didjson")" = status=200 ] && grep -Fq "\"id\":\"$2\"" "$WORK/$1.didjson" \
      || fail "backup: $1: did.json at $3 is not $2's: $(cat "$WORK/$1.didjson")"
    client get "$MA_PORT" "$3" /.well-known/atproto-did > "$WORK/$1.atdid" \
      || fail "backup: $1: GET atproto-did at $3"
    [ "$(sed -n 1p "$WORK/$1.atdid")" = status=200 ] && grep -Fq "$2" "$WORK/$1.atdid" \
      || fail "backup: $1: atproto-did at $3 is not $2: $(cat "$WORK/$1.atdid")"
  fi
  bspair=$(client login "$MA_PORT" "$2" "$4") \
    || fail "backup: $1: the password does not log in to $2"
  BK_ACCESS=${bspair%% *}
  BK_REFRESH=${bspair#* }
}

# bk_refresh <token>: refreshSession presented with <token>; the status line
# and the body are in $WORK/bk_refresh.got.
bk_refresh() {
  : > "$WORK/bk_empty.json"
  client post-body "$MA_PORT" "$1" /xrpc/com.atproto.server.refreshSession "$WORK/bk_empty.json" \
    > "$WORK/bk_refresh.got" || fail 'backup: refreshSession could not be sent'
}

# bk_ls <dir>: the names in <dir>, dot names included, in byte order, on one
# line.
bk_ls() {
  LC_ALL=C ls -A "$1" | tr '\n' ' '
}

# ── set up: three accounts, records, a blob and preferences ─────────────────
sa_create bk_add_a "$BK_DID_A" a.bk.test "$BK_PW_A" --token-secret
sa_create bk_add_b "$BK_DID_B" b.bk.test "$BK_PW_B"
sa_create bk_add_c "$BK_DID_C" c.bk.test "$BK_PW_C"
ma_start bk_serve1
require_empty "$WORK/bk_serve1.err" 'backup: first start'
{ sa_quartet 1 "$BK_DID_A"; sa_quartet 5 "$BK_DID_B"; sa_quartet 9 "$BK_DID_C"; } > "$WORK/bk_want"
bk_log bk_first "$WORK/bk_want"
BK_B_PAIR=$(client login "$MA_PORT" "$BK_DID_B" "$BK_PW_B") || fail 'backup: B did not log in'
BK_B_ACCESS=${BK_B_PAIR%% *}
BK_B_REFRESH=${BK_B_PAIR#* }
BK_C_PAIR=$(client login "$MA_PORT" "$BK_DID_C" "$BK_PW_C") || fail 'backup: C did not log in'
BK_C_ACCESS=${BK_C_PAIR%% *}
BK_C_REFRESH=${BK_C_PAIR#* }
BK_A_PAIR=$(client login "$MA_PORT" "$BK_DID_A" "$BK_PW_A") || fail 'backup: A did not log in'
BK_A_ACCESS=${BK_A_PAIR%% *}
ma_write "$BK_A_ACCESS" "$BK_DID_A" bka1 200
ma_write "$BK_B_ACCESS" "$BK_DID_B" bkb1 200
ma_write "$BK_B_ACCESS" "$BK_DID_B" bkb2 200
ma_write "$BK_C_ACCESS" "$BK_DID_C" bkc1 200
BK_B_BLOB='backup blob of B, under a declared type'
BK_C_BLOB='backup blob of C'
BK_B_CID=$(client upload-blob "$MA_PORT" "$BK_B_ACCESS" text/plain "$BK_B_BLOB") \
  || fail 'backup: B blob upload'
BK_C_CID=$(client upload-blob "$MA_PORT" "$BK_C_ACCESS" application/x-bk-c "$BK_C_BLOB") \
  || fail 'backup: C blob upload'
client put-preferences "$MA_PORT" "$BK_B_ACCESS" 200 || fail 'backup: B preferences'
client get-blob "$MA_PORT" "$BK_DID_B" "$BK_B_CID" text/plain "$BK_B_BLOB" || fail 'backup: B blob before'
printf 'event 13 #commit %s\nevent 14 #commit %s\nevent 15 #commit %s\nevent 16 #commit %s\n' \
  "$BK_DID_A" "$BK_DID_B" "$BK_DID_B" "$BK_DID_C" >> "$WORK/bk_want"
BK_A_REPO=$(client repo-digest "$MA_PORT" "$BK_DID_A") || fail 'backup: A getRepo before'
BK_B_REPO=$(client repo-digest "$MA_PORT" "$BK_DID_B") || fail 'backup: B getRepo before'
BK_C_REPO=$(client repo-digest "$MA_PORT" "$BK_DID_C") || fail 'backup: C getRepo before'
sa_get bk_b_status0 "/xrpc/com.atproto.sync.getRepoStatus?did=$BK_DID_B"
BK_B_REV0=$(bk_status_rev bk_b_status0)
client get "$MA_PORT" b.bk.test /.well-known/did.json > "$WORK/bk_b_didjson0" || fail 'backup: B did.json before'
client get "$MA_PORT" b.bk.test /.well-known/atproto-did > "$WORK/bk_b_atdid0" || fail 'backup: B atproto-did before'
client get "$MA_PORT" c.bk.test /.well-known/did.json > "$WORK/bk_c_didjson0" || fail 'backup: C did.json before'
bk_log bk_written "$WORK/bk_want"
[ "$(bk_field bk_written 15 rev)" = "$BK_B_REV0" ] \
  || fail "backup: B's getRepoStatus rev $BK_B_REV0 is not its last #commit's rev $(bk_field bk_written 15 rev)"
ma_stop
BK_A_BEFORE=$({ tree_digest "$BK/data/accounts/$BK_DID_A"; tree_digest "$BK/secrets/accounts/$BK_DID_A"; })
BK_C_BEFORE=$({ tree_digest "$BK/data/accounts/$BK_DID_C"; tree_digest "$BK/secrets/accounts/$BK_DID_C"; })
bk_pass "set up: A, B and C made by account add and started (seq 1..12), then one record for A, two for B and one for C (seq 13..16), a blob and preferences for B, a blob for C; B's getRepoStatus rev $BK_B_REV0 is the rev of its last #commit"

# ── 1. export B ─────────────────────────────────────────────────────────────
# exports/ is made by the operator at 0700: no verb creates it.
install -d -m 0700 "$BK/exports"
BK_CONTENT_BEFORE=$(tree_digest_but_lock "$BK/data"; tree_digest "$BK/secrets")
sa_verb bk_export_b export "$BK_DID_B"
bk_done bk_export_b "account export: exported $BK_DID_B to exports/$BK_DID_B/; it holds the account's signing key: move it off this machine and delete it here"
[ "$(tree_digest_but_lock "$BK/data"; tree_digest "$BK/secrets")" = "$BK_CONTENT_BEFORE" ] \
  || fail 'backup: the export changed data/ or secrets/ beyond the lock'
BK_BUNDLE="$BK/exports/$BK_DID_B"
BK_B_NAMES=$(bk_ls "$BK_BUNDLE/data/accounts/$BK_DID_B")
[ "$BK_B_NAMES" = 'blobs blocks credential genesis handle head preferences ' ] \
  || fail "backup: the bundle's account directory holds '$BK_B_NAMES'"
[ -s "$BK/data/accounts/$BK_DID_B/sessions" ] \
  || fail 'backup: B has no open sessions in the source, so the bundle proves nothing about them'
[ "$(bk_ls "$BK_BUNDLE")" = 'data secrets ' ] || fail "backup: the bundle holds more than data and secrets: $(bk_ls "$BK_BUNDLE")"
[ "$(bk_ls "$BK_BUNDLE/secrets/accounts/$BK_DID_B")" = 'key.hex ' ] \
  || fail "backup: the bundle's secrets hold more than the key: $(bk_ls "$BK_BUNDLE/secrets/accounts/$BK_DID_B")"
[ "$(file_mode "$BK_BUNDLE/secrets/accounts/$BK_DID_B/key.hex")" = 600 ] \
  || fail "backup: the bundle's key is mode $(file_mode "$BK_BUNDLE/secrets/accounts/$BK_DID_B/key.hex")"
# Blocks and blobs are public content and are written at the mode the store
# gives them (0644); every other file the bundle holds is owner-only.
[ -z "$(find "$BK_BUNDLE" -type f ! -perm 600 ! -path '*/blocks/*' ! -path '*/blobs/*')" ] \
  || fail "backup: a bundle file is not 0600: $(find "$BK_BUNDLE" -type f ! -perm 600 ! -path '*/blocks/*' ! -path '*/blobs/*')"
cmp -s "$BK_BUNDLE/secrets/accounts/$BK_DID_B/key.hex" "$BK/secrets/accounts/$BK_DID_B/key.hex" \
  || fail "backup: the bundle's key is not B's key"
[ "$(file_mode "$BK/exports")" = 700 ] || fail "backup: exports/ is mode $(file_mode "$BK/exports")"
[ -z "$(bk_ls "$BK/exports/.staging")" ] || fail "backup: exports/.staging is not empty: $(bk_ls "$BK/exports/.staging")"
[ "$(bk_ls "$BK/exports")" = ".staging $BK_DID_B " ] \
  || fail "backup: exports/ holds '$(bk_ls "$BK/exports")'"
bk_pass "export B: the verb printed its one line and no secret, the bundle holds data/accounts/B ($BK_B_NAMES) and secrets/accounts/B/key.hex alone, B's open sessions and no password were left behind, every file but the public blocks and blobs is 0600 under an exports/ at 0700 with an empty .staging, the key is B's own, and data/ and secrets/ are byte-identical apart from the lock"

# ── 2. restore B over itself: delete, start, remove the tombstone, import ───
# A bundle cut out of a whole backup carries the account's sessions file; B's
# is copied in so that the import is graded on leaving it behind.
cp -p "$BK/data/accounts/$BK_DID_B/sessions" "$BK_BUNDLE/data/accounts/$BK_DID_B/sessions"
BK_EXPORTS_BEFORE=$(tree_digest "$BK/exports/")
sa_verb bk_del_b delete "$BK_DID_B"
sa_done bk_del_b delete "$BK_DID_B" "is deleted: its content, key and password are removed, and data/accounts/.deleted/$BK_DID_B/ is its tombstone; the next start emits #account active=false status=deleted"
ma_start bk_serve2
require_empty "$WORK/bk_serve2.err" 'backup: the start after the delete'
printf 'event 17 #account %s active=false status=deleted\n' "$BK_DID_B" >> "$WORK/bk_want"
bk_log bk_deleted_log "$WORK/bk_want"
sa_get bk_b_gone "/xrpc/com.atproto.sync.getRepoStatus?did=$BK_DID_B"
sa_graded bk_b_gone 400 '"error":"RepoNotFound"'
ma_stop
[ "$(cat "$BK/data/accounts/.deleted/$BK_DID_B/status")" = 'deleted complete' ] \
  || fail "backup: B's tombstone is not 'deleted complete' after the start: $(cat "$BK/data/accounts/.deleted/$BK_DID_B/status")"
rm -r "$BK/data/accounts/.deleted/$BK_DID_B"
sa_verb bk_import_b import "$BK_DID_B" --hostname "$HOSTNAME"
bk_done bk_import_b "account import: imported $BK_DID_B with handle b.bk.test; the next start announces it with #account active=true, #identity and #sync of its head, and no #commit"
[ "$(tree_digest "$BK/exports/")" = "$BK_EXPORTS_BEFORE" ] || fail 'backup: the import changed exports/'
BK_B_NAMES=$(bk_ls "$BK/data/accounts/$BK_DID_B")
[ "$BK_B_NAMES" = 'blobs blocks credential genesis handle head preferences status ' ] \
  || fail "backup: the imported account directory holds '$BK_B_NAMES' (the planted sessions file must not be carried)"
[ "$(cat "$BK/data/accounts/$BK_DID_B/genesis")" = complete ] \
  || fail "backup: the imported genesis file is not 'complete': $(cat "$BK/data/accounts/$BK_DID_B/genesis")"
[ "$(cat "$BK/data/accounts/$BK_DID_B/status")" = 'active unplanned' ] \
  || fail "backup: the imported status file is not 'active unplanned': $(cat "$BK/data/accounts/$BK_DID_B/status")"
[ "$(file_mode "$BK/secrets/accounts/$BK_DID_B/key.hex")" = 600 ] \
  || fail "backup: the imported key is mode $(file_mode "$BK/secrets/accounts/$BK_DID_B/key.hex")"
cmp -s "$BK/secrets/accounts/$BK_DID_B/key.hex" "$BK_BUNDLE/secrets/accounts/$BK_DID_B/key.hex" \
  || fail "backup: the imported key is not the bundle's"
ma_start bk_serve3
require_empty "$WORK/bk_serve3.err" 'backup: the start after the import'
printf 'event 18 #account %s active=true\nevent 19 #identity %s\nevent 20 #sync %s\n' \
  "$BK_DID_B" "$BK_DID_B" "$BK_DID_B" >> "$WORK/bk_want"
bk_log bk_import_log "$WORK/bk_want"
BK_SYNC_REV=$(bk_field bk_import_log 20 rev)
[ "$BK_SYNC_REV" = "$BK_B_REV0" ] \
  || fail "backup: the #sync's rev '$BK_SYNC_REV' is not the head's rev '$BK_B_REV0' it had before the export"
bk_serves bk_b_restored "$BK_DID_B" b.bk.test "$BK_PW_B" "$BK_B_REPO"
[ "$(cat "$WORK/bk_b_restored.rev")" = "$BK_SYNC_REV" ] \
  || fail "backup: getRepoStatus rev $(cat "$WORK/bk_b_restored.rev") is not the #sync's rev $BK_SYNC_REV"
cmp -s "$WORK/bk_b_didjson0" "$WORK/bk_b_restored.didjson" || fail "backup: B's did.json is not what it was before the export"
cmp -s "$WORK/bk_b_atdid0" "$WORK/bk_b_restored.atdid" || fail "backup: B's atproto-did is not what it was before the export"
client get-blob "$MA_PORT" "$BK_DID_B" "$BK_B_CID" text/plain "$BK_B_BLOB" || fail 'backup: the restored B lost its blob or its media type'
client get-preferences "$MA_PORT" "$BK_ACCESS" fixture || fail "backup: the restored B lost its preferences"
bk_refresh "$BK_B_REFRESH"
[ "$(sed -n 1p "$WORK/bk_refresh.got")" = status=401 ] \
  || fail "backup: B's refresh token from before the export was not refused: $(cat "$WORK/bk_refresh.got")"
ma_write "$BK_ACCESS" "$BK_DID_B" bkb3 200
printf 'event 21 #commit %s\n' "$BK_DID_B" >> "$WORK/bk_want"
bk_log bk_after_write "$WORK/bk_want"
[ "$(bk_field bk_after_write 21 since)" = "$BK_SYNC_REV" ] \
  || fail "backup: B's first write after the restore has since '$(bk_field bk_after_write 21 since)', not the imported head's rev $BK_SYNC_REV"
[ "$(bk_field bk_after_write 21 rev)" != "$BK_SYNC_REV" ] || fail "backup: B's write did not move its rev"
bk_refresh "$BK_REFRESH"
[ "$(sed -n 1p "$WORK/bk_refresh.got")" = status=200 ] \
  || fail "backup: the refresh token of a new login was not accepted: $(cat "$WORK/bk_refresh.got")"
ma_stop
[ "$({ tree_digest "$BK/data/accounts/$BK_DID_A"; tree_digest "$BK/secrets/accounts/$BK_DID_A"; })" = "$BK_A_BEFORE" ] \
  || fail 'backup: restoring B changed A'
[ "$({ tree_digest "$BK/data/accounts/$BK_DID_C"; tree_digest "$BK/secrets/accounts/$BK_DID_C"; })" = "$BK_C_BEFORE" ] \
  || fail 'backup: restoring B changed C'
bk_pass "restore B over itself: delete, a start that emitted '#account active=false status=deleted' once (seq 17) and left a 'deleted complete' tombstone, the tombstone removed by hand, then import and a start that emitted '#account active=true', '#identity' and '#sync' for B once each (seq 18, 19, 20) and no #commit, with a sessions file planted in the bundle not carried (genesis complete, status 'active unplanned', key 0600); through the binary getRepo is byte-identical to its digest before the export, getRepoStatus is active with the #sync's rev $BK_SYNC_REV, did.json and atproto-did are byte-identical to before, the blob is back under text/plain, the preferences are back, B's password logs in, its pre-export refresh token is refused 401 and a new one is accepted, B's next write is #commit seq 21 whose since is $BK_SYNC_REV, and A and C are byte-identical throughout"

# ── 3. migrate C to a second server: its own data directory, log and secret ─
sa_verb bk_export_c export "$BK_DID_C"
bk_done bk_export_c "account export: exported $BK_DID_C to exports/$BK_DID_C/; it holds the account's signing key: move it off this machine and delete it here"
# The second server's directory is prepared as an operator prepares one: its
# own session-token secret, secrets/accounts/ (an import places the key there
# and never makes the directory), exports/ at 0700, and the bundle moved in.
mkdir -p "$BK2/data"
(cd "$BK2" && "$WORK/pdsd" keygen --token-secret) >"$WORK/bk_keygen2.out" 2>"$WORK/bk_keygen2.err" \
  || fail "backup: the second server's keygen --token-secret failed: $(cat "$WORK/bk_keygen2.err")"
mkdir -p "$BK2/secrets/accounts"
install -d -m 0700 "$BK2/exports"
cp -Rp "$BK/exports/$BK_DID_C" "$BK2/exports/"
if cmp -s "$BK/secrets/token.hex" "$BK2/secrets/token.hex"; then
  fail 'backup: the two servers share a session-token secret'
fi
MA="$BK2"
sa_verb bk_import_c import "$BK_DID_C" --hostname "$HOSTNAME"
bk_done bk_import_c "account import: imported $BK_DID_C with handle c.bk.test; the next start announces it with #account active=true, #identity and #sync of its head, and no #commit"
[ ! -e "$BK2/data/accounts/$BK_DID_C/sessions" ] || fail 'backup: the migrated account carries a sessions file'
ma_start bk_serve_second
require_empty "$WORK/bk_serve_second.err" 'backup: the second server start'
printf 'event 1 #account %s active=true\nevent 2 #identity %s\nevent 3 #sync %s\n' \
  "$BK_DID_C" "$BK_DID_C" "$BK_DID_C" > "$WORK/bk_want2"
bk_log bk_second_log "$WORK/bk_want2"
bk_serves bk_c_migrated "$BK_DID_C" c.bk.test "$BK_PW_C" "$BK_C_REPO"
[ "$(cat "$WORK/bk_c_migrated.rev")" = "$(bk_field bk_second_log 3 rev)" ] \
  || fail "backup: the second server's getRepoStatus rev is not its #sync's rev"
[ "$(bk_field bk_second_log 3 rev)" = "$(bk_field bk_written 16 rev)" ] \
  || fail "backup: the #sync of the migrated C is not at the rev of its last #commit on the first server"
cmp -s "$WORK/bk_c_didjson0" "$WORK/bk_c_migrated.didjson" || fail "backup: C's did.json is not what the first server answered"
client get-blob "$MA_PORT" "$BK_DID_C" "$BK_C_CID" application/x-bk-c "$BK_C_BLOB" || fail 'backup: the migrated C lost its blob'
client get-auth "$MA_PORT" "$BK_C_ACCESS" /xrpc/com.atproto.server.getSession > "$WORK/bk_foreign.got" \
  || fail "backup: getSession with the first server's access token could not be sent"
[ "$(sed -n 1p "$WORK/bk_foreign.got")" = status=401 ] \
  || fail "backup: the second server admitted an access token the first one minted: $(cat "$WORK/bk_foreign.got")"
bk_refresh "$BK_C_REFRESH"
[ "$(sed -n 1p "$WORK/bk_refresh.got")" = status=401 ] \
  || fail "backup: the second server admitted a refresh token the first one minted: $(cat "$WORK/bk_refresh.got")"
client get-auth "$MA_PORT" "$BK_ACCESS" /xrpc/com.atproto.server.getSession > "$WORK/bk_own.got" \
  || fail "backup: getSession with the second server's own token"
[ "$(sed -n 1p "$WORK/bk_own.got")" = status=200 ] \
  || fail "backup: the second server refused its own token: $(cat "$WORK/bk_own.got")"
sa_get bk_a_elsewhere "/xrpc/com.atproto.sync.getRepoStatus?did=$BK_DID_A"
sa_graded bk_a_elsewhere 400 '"error":"RepoNotFound"'
ma_stop
MA="$BK"
[ "$({ tree_digest "$BK/data/accounts/$BK_DID_C"; tree_digest "$BK/secrets/accounts/$BK_DID_C"; })" = "$BK_C_BEFORE" ] \
  || fail 'backup: migrating C changed C on the first server'
bk_pass "migrate C: exported from the first server and imported into a second data directory with its own session-token secret and no history, whose first start emitted '#account active=true', '#identity' and '#sync' for C alone (seq 1, 2, 3, no #commit); through the second server getRepo is byte-identical to the first server's, getRepoStatus carries the #sync's rev, which is the rev of C's last #commit on the first server, did.json is byte-identical, the blob is back under application/x-bk-c, C's password logs in, an access token and a refresh token minted by the first server are each refused 401 while the second server's own is admitted, A is not hosted there, and C on the first server is byte-identical"

# ── 4. a deactivated bundle, restored over itself ───────────────────────────
sa_verb bk_deact_a deactivate "$BK_DID_A"
sa_done bk_deact_a deactivate "$BK_DID_A" 'is deactivated; the next start emits #account active=false status=deactivated'
ma_start bk_serve4
printf 'event 22 #account %s active=false status=deactivated\n' "$BK_DID_A" >> "$WORK/bk_want"
bk_log bk_deact_log "$WORK/bk_want"
ma_stop
sa_verb bk_export_a export "$BK_DID_A"
bk_done bk_export_a "account export: exported $BK_DID_A to exports/$BK_DID_A/; it holds the account's signing key: move it off this machine and delete it here"
[ "$(cat "$BK/exports/$BK_DID_A/data/accounts/$BK_DID_A/status")" = 'deactivated complete' ] \
  || fail "backup: the bundle's status is not 'deactivated complete': $(cat "$BK/exports/$BK_DID_A/data/accounts/$BK_DID_A/status")"
sa_verb bk_del_a delete "$BK_DID_A"
sa_done bk_del_a delete "$BK_DID_A" "is deleted: its content, key and password are removed, and data/accounts/.deleted/$BK_DID_A/ is its tombstone; the next start emits #account active=false status=deleted"
ma_start bk_serve5
printf 'event 23 #account %s active=false status=deleted\n' "$BK_DID_A" >> "$WORK/bk_want"
bk_log bk_del_a_log "$WORK/bk_want"
ma_stop
rm -r "$BK/data/accounts/.deleted/$BK_DID_A"
sa_verb bk_import_a import "$BK_DID_A" --hostname "$HOSTNAME"
bk_done bk_import_a "account import: imported $BK_DID_A with handle a.bk.test; the next start announces it with #account active=false status=deactivated, and no #commit"
[ "$(cat "$BK/data/accounts/$BK_DID_A/status")" = 'deactivated unplanned' ] \
  || fail "backup: the imported status is not 'deactivated unplanned': $(cat "$BK/data/accounts/$BK_DID_A/status")"
ma_start bk_serve6
require_empty "$WORK/bk_serve6.err" 'backup: the start after the deactivated import'
printf 'event 24 #account %s active=false status=deactivated\n' "$BK_DID_A" >> "$WORK/bk_want"
bk_log bk_deact_import_log "$WORK/bk_want"
sa_get bk_a_status "/xrpc/com.atproto.sync.getRepoStatus?did=$BK_DID_A"
sa_graded bk_a_status 200 '"active":false,"status":"deactivated"' '"rev"'
sa_get bk_a_repo "/xrpc/com.atproto.sync.getRepo?did=$BK_DID_A"
sa_graded bk_a_repo 400 '"error":"RepoDeactivated"'
sa_login bk_a_login "$BK_DID_A" "$BK_PW_A"
sa_graded bk_a_login 200 '"accessJwt"'
BK_A_TOKEN=$(sa_token bk_a_login)
client write "$MA_PORT" "$BK_A_TOKEN" "$BK_DID_A" "$COLLECTION" bka2 401 >/dev/null \
  || fail "backup: a write to the restored deactivated A was not refused 401"
ma_stop
ma_start bk_serve7
bk_log bk_deact_import_again "$WORK/bk_want"
ma_stop
[ "$(cat "$BK/data/accounts/$BK_DID_A/status")" = 'deactivated complete' ] \
  || fail "backup: A's status after the start is not 'deactivated complete': $(cat "$BK/data/accounts/$BK_DID_A/status")"
bk_pass "a deactivated bundle: A deactivated (seq 22), exported with status 'deactivated complete', deleted (seq 23) and imported over itself, whose start emitted one '#account active=false status=deactivated' (seq 24) and no #identity or #sync, and a further start added nothing; through the binary getRepoStatus said active:false/deactivated with no rev, getRepo was RepoDeactivated 400, A's password logged in and a write was refused 401"

# ── 5. the refusals, through the binary ─────────────────────────────────────
# Each leaves data/, secrets/ and exports/ byte-identical. D is a did:plc
# account, added here to be deleted: its tombstone is what the import's
# tombstone refusals are graded over, in the DID's own case and in another.
BK_DID_D='did:plc:abcdefghijklmnopqrstuvwx'
BK_DID_D_UPPER='did:plc:ABCDEFGHIJKLMNOPQRSTUVWX'
BK_PW_D='delta backup password'

# bk_says <label> <needle>: the refusal <label> also says <needle>.
bk_says() {
  grep -Fq -e "$2" "$WORK/$1.err" || fail "backup: $1 does not also say '$2': $(cat "$WORK/$1.err")"
}

bk_refused bk_ref_export_exists "exports/$BK_DID_B already exists, and an export never overwrites a bundle" export "$BK_DID_B"
bk_refused bk_ref_export_unknown 'did:web:nobody.bk.test is not hosted by this data directory' export did:web:nobody.bk.test
bk_refused bk_ref_import_hosted "$BK_DID_B is already hosted (data/accounts/$BK_DID_B/ exists), and an import never replaces a hosted account" import "$BK_DID_B" --hostname "$HOSTNAME"
bk_says bk_ref_import_hosted 'To restore it from this bundle, delete it, start the server once and stop it, remove its tombstone, then import'
chmod 755 "$BK/exports"
bk_refused bk_ref_export_wide 'exports/ is mode 0755, readable by accounts other than its owner' export "$BK_DID_C"
bk_refused bk_ref_import_wide 'exports/ is mode 0755, readable by accounts other than its owner' import "$BK_DID_D" --hostname "$HOSTNAME"
chmod 700 "$BK/exports"
mv "$BK/exports" "$BK/exports.aside"
bk_refused bk_ref_export_no_exports 'exports/ is not a directory this run can examine' export "$BK_DID_C"
bk_says bk_ref_export_no_exports 'install -d -m 0700 -o pds -g pds /opt/pds/exports'
bk_refused bk_ref_import_no_exports 'exports/ is not a directory this run can examine' import "$BK_DID_D" --hostname "$HOSTNAME"
mv "$BK/exports.aside" "$BK/exports"

ma_keygen "$MA" "$BK_DID_D" d.bk.test
ma_password "$MA" "$BK_DID_D" "$BK_PW_D"
ma_add "$MA" bk_add_d "$BK_DID_D" d.bk.test
[ "$RC" -eq 0 ] || fail "backup: account add of D refused: $(cat "$WORK/bk_add_d.err")"
ma_start bk_serve8
require_empty "$WORK/bk_serve8.err" 'backup: the start that announces D'
{ sa_quartet 25 "$BK_DID_D"; } > "$WORK/bk_want_d"
cat "$WORK/bk_want_d" >> "$WORK/bk_want"
bk_log bk_d_log "$WORK/bk_want"
BK_D_REPO=$(client repo-digest "$MA_PORT" "$BK_DID_D") || fail 'backup: D getRepo before'
ma_stop
sa_verb bk_export_d export "$BK_DID_D"
bk_done bk_export_d "account export: exported $BK_DID_D to exports/$BK_DID_D/; it holds the account's signing key: move it off this machine and delete it here"
sa_verb bk_del_d delete "$BK_DID_D"
sa_done bk_del_d delete "$BK_DID_D" "is deleted: its content, key and password are removed, and data/accounts/.deleted/$BK_DID_D/ is its tombstone; the next start emits #account active=false status=deleted"
# The tombstone's deletion has not been announced yet: the remedy is a start.
bk_refused bk_ref_tomb_unannounced "$BK_DID_D was deleted from this server, and data/accounts/.deleted/$BK_DID_D/ is its tombstone" import "$BK_DID_D" --hostname "$HOSTNAME"
bk_says bk_ref_tomb_unannounced 'Its deletion has not been announced yet: start the server once and stop it, so it is, then remove that tombstone by hand and import again.'
bk_refused bk_ref_tomb_case_unannounced "$BK_DID_D_UPPER differs only by case from the deleted account whose tombstone is data/accounts/.deleted/$BK_DID_D/" import "$BK_DID_D_UPPER" --hostname "$HOSTNAME"
bk_says bk_ref_tomb_case_unannounced 'Its deletion has not been announced yet: start the server once and stop it'
ma_start bk_serve9
require_empty "$WORK/bk_serve9.err" 'backup: the start that announces the delete of D'
printf 'event 29 #account %s active=false status=deleted\n' "$BK_DID_D" >> "$WORK/bk_want"
bk_log bk_d_deleted_log "$WORK/bk_want"
ma_stop
[ "$(cat "$BK/data/accounts/.deleted/$BK_DID_D/status")" = 'deleted complete' ] \
  || fail "backup: D's tombstone is not 'deleted complete': $(cat "$BK/data/accounts/.deleted/$BK_DID_D/status")"
bk_refused bk_ref_tomb_announced "$BK_DID_D was deleted from this server, and data/accounts/.deleted/$BK_DID_D/ is its tombstone" import "$BK_DID_D" --hostname "$HOSTNAME"
bk_says bk_ref_tomb_announced 'Its deletion has been announced: to host the DID again, remove that tombstone by hand, then import again.'
bk_refused bk_ref_tomb_case_announced "$BK_DID_D_UPPER differs only by case from the deleted account whose tombstone is data/accounts/.deleted/$BK_DID_D/" import "$BK_DID_D_UPPER" --hostname "$HOSTNAME"
bk_says bk_ref_tomb_case_announced 'Its deletion has been announced: to host the DID again, remove that tombstone by hand, then import again.'
bk_refused bk_ref_export_tombstoned "$BK_DID_D was deleted from this server, and data/accounts/.deleted/$BK_DID_D/ is its tombstone; a deleted account has no content left to export" export "$BK_DID_D"
rm -r "$BK/data/accounts/.deleted/$BK_DID_D"
# A staged event-log entry: recovery decides it by the heads hosted when it
# runs, which an import would change.
BK_LAST=$(ls -1 "$BK/data/events/entries" | tail -1)
cp "$BK/data/events/entries/$BK_LAST" "$BK/data/events/.staged"
bk_refused bk_ref_staged 'data/events/.staged holds an event-log entry the last start did not finish promoting' import "$BK_DID_D" --hostname "$HOSTNAME"
rm -f "$BK/data/events/.staged"
# A bundle whose key does not verify its repository: B's key in D's bundle.
BK_D_KEY="$BK/exports/$BK_DID_D/secrets/accounts/$BK_DID_D/key.hex"
cp -p "$BK_D_KEY" "$WORK/bk_key_d.saved"
cp "$BK/secrets/accounts/$BK_DID_B/key.hex" "$BK_D_KEY"
bk_refused bk_ref_wrong_key "the bundle's repository does not load under the bundle's signing key the way a start loads it" import "$BK_DID_D" --hostname "$HOSTNAME"
cp "$WORK/bk_key_d.saved" "$BK_D_KEY"
# A bundle with a link that leaves exports/*.
BK_D_HANDLE="$BK/exports/$BK_DID_D/data/accounts/$BK_DID_D/handle"
mv "$BK_D_HANDLE" "$WORK/bk_handle_d.saved"
cp -p "$WORK/bk_handle_d.saved" "$WORK/bk_outside_handle"
ln -s "$WORK/bk_outside_handle" "$BK_D_HANDLE"
bk_refused bk_ref_link_out 'is outside the granted authority' import "$BK_DID_D" --hostname "$HOSTNAME"
rm "$BK_D_HANDLE"
mv "$WORK/bk_handle_d.saved" "$BK_D_HANDLE"
# Each verb against a running server: the lock refuses both, which reach it
# because the DIDs are ones the plan accepts (C has no bundle, D is neither
# hosted nor tombstoned).
rm -r "$BK/exports/$BK_DID_C"
ma_start bk_serve10
bk_refused bk_ref_export_running 'is already locked by another process' export "$BK_DID_C"
bk_refused bk_ref_import_running 'is already locked by another process' import "$BK_DID_D" --hostname "$HOSTNAME"
kill -0 "$SERVER_PID" 2>/dev/null || fail 'backup: a refused verb stopped the running server'
ma_stop
bk_pass "the refusals, each leaving data/, secrets/ and exports/ byte-identical: export over an existing bundle, of an unknown DID and of a tombstoned one, import of a hosted DID (naming the delete-first procedure), exports/ at 0755 for each verb and exports/ absent for each (naming the install command), import over a tombstone in the DID's own case and in another, each with the remedy for a deletion not yet announced (start once) and for one announced (remove it by hand), import over a staged event-log entry, over a bundle whose key does not verify its repository, and over a bundle holding a link out of exports/*, and each verb against a running server, which said 'is already locked by another process' while the server stayed up"

# ── 6. SIGKILL at each durable step of the import, and during the start ─────
# B's bundle is imported into fresh data directories, each killed the moment
# the next durable step shows on disk: the layout, the key, the staged
# account, the published account. The import is then run again, as the
# operator is told to, and the server started: it hosts B, announces it once,
# and serves it. A verb cannot be cut at a chosen instruction from outside, so
# what each kill left is recorded and the steps' order is graded by the
# directory listings.

# bk_fresh <dir>: an operator's fresh data directory: its own session-token
# secret, secrets/accounts/, exports/ at 0700 holding B's bundle.
bk_fresh() {
  mkdir -p "$1/data"
  (cd "$1" && "$WORK/pdsd" keygen --token-secret) >"$WORK/bk_keygen.out" 2>"$WORK/bk_keygen.err" \
    || fail "backup: keygen --token-secret failed: $(cat "$WORK/bk_keygen.err")"
  mkdir -p "$1/secrets/accounts"
  install -d -m 0700 "$1/exports"
  cp -Rp "$BK/exports/$BK_DID_B" "$1/exports/"
}

# bk_kill_import <label> <path under $MA>: run the import of B and SIGKILL it
# as soon as <path> exists; BK_KILLED says what it left.
bk_kill_import() {
  (cd "$MA" && exec "$WORK/pdsd" account import --did "$BK_DID_B" --hostname "$HOSTNAME") \
    >"$WORK/$1.out" 2>"$WORK/$1.err" &
  bkkpid=$!
  bkki=0
  while [ ! -e "$MA/$2" ] && kill -0 "$bkkpid" 2>/dev/null && [ "$bkki" -lt 1000000 ]; do
    bkki=$((bkki + 1))
  done
  kill -9 "$bkkpid" 2>/dev/null || true
  wait "$bkkpid" 2>/dev/null || true
  BK_KILLED="layout=$([ -e "$MA/data/layout" ] && echo yes || echo no) key=$([ -e "$MA/secrets/accounts/$BK_DID_B/key.hex" ] && echo yes || echo no) staged=$([ -e "$MA/data/accounts/.staging/$BK_DID_B" ] && echo yes || echo no) hosted=$([ -e "$MA/data/accounts/$BK_DID_B" ] && echo yes || echo no)"
}

# bk_converge <label>: the import run again and then a start, over a
# directory a kill left: B is hosted, announced once, and served.
bk_converge() {
  sa_verb "$1_rerun" import "$BK_DID_B" --hostname "$HOSTNAME"
  if [ "$RC" -eq 0 ]; then
    BK_RERUN='the re-run imported it'
  else
    grep -Fq "$BK_DID_B is already hosted" "$WORK/$1_rerun.err" \
      || fail "backup: the re-run after the kill ($1) neither imported nor said 'already hosted': $(cat "$WORK/$1_rerun.err")"
    BK_RERUN='the re-run said it was already hosted'
  fi
  ma_start "$1_start"
  require_empty "$WORK/$1_start.err" "backup: the start after the kill ($1)"
  printf 'event 1 #account %s active=true\nevent 2 #identity %s\nevent 3 #sync %s\n' \
    "$BK_DID_B" "$BK_DID_B" "$BK_DID_B" > "$WORK/$1_want"
  bk_log "$1_log" "$WORK/$1_want"
  bk_serves "$1_serves" "$BK_DID_B" b.bk.test "$BK_PW_B" "$BK_B_REPO"
  [ "$(cat "$WORK/$1_serves.rev")" = "$(bk_field "$1_log" 3 rev)" ] \
    || fail "backup: after the kill ($1) getRepoStatus rev is not the #sync's rev"
  cmp -s "$WORK/bk_b_didjson0" "$WORK/$1_serves.didjson" || fail "backup: after the kill ($1) B's did.json differs from before the export"
  ma_stop
  [ "$(cat "$MA/data/accounts/$BK_DID_B/status")" = 'active complete' ] \
    || fail "backup: after the kill ($1) B's status is not 'active complete': $(cat "$MA/data/accounts/$BK_DID_B/status")"
}

BK_KILLS=''
BK_UNHOSTED=0
for BK_POINT in data/layout "secrets/accounts/$BK_DID_B/key.hex" "data/accounts/.staging/$BK_DID_B" "data/accounts/$BK_DID_B"; do
  BK3="$WORK/backup-kill-$(printf '%s' "$BK_POINT" | tr '/:' '--')"
  bk_fresh "$BK3"
  MA="$BK3"
  bk_kill_import bk_kill_import "$BK_POINT"
  BK_KILLS="$BK_KILLS [at $BK_POINT: $BK_KILLED"
  case "$BK_KILLED" in *hosted=no) BK_UNHOSTED=$((BK_UNHOSTED + 1)) ;; esac
  bk_converge bk_kill_import
  BK_KILLS="$BK_KILLS; $BK_RERUN]"
  echo "backup: killed at $BK_POINT: $BK_KILLED; $BK_RERUN"
done
MA="$BK"
[ "$BK_UNHOSTED" -ge 1 ] || fail "backup: every kill landed after the import published the account, so none of them cut it short:$BK_KILLS"

# During the start that emits the announcement: the import is complete, the
# start is killed as soon as B's status file stops reading 'active unplanned'.
BK4="$WORK/backup-kill-start"
bk_fresh "$BK4"
MA="$BK4"
sa_verb bk_kill_start_import import "$BK_DID_B" --hostname "$HOSTNAME"
bk_done bk_kill_start_import "account import: imported $BK_DID_B"
(cd "$MA" && exec "$WORK/pdsd" --hostname "$HOSTNAME" --port 0 --stats-interval-ms 300) \
  >"$WORK/bk_kill_start.out" 2>"$WORK/bk_kill_start.err" &
SERVER_PID=$!
BK_I=0
while [ "$(cat "$MA/data/accounts/$BK_DID_B/status" 2>/dev/null)" = 'active unplanned' ] && [ "$BK_I" -lt 600 ]; do
  BK_I=$((BK_I + 1))
  sleep 0.01
done
kill -9 "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""
BK_START_KILLED="status '$(cat "$MA/data/accounts/$BK_DID_B/status")' with $(ls -1 "$MA/data/events/entries" 2>/dev/null | wc -l | tr -d ' ') entries"
ma_start bk_kill_start2
printf 'event 1 #account %s active=true\nevent 2 #identity %s\nevent 3 #sync %s\n' \
  "$BK_DID_B" "$BK_DID_B" "$BK_DID_B" > "$WORK/bk_kill_start_want"
bk_log bk_kill_start_log "$WORK/bk_kill_start_want"
bk_serves bk_kill_start_serves "$BK_DID_B" b.bk.test "$BK_PW_B" "$BK_B_REPO"
ma_stop
[ "$(cat "$MA/data/accounts/$BK_DID_B/status")" = 'active complete' ] \
  || fail "backup: after the kill during the start B's status is not 'active complete': $(cat "$MA/data/accounts/$BK_DID_B/status")"
MA="$BK"
bk_pass "SIGKILL: the import of B into a fresh data directory killed as each durable step showed, then run again and started, converged every time to one '#account active=true', '#identity' and '#sync' for B (seq 1..3, no #commit), served through the binary with getRepo byte-identical, a rev equal to the #sync's and B's did.json as before:$BK_KILLS; and a start killed with B's status file at $BK_START_KILLED restarted to the same three events once and 'active complete'"

# ── 7. a bundle cut from a whole-directory backup ───────────────────────────
# Case 33's backup (a stopped server's data/ and the account's key) is made an
# archive laid out as the deployment documents, `data` and `secrets` side by
# side, and the account's bundle is cut out of it with `tar -xpf`, into an
# exports/ that is a symbolic link to a directory elsewhere: the grant's root
# is that directory. The data directory it is imported into has never seen
# the account.
BK_WHOLE="$WORK/backup-whole"
mkdir -p "$BK_WHOLE/root/secrets/accounts/$DID"
cp -Rp "$BACKUP/data" "$BK_WHOLE/root/data"
cp -p "$BACKUP/key.hex" "$BK_WHOLE/root/secrets/accounts/$DID/key.hex"
cp -p "$BACKUP/token.hex" "$BK_WHOLE/root/secrets/token.hex"
tar -cpf "$BK_WHOLE/whole.tar" -C "$BK_WHOLE/root" data secrets
BK_SESSIONS_IN_BACKUP=$(tar -tf "$BK_WHOLE/whole.tar" | grep -c "accounts/$DID/sessions\$" || true)
BK5="$WORK/backup-from-whole"
BK_ELSEWHERE="$WORK/backup-exports-elsewhere"
mkdir -p "$BK5/data"
(cd "$BK5" && "$WORK/pdsd" keygen --token-secret) >"$WORK/bk_keygen5.out" 2>"$WORK/bk_keygen5.err" \
  || fail "backup: keygen --token-secret failed: $(cat "$WORK/bk_keygen5.err")"
mkdir -p "$BK5/secrets/accounts"
install -d -m 0700 "$BK_ELSEWHERE"
ln -s "$BK_ELSEWHERE" "$BK5/exports"
mkdir "$BK5/exports/$DID"
tar -xpf "$BK_WHOLE/whole.tar" -C "$BK5/exports/$DID" "data/accounts/$DID" "secrets/accounts/$DID/key.hex"
MA="$BK5"
sa_verb bk_import_whole import "$DID" --hostname "$HOSTNAME"
bk_done bk_import_whole "account import: imported $DID with handle $HANDLE; the next start announces it with #account active=true, #identity and #sync of its head, and no #commit"
BK_W_NAMES=$(bk_ls "$BK5/data/accounts/$DID")
[ "$BK_W_NAMES" = 'blobs blocks credential genesis handle head preferences status ' ] \
  || [ "$BK_W_NAMES" = 'blobs blocks credential genesis handle head status ' ] \
  || fail "backup: the account imported from the backup holds '$BK_W_NAMES' (a sessions file must not be carried)"
[ -L "$BK5/exports" ] || fail 'backup: exports/ is no longer a symbolic link'
ma_start bk_serve_whole
require_empty "$WORK/bk_serve_whole.err" 'backup: the start over the account cut from a backup'
printf 'event 1 #account %s active=true\nevent 2 #identity %s\nevent 3 #sync %s\n' "$DID" "$DID" "$DID" > "$WORK/bk_want_whole"
bk_log bk_whole_log "$WORK/bk_want_whole"
bk_serves bk_whole_serves "$DID" - "$PASSWORD" "$ORIGINAL_REPO"
[ "$(cat "$WORK/bk_whole_serves.rev")" = "$(bk_field bk_whole_log 3 rev)" ] \
  || fail "backup: the getRepoStatus rev of the account cut from a backup is not its #sync's rev"
client login "$MA_PORT" "$HANDLE" "$PASSWORD" >/dev/null || fail "backup: the handle $HANDLE does not log in to the account cut from a backup"
client get-blob "$MA_PORT" "$DID" "$BLOB_CID" "$BLOB_MIME" "$BLOB_TEXT" || fail 'backup: the first blob did not survive the cut'
client get-blob "$MA_PORT" "$DID" "$BLOB2_CID" "$BLOB2_MIME" "$BLOB2_TEXT" || fail 'backup: the second blob did not survive the cut'
ma_stop
MA="$BK"
bk_pass "a bundle cut from a whole-directory backup: tar -xpf of data/accounts/<did> and its key into an exports/ that is a symbolic link to a directory elsewhere, the backup's sessions file ($BK_SESSIONS_IN_BACKUP in the archive) not carried, imported into a data directory that had never seen the account; its start emitted '#account active=true', '#identity' and '#sync' once (seq 1..3), and through the binary getRepo is byte-identical to the case 33 original's ($ORIGINAL_REPO), getRepoStatus carries the #sync's rev, the password logs in by DID and by handle, and both blobs are back under their declared types"

# ── 8. an export follows a symbolic exports/ ────────────────────────────────
# The second server (hosting C, imported in section 3) exports C again, into an
# exports/ that is a link to a directory elsewhere; the bundle it writes holds
# what the first server's export of C held, but for the status file the second
# server's start wrote.
MA="$BK2"
BK_ELSEWHERE2="$WORK/backup-exports-elsewhere2"
mv "$BK2/exports/$BK_DID_C" "$WORK/bk_c_bundle_first"
rm -r "$BK2/exports"
install -d -m 0700 "$BK_ELSEWHERE2"
ln -s "$BK_ELSEWHERE2" "$BK2/exports"
sa_verb bk_export_link export "$BK_DID_C"
bk_done bk_export_link "account export: exported $BK_DID_C to exports/$BK_DID_C/; it holds the account's signing key: move it off this machine and delete it here"
[ -d "$BK_ELSEWHERE2/$BK_DID_C" ] || fail 'backup: the export did not write through the symbolic exports/'
[ -L "$BK2/exports" ] || fail 'backup: exports/ is no longer a symbolic link'
diff -r -x status "$WORK/bk_c_bundle_first" "$BK_ELSEWHERE2/$BK_DID_C" > "$WORK/bk_bundle_diff.out" \
  || fail "backup: the migrated account's bundle differs from the first server's: $(cat "$WORK/bk_bundle_diff.out")"
MA="$BK"
bk_pass "an export follows a symbolic exports/: the second server's export of C wrote its bundle into the directory exports/ links to, and that bundle is identical to the one the first server wrote for C but for its status file"
echo "serve_e2e: the backup-and-restore section took $(($(date +%s) - BK_T0))s"
# ── end: one account is backed up and restored

echo 'PASS: serve_e2e — query, pipeline, keep-alive, chunked write, every remaining route, login, getSession, wrong-password refusal, session lifecycle, refresh rotation and a grace-window replay, malformed, over-cap, idle timeout, un-framed connection flood answered rather than shutting other callers out, a stalled-body flood (#2815, the body-phase half of #2772) answered rather than shutting other callers out, restart-and-resume, sync.getRecord answering a rooted CAR carrying a record the repository holds and a same-status proof of ABSENCE for a key it does not, sync.getBlocks answering a CAR with an EMPTY roots list carrying exactly the block asked for, and a partly-missing block set refused whole with every absent CID named, a freshly created repository announcing itself with #identity, #account, #commit and #sync at seq 1-4 and nothing else before its first write, a subscribeRepos subscription receiving live events in order, a future cursor refused, a negative and an unparsable one each refused at the handshake under their own distinct wording, and an outdated one told it has a gap before its replay, a cursor at the newest delivered event replaying nothing and then receiving the next event once, updateHandle naming the current handle announcing exactly one #identity event per accepted call while every refused call emits nothing, the subscription ceiling refusing a 33rd attempt without completing an upgrade while an ordinary route is still answered, a subscriber silent past requestTimeout not reaped, blob upload and cross-restart fetch, blob residue skipped rather than refusing startup, a backup restored into a SEPARATE data directory whose server exports a byte-identical repository, serves both blobs under their declared types, and accepts a new signed write, init-overwrite-refusal, first-run bootstrap, rate limiting refuses one identity per class while a second identity is still served, repository export bounded by its own class, 400-answered traffic charged rather than free, every secret the server writes owner-only, a world-readable signing key refused before the bind, a secrets/password left beside an existing credential refused before the bind, a rejected configuration leaving no generated secret behind, a constant session-token secret refused before the bind, every removed secret-path flag and --data refused as an unknown flag, keygen writing an owner-only key and token secret that serve then runs on, keygen refusing to overwrite and refusing a stray path argument, a credential re-derived at the shipped iteration count by one successful login and left untouched by a failed one, a --bind invocation refused as an unknown flag, a proxied read returning a stub appview'"'"'s own status and body under a credential whose aud and lxm the appview itself logged, a header naming a service OF the configured DID proxied with the fragment stripped from aud, a fresh 32-hex jti per call, an unauthenticated proxied read refused 401 without the appview being called at all and the same request with a credential still forwarded, an upper-case nsid authority forwarded under the canonical spelling of the method rather than the client'"'"'s, a confused-deputy refusal for an unconfigured audience and for a method this server neither serves nor forwards — neither reaching the appview, proven live by the call that immediately followed — while a method this server registers is answered locally under the same header, a proxied POST whose body, content-type and accept-language all reached the appview and whose atproto-repo-rev response field came back to the client, a read carrying NO atproto-proxy header forwarded to the configured appview, an appview that accepts and never answers blocking neither an open subscribeRepos subscription nor an unrelated read while still being owed its own 502, the proxied-call class refusing one identity without refusing that identity'"'"'s plain reads or a second identity, a proxy whose accept queue is full leaving a dial stuck without blocking an unrelated read and still being owed its own 502, a ninth concurrent proxied call refused 503 ProxyLimitExceeded once its wait runs out while eight are stuck dialling and ordinary reads are still answered, the slots those eight held given back, a twelve-call fan-out against an upstream that answers none of the first eight until all eight have arrived served in full rather than four of it refused, and a read past the in-flight ceiling AND a full admission queue refused 503 ProxyLimitExceeded within 300ms rather than after the queue'"'"'s own two-second deadline, a second large proxied answer refused 503 ProxyEgressLimitExceeded while a first holds the egress byte budget, with an ordinary read still answered and the budget given back once the first is relayed, an unauthenticated requestCrawl announcing this server'"'"'s own hostname to a configured relay, and startup and ordinary service surviving a relay that is unreachable, a SECOND configured audience on its own egress port receiving the reads a header audiences for it while the appview sees none of them and the converse also holding, a chat.bsky.* method routed by the audience the header named rather than by its own namespace, an audience in neither row still refused with neither proxy reached, and an additional audience row missing either half, given without a default pair, or repeating a DID already configured refused before the bind, and a client asking for the credential ITSELF handed one the chat service reads as naming that service and the requested method, which appears nowhere in this server'"'"'s own output, and a stamped build reporting its own commit and build date on --version, and one access-log line per request — a routed 401, an unparsable buffer and a framer-refused over-cap body each logged as surely as a served read, with the query string stripped and neither the account password nor an access token anywhere in the log — under a startup that reports its configuration and its event-log recovery outcome, and a periodic stats line carrying active/un-framed connections, open subscriptions, the account repo'"'"'s revision, and blocks and blobs on disk, at an operator-configurable interval, and a second server over a LIVE data directory refused before its sweep could delete the staged file the live one had in flight while that live one kept answering, a lock its killed holder left behind taken by --force-lock and reclaimed with no flag at all once its heartbeat stopped, and a lost last-promoted pointer over a still-owed staged entry recovered into a clean start rather than refused, which is the startup order the genesis guard depends on, eight servers started at once over a directory whose holder is gone leaving exactly one of them holding it five rounds running, a stray file beside the lock ignored rather than wedging the directory while a .lock that is not a directory at all is refused by a message naming the path and the remedy and then cured by that remedy, and a holder whose lock is forced away under it ending its run rather than going on writing beneath the directory, and a read answered in a fraction of the time a concurrent login spends deriving, a login flood past the derivation ceiling refused 429 without deriving while reads are still answered, and of two logins graded against one credential record only the first let in once that record was replaced, and a wrong-password flood from one forwarded-for identity capped at its own per-identity derivation ceiling while a different identity'"'"'s legitimate login still succeeds, and two accounts made by `pdsd account add` (a fresh directory, then layout 2) refused every unadmittable third with the tree untouched, started with both quartets in one contiguous log, logged in by handle and by DID, wrote into their own repositories and no other, answered did.json and atproto-did by Host, paged listRepos by an exclusive cursor, survived a SIGKILL with no second quartet, took a third account added while stopped exactly once, and resolved an open genesis plan before an added account that sorts ahead of it, and then stopped hosting accounts through the operator verbs: a deactivation emitting one #account active=false status=deactivated once while getRepoStatus, getRepo, listRepos and the session routes agreed with it and the account'"'"'s directory stayed untouched, an activation emitting #account, #identity and #sync, a delete leaving a tombstone, no secret and an answer indistinguishable from an unknown DID'"'"'s, a re-add refused until that tombstone was removed, every refusal leaving both trees byte-identical, a SIGKILL during the start that emits a status event converging with the event once, and an open plan resolved first across kinds, and then one account backed up and restored: an export holding the account'"'"'s repository, blobs, preferences and key and no session, a restore over itself by delete, start, tombstone removal, import and start announcing it with #account, #identity and #sync and no #commit while the account was served as before and its old refresh token refused, a migration to a second server with its own log and secret, a deactivated account restored deactivated, every refusal leaving data/, secrets/ and exports/ byte-identical, an import killed at each durable step and a start killed mid-announcement each converging with the announcement once, and a bundle cut from a whole-directory backup served byte-identically'
