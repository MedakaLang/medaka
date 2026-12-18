#!/bin/sh
# gitlab_sync_shards.sh — keep .gitlab-ci.yml's gate shards equal to the registry's.
#
#   sh scripts/gitlab_sync_shards.sh --check     exit 1 when .gitlab-ci.yml has drifted (the CI job)
#   sh scripts/gitlab_sync_shards.sh --write     rewrite the two generated blocks in place
#   options: --ci PATH (default .github/workflows/ci.yml)  --gitlab PATH (default .gitlab-ci.yml)
#
# `make gen-ci` (medaka gate ci) derives each shard's gate list from test/gates.toml and writes it into
# the generated gates-matrix region of ci.yml. GitLab cannot read that file's matrix, so .gitlab-ci.yml
# carries a copy: one PATTERNS_<shard> variable per shard and the SHARD/WASM_ARM matrix rows. This script
# regenerates both copies from ci.yml's region. It never reads test/gates.toml itself, so it needs no
# medaka binary: run `medaka gate balance && make gen-ci` first, then this with --write.
#
# Without it a gate enrolled and regenerated for ci.yml silently never runs on GitLab.
#
# Exit: 0 in sync (or written), 1 drift, 2 usage or a file that lacks its markers.
set -eu

mode=""; ci=".github/workflows/ci.yml"; gl=".gitlab-ci.yml"
while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode=check; shift ;;
    --write) mode=write; shift ;;
    --ci) ci="${2:?--ci needs a path}"; shift 2 ;;
    --gitlab) gl="${2:?--gitlab needs a path}"; shift 2 ;;
    *) echo "gitlab_sync_shards: unknown argument $1 (use --check or --write)" >&2; exit 2 ;;
  esac
done
[ -n "$mode" ] || { echo "gitlab_sync_shards: pass --check or --write" >&2; exit 2; }
[ -f "$ci" ] || { echo "gitlab_sync_shards: no such file: $ci" >&2; exit 2; }
[ -f "$gl" ] || { echo "gitlab_sync_shards: no such file: $gl" >&2; exit 2; }

exec python3 -I - "$mode" "$ci" "$gl" <<'PY'
import re, sys

mode, ci_path, gl_path = sys.argv[1:4]


def die(msg):
    print("gitlab_sync_shards: " + msg, file=sys.stderr)
    sys.exit(2)


ci = open(ci_path).read().split("\n")
b = [i for i, l in enumerate(ci) if "GENERATED:BEGIN gates-matrix" in l]
e = [i for i, l in enumerate(ci) if "GENERATED:END gates-matrix" in l]
if len(b) != 1 or len(e) != 1 or b[0] >= e[0]:
    die("%s must hold exactly one GENERATED:BEGIN/END gates-matrix pair" % ci_path)
region = ci[b[0]:e[0]]

# The rows of the `gates-early` job, which GitHub starts without waiting for the oracle job. GitLab runs
# every row in one job, so they are read as more rows of the same list. A workflow with no such region
# has none.
eb = [i for i, l in enumerate(ci) if "GENERATED:BEGIN early-gates-matrix" in l]
ee = [i for i, l in enumerate(ci) if "GENERATED:END early-gates-matrix" in l]
if eb or ee:
    if len(eb) != 1 or len(ee) != 1 or eb[0] >= ee[0]:
        die("%s must hold at most one GENERATED:BEGIN/END early-gates-matrix pair" % ci_path)
    region = region + ci[eb[0]:ee[0]]

rows, cur = [], None
for line in region:
    m = re.match(r"\s*- name: (\S+)\s*$", line)
    if m:
        cur = {"name": m.group(1), "patterns": None, "wasm": False}
        rows.append(cur)
        continue
    if cur is None:
        continue
    m = re.match(r'\s*pattern: "(.*)"\s*$', line)
    if m:
        cur["patterns"] = re.findall(r"'([^']+)'", m.group(1))
    if re.match(r'\s*wasm_arm: "1"\s*$', line):
        cur["wasm"] = True
if not rows:
    die("%s: the gates-matrix region holds no rows" % ci_path)
for r in rows:
    if not r["patterns"]:
        die("%s: row %s has no pattern list" % (ci_path, r["name"]))
    if not re.fullmatch(r"[A-Za-z0-9_]+", r["name"]):
        die("row name %r is not usable as a variable suffix" % r["name"])

want_patterns = ['    PATTERNS_%s: "%s"' % (r["name"], " ".join(r["patterns"])) for r in rows]
want_shards = []
for r in rows:
    want_shards.append("      - SHARD: [%s]" % r["name"])
    if r["wasm"]:
        want_shards.append('        WASM_ARM: ["1"]')

gl = open(gl_path).read().split("\n")


def block(tag):
    bi = [i for i, l in enumerate(gl) if l.startswith("# BEGIN GENERATED " + tag)]
    ei = [i for i, l in enumerate(gl) if l.startswith("# END GENERATED " + tag)]
    if len(bi) != 1 or len(ei) != 1 or bi[0] >= ei[0]:
        die("%s must hold exactly one '# BEGIN/END GENERATED %s' pair" % (gl_path, tag))
    return bi[0], ei[0]


out = gl
drift = []
# Replace the later block first so the earlier block's indices stay valid.
for tag, want in sorted([("PATTERNS", want_patterns), ("SHARDS", want_shards)], key=lambda t: -block(t[0])[0]):
    bi, ei = block(tag)
    have = out[bi + 1:ei]
    if have != want:
        drift.append(tag)
        for name in sorted(set(have) ^ set(want)):
            side = "gitlab only" if name in have else "registry only"
            print("  %s [%s]: %s" % (tag, side, name[:160] + ("…" if len(name) > 160 else "")))
        out = out[:bi + 1] + want + out[ei:]

if mode == "check":
    if drift:
        print("gitlab_sync_shards: %s differs from the generated region of %s (%s)." % (gl_path, ci_path, ", ".join(sorted(drift))))
        print("fix: sh scripts/gitlab_sync_shards.sh --write   (after `medaka gate balance && make gen-ci`)")
        sys.exit(1)
    print("gitlab_sync_shards: %s matches %s (%d shards)." % (gl_path, ci_path, len(rows)))
else:
    if drift:
        open(gl_path, "w").write("\n".join(out))
        print("gitlab_sync_shards: rewrote %s (%s)." % (gl_path, ", ".join(sorted(drift))))
    else:
        print("gitlab_sync_shards: already in sync (%d shards)." % len(rows))
PY
