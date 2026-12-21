#!/bin/sh
# shell-because: external-harness The subjects are the installed supervisor experiments, driven by scripts/mcp_bench/prototypes/{exercise,supervise}.py.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# `grep -F` is silent on a miss; name the missing line and show the log so a CI failure is diagnosable.
need() {
  grep -F -- "$1" "$2" >/dev/null && return 0
  echo "--- $2 ---" >&2
  cat "$2" >&2
  echo "MISSING expected line: $1" >&2
  return 1
}
python3 "$root/scripts/mcp_bench/prototypes/protocol_test.py"
MEDAKA_STRICT=1 "$root/medaka" build "$root/scripts/mcp_bench/prototypes/installed_main.mdk" -o "$tmp/supervisor"
sh "$root/scripts/make_dist.sh" "$tmp"
tar -xzf "$tmp"/*.tar.gz -C "$tmp"
bundle=$(find "$tmp" -type d -name 'medaka-*' -prune)
python3 "$root/scripts/mcp_bench/prototypes/exercise.py" "$bundle"
for part in framing workspace worker supervisor; do
  "$root/medaka" test "$root/scripts/mcp_bench/prototypes/${part}_test.mdk"
done
python3 "$root/scripts/mcp_bench/prototypes/supervise.py" "$bundle" "$tmp/supervisor" "$root"

case $(uname -s) in
  Linux|Darwin) ;;
  *) echo "process replay: BLOCKED (Linux/macOS POSIX reference required)" >&2; exit 1 ;;
esac
python3 "$root/scripts/mcp_bench/prototypes/process_contract_probe.py" --out "$tmp/process" > "$tmp/process.log"
need 'SIGCHLD-ignore: UnsupportedWaitOwnership before fork' "$tmp/process.log"
need 'SIGCHLD-no-cldwait: UnsupportedWaitOwnership before fork' "$tmp/process.log"
need 'lifecycle controls passed' "$tmp/process.log"
python3 "$root/scripts/mcp_bench/prototypes/process_readiness_probe.py" --out "$tmp/readiness" > "$tmp/readiness.log"
need '"name": "strong_containment", "status": "BLOCKED"' "$tmp/readiness.log"
case $(uname -s) in
  Linux) need 'EPIPE returned; original handler preserved; generated signal consumed' "$tmp/readiness.log" ;;
  Darwin) need '"name": "sigpipe_mask_control", "status": "BLOCKED"' "$tmp/readiness.log" ;;
esac
need 'Readiness controls passed; strong containment remains BLOCKED.' "$tmp/readiness.log"
