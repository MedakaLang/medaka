#!/bin/sh
# Installs the Medaka MCP supervisor for one user, with the compiler release and
# documents it answers from. Run it from a built checkout, or from the
# `agent-service` directory of an extracted release. It uses no network.
#
#   sh agent-service/install.sh [--prefix DIR]
#   sh agent-service/install.sh --prune [--prefix DIR]
#
# DIR defaults to $MEDAKA_MCP_PREFIX, else
# ${XDG_DATA_HOME:-$HOME/.local/share}/medaka-agent-service. Each installation is
# a directory of its own under DIR/versions, never changed once complete, and
# DIR/current is a link to the newest. A connection keeps the files it started
# with. Until the new installation has answered a question, `current` is not
# touched. `--prune` removes every version but the current one.
set -eu

say() { echo "install.sh: $*" >&2; }
die() { say "$*"; exit 1; }

prefix=${MEDAKA_MCP_PREFIX:-}
prune=
while [ $# -gt 0 ]; do
  case $1 in
    --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; prefix=$2; shift 2 ;;
    --prune) prune=1; shift ;;
    -h|--help) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument '$1' (try --help)" ;;
  esac
done
if [ -z "$prefix" ]; then
  data=${XDG_DATA_HOME:-}
  [ -n "$data" ] || data="${HOME:?install.sh: set HOME, or pass --prefix}/.local/share"
  prefix=$data/medaka-agent-service
fi

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
root=$(dirname -- "$here")
# The compiler run here is always the one named, with the library beside it.
unset MEDAKA_ROOT MEDAKA_MCP_LOG MEDAKA_MCP_TRACE

if [ -n "$prune" ]; then
  [ -e "$prefix/current/supervisor" ] || die "nothing is installed in $prefix"
  keep=$(CDPATH= cd -- "$prefix/current" && pwd -P)
  for old in "$prefix"/versions/* "$prefix"/versions/.new.*; do
    [ -d "$old" ] || continue
    [ "$(CDPATH= cd -- "$old" && pwd -P)" != "$keep" ] || continue
    rm -rf -- "$old"
    echo "removed $old"
  done
  exit 0
fi

mkdir -p -- "$prefix/versions" || die "cannot write to $prefix"
prefix=$(CDPATH= cd -- "$prefix" && pwd -P)
new=$(mktemp -d "$prefix/versions/.new.XXXXXX")
work=$new/work
link=$prefix/.current.$$
pid=
undo=
finish() {
  code=$?
  trap - EXIT
  if [ -n "$pid" ]; then
    # Closing its input lets the supervisor stop its compiler; a signal does not.
    exec 3>&-
    tries=0
    while [ $tries -lt 30 ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.1
      tries=$((tries + 1))
    done
    kill "$pid" 2>/dev/null || :
  fi
  rm -rf -- "$new" "$link"
  if [ "$code" -ne 0 ]; then
    [ -z "$undo" ] || rm -rf -- "$undo"
    if [ -e "$prefix/current/supervisor" ]; then
      say "nothing was installed; $prefix/current is as it was"
    else
      say "nothing was installed"
    fi
  fi
  exit "$code"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
mkdir "$work"

# A checkout is packed the way a release is, so both are installed alike.
if [ -f "$root/compiler/medaka.toml" ]; then
  sh "$root/scripts/make_dist.sh" "$work" >/dev/null
  mkdir "$work/bundle"
  tar -xzf "$work"/medaka-*.tar.gz -C "$work/bundle"
  mv "$work"/bundle/medaka-* "$new/toolchain"
else
  for part in medaka medaka_emitter stdlib runtime agent-service/supervisor agent-service/docs/release.json; do
    [ -e "$root/$part" ] || die "$root is neither a Medaka checkout nor a complete release: it has no $part"
  done
  cp -R "$root" "$new/toolchain"
fi
mv "$new/toolchain/agent-service/supervisor" "$new/toolchain/agent-service/docs" "$new/"
mv "$new/toolchain/agent-service" "$work/agent-service"

# What the compiler says it is and offers, so that neither has to be asked when
# a connection opens.
compiler=$new/toolchain/medaka
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","_meta":{"medaka-lang.dev/identity":true}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' > "$work/questions"
"$compiler" mcp < "$work/questions" > "$work/replies" 2> "$work/log" || {
  cat "$work/log" >&2
  die "the compiler being installed does not run"
}
what=$(MEDAKA_NO_RUN_CACHE=1 "$compiler" run "$work/agent-service/describe.mdk" "$work/replies" "$compiler" "$new") ||
  die "the compiler being installed could not be described"

# Ask the new installation's compiler and its documents a question each before
# anything is switched to it. Its input stays open until both have answered:
# closing it cancels a call.
mkfifo "$work/in"
: > "$work/out" # The shell in the background may make it only after it is read below.
# A signal that arrives after the supervisor is started and before its process
# is recorded would end this script with the supervisor left running, waiting
# on its input with this script's output still open. One that arrives there is
# kept, and acted on once the process is recorded.
stop=
trap 'stop=130' INT
trap 'stop=143' TERM
trap 'stop=129' HUP
CLAUDE_PROJECT_DIR=/ "$new/supervisor" < "$work/in" > "$work/out" 2> "$work/log" &
pid=$!
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
[ -z "$stop" ] || exit "$stop"
exec 3> "$work/in"
(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"medaka_check","arguments":{"source":"main = 1 + 2","toolchain":"installed"}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"medaka_search","arguments":{"query":"filter","toolchain":"installed"}}}' >&3) 2>/dev/null || :
tries=0
while [ $tries -lt 600 ] && kill -0 "$pid" 2>/dev/null && [ "$(grep -c '"id":[23]' "$work/out")" -lt 2 ]; do
  sleep 0.1
  tries=$((tries + 1))
done
exec 3>&-
for id in 2 3; do
  answer=$(grep "\"id\":$id" "$work/out" || :)
  case $answer in
    *'"isError":false'*) ;;
    *)
      cat "$work/log" >&2
      die "the new supervisor did not answer a test question on $(uname -s): ${answer:-no answer}" ;;
  esac
done
wait "$pid" || :
pid=

rm -rf -- "$work"
chmod 755 "$new"
final=$prefix/versions/$(date -u +%Y%m%dT%H%M%SZ)-$$
undo=$final
mv "$new" "$final"
ln -s "versions/${final##*/}" "$link"
# Renaming over a link to a directory has to be asked for, or the new link lands
# inside that directory.
case $(uname -s) in
  Darwin|*BSD) mv -fh "$link" "$prefix/current" ;;
  *) mv -fT "$link" "$prefix/current" ;;
esac
undo=

echo "installed Medaka $what"
echo "  $final"
echo "Reconnect the MCP server to use it (/mcp in Claude Code)."
echo "Outside a Medaka checkout, the server's command is $prefix/current/supervisor"
others=$(($(ls "$prefix/versions" | wc -l) - 1))
[ "$others" -eq 0 ] ||
  echo "$others earlier version(s) kept for open connections; --prune removes them"
