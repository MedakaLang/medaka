#!/usr/bin/env bash
# shell-because: instrumentation — valgrind/cachegrind/wall-clock instrumentation plus statistics; wrap gains nothing
# diff_visitor_cost_bytes.sh — S4 gate (#2442, epic #2036 visitor-wait-time arm).
# Asserts an ABSOLUTE CEILING on the total byte size of the assembled
# `playground/site/` tree — i.e. what `playground/build_site.sh` (the exact
# static-host deploy tree, per its own header) produces. Neither number in
# the visitor-wait-time contract's §1 claim was gated anywhere before this
# slice (F6) — this is one of the two (the other is analyze() latency, gated
# separately at nightly tier by diff_visitor_analyze_latency.sh: a wall-clock
# number flaps on this shared box, per [G14] precedent, so it does not belong
# at PR-merge tier; total bytes is deterministic file-size arithmetic and
# does not).
#
# Deliberately NOT gated on compression (a live-CDN concern, C4/S3's own
# territory) — this is local file-size only, no origin needed. Deliberately
# the WHOLE assembled tree (guide/*.html and the lazily-fetched
# EXTRA_MODULES *.mdk included), not a curated "what a fresh visitor's
# browser eagerly requests" subset: the contract's own §4 describes this gate
# as "byte-counting the assembled tree", and curating a subset would require
# an independent judgment call about which assets are eager vs. lazy that
# this slice is not licensed to make.
#
# Shape modeled on test/wasm/diff_wasm_emitted_size.sh (S5's absolute-ceiling
# precedent): `shard = "other-job"` (this job — `wasm` in ci.yml — is
# hand-wired, not part of the generated gates_N matrix), headroom over the
# measured total so ordinary asset churn doesn't false-positive, while a
# deliberate bloat (a stray file, a regressed dependency) still reds.
# Under another shell (`sh <script>`), start again in bash: dash stops at bash syntax
# with exit 2, the code of a toolchain skip.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SITE="$ROOT/playground/site"
DIST="$ROOT/playground/dist"

# ── measured total (S4 landing, sprint-branch base 5854e2598) 5,348,553 bytes
# — ~16% headroom so ordinary asset/guide-content growth doesn't flap.
# RETUNED post-resync (#2442 fix round, sprint-branch base 3aa08db95): merging
# main's #2441 (stdlib-reference-published) added the /stdlib reference pages
# to the assembled site — a whole new asset class this gate's original
# measurement predates — pushing the real total to 6,558,645 bytes (CI run
# 33572397373). Same ~16% headroom re-applied over the new total, not a
# one-off bump to clear a red: 6,558,645 * 1.16 ≈ 7,608,000, rounded down.
# RETUNED again (PR #3393, effects rearchitecture merged with N1): the compiler
# grew by the named-authority front end and solver, and the /stdlib reference
# gained the u8/u16/u32 pages, pushing the real total to 7,631,285 bytes (CI run
# 36154492441). Same ~16% headroom over the new total: 7,631,285 * 1.16 ≈
# 8,852,000, rounded down.
# RETUNED again (PR #3657): /blog joined the assembled site, a new asset class
# (rendered posts plus each post's link-card image, kept as an 18 KB JPEG), and
# every doc page gained link-preview tags. main alone measured 8,827,017 bytes
# here, already within 0.3% of the old ceiling; the new total is 8,898,933.
# Same ~16% headroom: 8,898,933 * 1.16 ≈ 10,322,800, rounded down.
# RETUNED again (GitLab MR !12, 2026-11-24): Advanced Topics grew from nine
# pages to twenty-one (interfaces, concurrency, layout, testing, engines, bytes,
# C, dependencies). With the first nine new ones the train measured 10,419,520 bytes
# (pipeline 3111041284); the three concurrency pages add 142,383 as rendered by
# render_docs.mjs, for 10,561,903. Same ~16% headroom: 10,561,903 * 1.16 ≈
# 12,251,800, rounded down.
# RETUNED again (PR #5642, 2026-12-17): the stdlib reference gained `fs.walkTree`
# and a worked `process_async` example, and the site had grown into the headroom
# since the last retune through ordinary compiler and reference growth; the total
# measured 12,253,451 bytes (CI run 49980353144). Same ~16% headroom:
# 12,253,451 * 1.16 ≈ 14,214,000, rounded down.
# RETUNED again (epic #6302, the docs renderer): two new asset classes, a Markdown
# copy beside every rendered page (1,598,037 bytes over 138 pages, fetched only when
# asked for) and the /reference section (296,716 bytes of HTML). The total measured
# 15,020,483 bytes. Same ~16% headroom: 15,020,483 * 1.16 ≈ 17,423,000, rounded down.
# RETUNED again (epic #6302, search): a new asset class, the search index (568,000
# bytes, fetched by /search alone), on top of the front page (#6309) and the source
# links and summaries of the library pages (#6311), which landed inside the headroom.
# The total measured 17,641,319 bytes (CI run 53088996205). Same ~16% headroom:
# 17,641,319 * 1.16 ≈ 20,463,000, rounded down.
SITE_BYTES_CEIL=20460000

NODE=node
major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$major" -lt 24 ]; then
  export NVM_DIR="$HOME/.nvm"
  # shellcheck disable=SC1091
  [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh" >/dev/null 2>&1 && nvm use 24 >/dev/null 2>&1 || true
  major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
fi
[ "$major" -ge 24 ] || { echo "S4 SKIP  Node >= 24 required (have $($NODE --version 2>/dev/null))"; exit 2; }
command -v wasm-tools >/dev/null 2>&1 || { echo "wasm-tools not on PATH — skipping S4 visitor-cost-bytes gate"; exit 2; }

# build_site.sh builds dist/playground.wasm itself if missing (via
# build_playground_wasm.sh) — cheap here when a job-earlier gate
# (diff_playground_input.sh) already built it, full cost standalone.
if ! bash "$ROOT/playground/build_site.sh" --preview >"$ROOT/.diff_visitor_cost_bytes.build.log" 2>&1; then
  echo "FAIL  playground/build_site.sh did not succeed:"
  cat "$ROOT/.diff_visitor_cost_bytes.build.log"
  rm -f "$ROOT/.diff_visitor_cost_bytes.build.log"
  exit 1
fi
rm -f "$ROOT/.diff_visitor_cost_bytes.build.log"

[ -d "$SITE" ] || { echo "FAIL  $SITE was not produced"; exit 1; }

total=$(find "$SITE" -type f -exec cat {} + | wc -c | tr -d ' ')

echo "S4 visitor-cost-bytes — playground/site/ total = $total bytes"

if [ "$total" -gt "$SITE_BYTES_CEIL" ]; then
  over=$((total - SITE_BYTES_CEIL))
  echo "FAIL  site total $total bytes exceeds ceiling $SITE_BYTES_CEIL (over by $over)"
  exit 1
fi
echo "ok    site total $total bytes (ceiling $SITE_BYTES_CEIL)"
exit 0
