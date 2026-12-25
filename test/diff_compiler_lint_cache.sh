#!/bin/sh
# blocked-because: concurrent-spawn — scenario 6 needs four `medaka lint --cache` runs in flight at once, which `runCommand` (one command, run to completion) cannot express
# `medaka lint --cache` differential gate (#395).
#
# The soundness scenarios for the declaration-index key (a signature edit in a
# project or stdlib file re-lints its readers, a body edit does not, a rule that
# declared no need keeps its stamp, fail-closed shards) are owned by the native
# suite compiler/tools/lint_cache_test.mdk; this gate keeps the end-to-end runs.
#
# A cache without a gate is a silent-wrongness generator: every bug it can have
# looks like "lint said nothing and exited 0", which in this repo is
# indistinguishable from "lint passed". So this gate does not check that the
# cache is FAST — it checks that it is INVISIBLE. Every scenario asserts that a
# cached run's bytes equal what an uncached run would have printed.
#
# There is no golden file, deliberately: the oracle is the UNCACHED run of the
# same binary over the same tree, computed fresh each time. A golden could rot
# into agreement with a broken cache; this cannot.
#
#   1. equivalence           — cold == populate == warm, over a real corpus
#   2. edit invalidation     — edit a file; warm == cold on the edited tree
#   3. CROSS-FILE invalidation — the one that earns the gate (see below)
#   4. forged stale entry    — wrong hash is ignored, output still correct
#   5. rule-set change       — a foreign stamp invalidates every entry
#   6. concurrency           — parallel runs stay correct and leave no torn shard
#   7. STDLIB edit invalidation — a stdlib-tree edit invalidates every entry too
#      (#2327): `rule-stdlib-reimpl` reads the stdlib SOURCE TREE from disk at
#      runtime (`buildStdlibIndexResult`), which neither `contentHashOf` (per-file) nor
#      the old `ruleSetStamp` (the BINARY's bytes) observes. A target file whose
#      own content never changes can still gain a NEW finding when the stdlib
#      gains a colliding export — exactly the shape scenario 5 pins for a
#      rule-logic change, but for stdlib content instead of compiler content.
#
# Scenarios 1-3 also assert the CACHE HIT COUNT, via the one thing a hit is
# observable through without adding CLI surface: a hit writes no shard, a miss
# rewrites one. So "N shards changed" == "N misses". The one exception is a hit
# made against a new index because its recorded answers still hold: its shard
# is rewritten once under the new index key with nothing else changed
# (`rekeyed_only`), so the next run hits through the key. That is what proves the
# cache is actually hitting rather than silently re-linting everything and
# passing scenario 1 trivially. Wall-clock is deliberately NOT asserted — timing
# gates are noisy and this suite runs on shared hosted runners.
#
# Hermetic: the corpus, the cwd and therefore the cache dir all live in one
# mktemp -d, so this gate never touches the repo's own .medaka/ and cannot race
# another gate.
#
# Usage:  sh test/diff_compiler_lint_cache.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="$ROOT/medaka"

[ -x "$MEDAKA" ] || { echo "build ./medaka first (missing $MEDAKA)"; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/medaka_lint_cache_XXXXXX")"
cleanup() { rm -rf "$WORK"; }
# The declaration-index row shards go under XDG_CACHE_HOME; keep them out of the
# caller's home so a run here is cold on its own terms.
XDG_CACHE_HOME="$WORK/xdg"
export XDG_CACHE_HOME
trap cleanup EXIT INT TERM

pass=0
fail=0
ok()   { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; [ $# -gt 1 ] && printf '       %s\n' "$2"; }

# POSIX-clean diff of two files (no process substitution — run_gates.sh invokes
# gates with strict /bin/sh, which would SKIP this gate otherwise).
same() { diff "$1" "$2" >/dev/null 2>&1; }

CACHE="$WORK/.medaka/lint-cache"
# `medaka lint --cache` roots its cache at the project root, so run everything
# from $WORK. A medaka.toml makes that root explicit rather than relying on the
# no-manifest cwd fallback.
: > "$WORK/medaka.toml"
cd "$WORK" || exit 2

# Snapshot each shard's INODE — the miss counter. A hit leaves the shard
# untouched; a miss rewrites it, and every write goes through temp+rename, which
# always installs a NEW inode. So "inode changed" == "this file was re-linted".
#
# Inodes, not checksums: a miss re-lints the file and writes back the SAME bytes,
# so a content diff cannot tell a hit from a miss at all — it would report 0
# changes for a cache that never hit once, and scenario 1c (the assertion that
# the cache actually hits) would pass vacuously. Not mtime either: sub-second
# runs versus 1-second stat granularity, and `stat` needs a dual-platform dance
# (-c %Y / -f %m). `ls -i` is POSIX and exact.
shard_state() {
  if [ -d "$CACHE" ]; then
    for f in "$CACHE"/*.sx; do
      [ -f "$f" ] || continue
      printf '%s %s\n' "$(basename "$f")" "$(ls -i "$f" | awk '{print $1}')"
    done | sort
  fi
}

# Shards rewritten between two snapshots = misses. `comm -13` = lines only in
# the NEW state, i.e. a shard that is new or has a new inode.
changed_shards() {
  comm -13 "$1" "$2" | wc -l | tr -d ' '
}

# The shards rewritten between two snapshots whose bytes moved anywhere but in
# the index-key field, the fifth atom (`lint_cache.encodeEntry`), against the
# copy of the cache in $3 taken at the first snapshot: the re-linted ones.
relinted_shards() {
  comm -13 "$1" "$2" | while read -r name _; do
    if [ -f "$3/$name" ] && rekeyed_only "$3/$name" "$CACHE/$name"; then
      continue
    fi
    printf '%s\n' "$name"
  done | wc -l | tr -d ' '
}

rekeyed_only() {
  awk 'NR == 1 { $5 = "KEY" } { print }' "$1" > "$WORK/rekey.old"
  awk 'NR == 1 { $5 = "KEY" } { print }' "$2" > "$WORK/rekey.new"
  same "$WORK/rekey.old" "$WORK/rekey.new"
}

# ── the corpus ────────────────────────────────────────────────────────────────
# A REAL one: test/lint_rule_fixtures carries a file per rule that trips most of
# the rule set, and test/lint_fixtures adds the inline `-- lint-disable-*`
# directive cases, which the cache also round-trips. Copied in rather than
# linted in place so scenarios 2/3 can edit it. Copy only .mdk — the goldens
# belong to the other lint gates.
mkdir -p "$WORK/corpus"
cp "$ROOT"/test/lint_rule_fixtures/*.mdk "$WORK/corpus/" 2>/dev/null
cp "$ROOT"/test/lint_fixtures/*.mdk "$WORK/corpus/" 2>/dev/null
n_fixtures="$(ls "$WORK"/corpus/*.mdk 2>/dev/null | wc -l | tr -d ' ')"
[ "$n_fixtures" -ge 2 ] || { echo "corpus missing (test/lint_rule_fixtures/*.mdk)"; exit 2; }

# Scenario 3's pair: two files sharing one structurally identical, non-trivial
# body (>= dupComplexityThreshold = 10 AST nodes), in DIFFERENT files, which is
# what rule-duplicate-body fires on.
dup_body() {
  cat <<EOF
-- $1
sharedShape : Int -> Int -> Int
sharedShape a b =
  if a > b then
    (a * 2) + (b * 3) - 1
  else
    (b * 2) + (a * 3) + 1
EOF
}
dup_body dupA > "$WORK/corpus/dup_a.mdk"
dup_body dupB > "$WORK/corpus/dup_b.mdk"

lint_plain()  { "$MEDAKA" lint corpus > "$1" 2>&1; printf '%s\n' "$?" >> "$1"; }
lint_cached() { "$MEDAKA" lint --cache corpus > "$1" 2>&1; printf '%s\n' "$?" >> "$1"; }

# ── 1. equivalence: cold == populate == warm ─────────────────────────────────
# Also the exit-code check: each helper appends the status to the captured
# output, so a cache that changed only the exit code still fails here.
rm -rf "$CACHE"
lint_plain "$WORK/cold.txt"
lint_cached "$WORK/populate.txt"
before="$WORK/s1.before"; after="$WORK/s1.after"
shard_state > "$before"
lint_cached "$WORK/warm.txt"
shard_state > "$after"

if same "$WORK/cold.txt" "$WORK/populate.txt"; then
  ok "1a populate run == uncached run"
else
  bad "1a populate run == uncached run" "$(diff "$WORK/cold.txt" "$WORK/populate.txt" | head -5)"
fi

if same "$WORK/cold.txt" "$WORK/warm.txt"; then
  ok "1b warm run == uncached run (byte-identical, incl. exit code)"
else
  bad "1b warm run == uncached run" "$(diff "$WORK/cold.txt" "$WORK/warm.txt" | head -5)"
fi

# THE HIT-COUNT ASSERTION: a fully-warm run must miss on NOTHING. Without this,
# a cache that never hits would sail through every equivalence check above.
n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq 0 ]; then
  ok "1c warm run hit every file (0 shards rewritten)"
else
  bad "1c warm run hit every file" "$n_changed shard(s) rewritten — the cache is missing, not hitting"
fi

# A shard per source file, or the cache is not covering the corpus.
n_shards="$(ls "$CACHE"/*.sx 2>/dev/null | wc -l | tr -d ' ')"
n_srcs="$(ls "$WORK"/corpus/*.mdk 2>/dev/null | wc -l | tr -d ' ')"
if [ "$n_shards" -eq "$n_srcs" ]; then
  ok "1d one shard per source file ($n_shards)"
else
  bad "1d one shard per source file" "$n_shards shards for $n_srcs sources"
fi

# ── 2. edit invalidation ─────────────────────────────────────────────────────
# Append a finding-bearing decl to one cached file. The warm run must report it,
# and must re-lint ONLY that file. The new declaration moves the index key, so
# the other shards are re-keyed, and the run after that rewrites none.
cat >> "$WORK/corpus/bool-simplify.mdk" <<'EOF'

editedProbe : Bool -> Bool
editedProbe b = if b then True else False
EOF
before="$WORK/s2.before"; after="$WORK/s2.after"
shard_state > "$before"
rm -rf "$WORK/s2.copy"; cp -R "$CACHE" "$WORK/s2.copy"
lint_cached "$WORK/warm2.txt"
shard_state > "$after"
lint_plain "$WORK/cold2.txt"

if same "$WORK/cold2.txt" "$WORK/warm2.txt"; then
  ok "2a edited file: warm == uncached on the edited tree"
else
  bad "2a edited file: warm == uncached" "$(diff "$WORK/cold2.txt" "$WORK/warm2.txt" | head -5)"
fi

n_relinted="$(relinted_shards "$before" "$after" "$WORK/s2.copy")"
if [ "$n_relinted" -eq 1 ]; then
  ok "2b edit re-linted exactly the edited file (1 shard re-linted, $(changed_shards "$before" "$after") rewritten)"
else
  bad "2b edit re-linted exactly the edited file" "$n_relinted shards re-linted, expected 1"
fi

shard_state > "$before"
lint_cached "$WORK/warm2b.txt"
shard_state > "$after"
n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq 0 ] && same "$WORK/cold2.txt" "$WORK/warm2b.txt"; then
  ok "2c the next warm run hits every file through the new key (0 shards rewritten)"
else
  bad "2c the next warm run hits every file through the new key" "$n_changed shard(s) rewritten"
fi

# ── 3. CROSS-FILE INVALIDATION — the scenario that earns this gate ───────────
# dup_a.mdk and dup_b.mdk share a body, so rule-duplicate-body reports BOTH.
# Now edit B so the bodies differ. A is UNCHANGED and therefore cache-HITS — yet
# A's finding must disappear, because it only ever existed on account of B.
#
# This is what fails if someone caches the cross-file rule's FINDINGS instead of
# its per-file INPUTS (the occurrence list). The findings-cache version of this
# code passes scenarios 1, 2, 4, 5 and 6 and fails only here.
# Keyed on OUR pair's function name, not on the rule name: the fixture corpus has
# its own duplicate-body pair (bind-chain-to-do.mdk <-> match-to-map.mdk) which
# stays reported throughout, so a bare `grep rule-duplicate-body` would match
# that and never fail.
dup_pair_reported() { grep -q "rule-duplicate-body.*sharedShape\|'sharedShape'.*rule-duplicate-body" "$1"; }

lint_cached "$WORK/warm3_pre.txt"
if dup_pair_reported "$WORK/warm3_pre.txt"; then
  ok "3a precondition: duplicate-body fires on the A/B pair"
else
  bad "3a precondition: duplicate-body fires on the A/B pair" "rule never fired — scenario 3 would be vacuous"
fi

# Break the duplication by changing B's body shape (not just its names).
cat > "$WORK/corpus/dup_b.mdk" <<'EOF'
-- dupB, no longer structurally identical to dupA
sharedShape : Int -> Int -> Int
sharedShape a b =
  match a > b
    True => (a * 7) - (b * 5) + (a - b) - 3
    False => (b * 11) + (a * 13) - (a + b) + 9
EOF
before="$WORK/s3.before"; after="$WORK/s3.after"
shard_state > "$before"
lint_cached "$WORK/warm3.txt"
shard_state > "$after"
lint_plain "$WORK/cold3.txt"

if same "$WORK/cold3.txt" "$WORK/warm3.txt"; then
  ok "3b cross-file: warm == uncached after breaking the duplication"
else
  bad "3b cross-file: warm == uncached after breaking the duplication" \
      "$(diff "$WORK/cold3.txt" "$WORK/warm3.txt" | head -8)"
fi

# The explicit statement of the bug, independent of the diff above: A's finding
# must be GONE even though A never changed.
if dup_pair_reported "$WORK/warm3.txt"; then
  bad "3c cross-file: A's stale finding retracted though A cache-HIT" \
      "duplicate-body still reported for sharedShape after the duplication was broken — cross-file FINDINGS are being cached"
else
  ok "3c cross-file: A's stale finding retracted though A cache-HIT"
fi

# ...and A really did hit: only B's shard may have been rewritten. If A had
# missed, 3c would pass for the wrong reason (it re-linted rather than joined).
n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq 1 ]; then
  ok "3d only the edited file re-linted — A hit and the join still retracted it"
else
  bad "3d only the edited file re-linted" "$n_changed shards rewritten, expected 1 (A must HIT for 3c to mean anything)"
fi

# ── 4. forged stale entry ────────────────────────────────────────────────────
# Corrupt the stored content hash of one shard. It must be ignored (a miss), not
# trusted, and the output must be unaffected.
lint_cached "$WORK/warm4_pre.txt"
victim="$(ls "$CACHE"/*.sx 2>/dev/null | head -1)"
if [ -n "$victim" ]; then
  # A shard is `(version stamp path hash indexKey ...)`: field 4 is the hash.
  awk '{ $4 = "0.0.0"; print }' "$victim" > "$victim.tmp" && mv "$victim.tmp" "$victim"
  lint_cached "$WORK/warm4.txt"
  lint_plain "$WORK/cold4.txt"
  if same "$WORK/cold4.txt" "$WORK/warm4.txt"; then
    ok "4a forged hash ignored — output still correct"
  else
    bad "4a forged hash ignored" "$(diff "$WORK/cold4.txt" "$WORK/warm4.txt" | head -5)"
  fi
else
  bad "4a forged hash ignored" "no shard to forge"
fi

# Truncated / garbage shards must be misses too, never a crash or a wrong answer.
# A truncated shard is what a NON-atomic writer would leave behind mid-write, so
# this also pins the behaviour the temp+rename staging exists to make impossible.
printf '(3 "x" "corpus/clean.mdk" "' > "$victim"
printf 'not a shard at all' > "$CACHE/zzz_garbage-1.sx"
# A shard written by the JSON codec this one replaced must be a clean miss too.
printf '{"version":2,"stamp":"x","path":"corpus/clean.mdk","hash":"1.1.1","findings":[],"dupOccs":[],"directives":[]}' > "$CACHE/zzz_oldjson-1.sx"
lint_cached "$WORK/warm4b.txt"
lint_plain "$WORK/cold4b.txt"
if same "$WORK/cold4b.txt" "$WORK/warm4b.txt"; then
  ok "4b truncated/garbage shard ignored — output still correct"
else
  bad "4b truncated/garbage shard ignored" "$(diff "$WORK/cold4b.txt" "$WORK/warm4b.txt" | head -5)"
fi

# ── 5. rule-set change ───────────────────────────────────────────────────────
# 5a: a DIFFERENT BINARY must not reuse this binary's entries — the real
# mechanism, end to end, not a re-implementation of the hash. `medaka_variant` is
# ./medaka with trailing bytes appended: a different file (so a different stamp)
# that still executes identically, since ELF/Mach-O loaders ignore trailing
# garbage. That stands in for "someone edited a rule and rebuilt": same rule
# names, different compiler.
#
# This is the assertion that the whole `ruleSetStamp` design exists for. If it
# ever regresses to something that does not track the binary — a version string,
# a hand-bumped constant, a hash of rule NAMES — a changed rule would silently
# reuse the old rule's findings, and this fails.
rm -rf "$CACHE"
lint_cached "$WORK/warm5_pre.txt"
cp "$MEDAKA" "$WORK/medaka_variant"
printf '\n# not part of the ELF image; changes the file, not the behaviour\n' >> "$WORK/medaka_variant"
chmod +x "$WORK/medaka_variant"

before="$WORK/s5.before"; after="$WORK/s5.after"
shard_state > "$before"
MEDAKA_ROOT="$ROOT" "$WORK/medaka_variant" lint --cache corpus > "$WORK/warm5.txt" 2>&1
printf '%s\n' "$?" >> "$WORK/warm5.txt"
shard_state > "$after"
lint_plain "$WORK/cold5.txt"

if same "$WORK/cold5.txt" "$WORK/warm5.txt"; then
  ok "5a a different binary: output still correct"
else
  bad "5a a different binary: output still correct" "$(diff "$WORK/cold5.txt" "$WORK/warm5.txt" | head -5)"
fi

n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq "$n_srcs" ]; then
  ok "5b a different binary invalidated EVERY entry ($n_changed re-linted)"
else
  bad "5b a different binary invalidated every entry" \
      "$n_changed of $n_srcs re-linted — an entry survived a COMPILER CHANGE; the rule-set stamp is not tracking the binary"
fi

# 5c: and a forged/unknown stamp is a miss rather than a guess — the same check
# from the shard side, covering a cache written by any compiler we cannot
# identify.
for f in "$CACHE"/*.sx; do
  awk '{ $2 = "\"stamp-from-another-compiler\""; print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
done
before="$WORK/s5c.before"; after="$WORK/s5c.after"
shard_state > "$before"
lint_cached "$WORK/warm5c.txt"
shard_state > "$after"

if same "$WORK/cold5.txt" "$WORK/warm5c.txt"; then
  ok "5c foreign rule-set stamp: output still correct"
else
  bad "5c foreign rule-set stamp: output still correct" "$(diff "$WORK/cold5.txt" "$WORK/warm5c.txt" | head -5)"
fi

n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq "$n_srcs" ]; then
  ok "5d foreign rule-set stamp invalidated EVERY entry ($n_changed re-linted)"
else
  bad "5d foreign rule-set stamp invalidated every entry" "$n_changed of $n_srcs re-linted — some entry survived a rule-set change"
fi

# ── 6. concurrency ───────────────────────────────────────────────────────────
# Four cold-start runs at once, all writing the same shards. Shards are staged in
# a per-process mktemp -d inside the cache dir and rename(2)'d into place, so a
# reader sees each shard whole or not at all. `medaka build` once shipped the
# opposite (scratch keyed on the output basename in shared /tmp) and produced a
# stable-looking WRONG binary in 19 of 20 runs — so this is checked, not assumed.
rm -rf "$CACHE"
i=1
while [ "$i" -le 4 ]; do
  ( "$MEDAKA" lint --cache corpus > "$WORK/conc_$i.txt" 2>&1; printf '%s\n' "$?" >> "$WORK/conc_$i.txt" ) &
  i=$((i+1))
done
wait

conc_ok=1
i=1
while [ "$i" -le 4 ]; do
  same "$WORK/cold5.txt" "$WORK/conc_$i.txt" || conc_ok=0
  i=$((i+1))
done
if [ "$conc_ok" -eq 1 ]; then
  ok "6a 4 concurrent cold runs all produced correct output"
else
  bad "6a 4 concurrent cold runs all produced correct output" "$(diff "$WORK/cold5.txt" "$WORK/conc_1.txt" | head -5)"
fi

# The cache they raced to write must still be usable and correct — a torn shard
# would either be a miss (safe) or, if the tear happened to parse, a wrong hit.
lint_cached "$WORK/warm6.txt"
if same "$WORK/cold5.txt" "$WORK/warm6.txt"; then
  ok "6b cache written under concurrency is correct on the next run"
else
  bad "6b cache written under concurrency is correct on the next run" "$(diff "$WORK/cold5.txt" "$WORK/warm6.txt" | head -5)"
fi

# No staging dirs left behind, and every shard is a shard.
leaked="$(ls -d "$CACHE"/.staging_* 2>/dev/null | wc -l | tr -d ' ')"
if [ "$leaked" -eq 0 ]; then
  ok "6c no staging dirs leaked"
else
  bad "6c no staging dirs leaked" "$leaked staging dir(s) left in $CACHE"
fi


# ── 7. STDLIB EDIT INVALIDATION (#2327) ──────────────────────────────────────
# `rule-stdlib-reimpl` reads `MEDAKA_ROOT/stdlib` at runtime — content neither
# `contentHashOf` (per-file) nor the binary-hash half of the stamp observes. It
# is covered by the index key on the shard's index-reading findings. A
# custom MEDAKA_ROOT with a minimal stdlib lets this scenario edit "the stdlib"
# without touching the repo's own tree, and stays isolated from scenarios 1-6
# (own cache root, own corpus, own env var).
STDROOT7="$WORK/stdroot7"
mkdir -p "$STDROOT7/stdlib" "$WORK/corpus7"
cat > "$STDROOT7/stdlib/probe.mdk" <<'EOF'
export
probeFnUnrelated : Int -> Int
probeFnUnrelated x = x
EOF
cat > "$WORK/corpus7/target.mdk" <<'EOF'
probeFnNew : Int -> Int
probeFnNew x = x + 1
EOF

lint_plain7()  { MEDAKA_ROOT="$STDROOT7" "$MEDAKA" lint corpus7 > "$1" 2>&1; printf '%s\n' "$?" >> "$1"; }
lint_cached7() { MEDAKA_ROOT="$STDROOT7" "$MEDAKA" lint --cache corpus7 > "$1" 2>&1; printf '%s\n' "$?" >> "$1"; }

rm -rf "$CACHE"
lint_cached7 "$WORK/warm7_pre.txt"
if grep -q 'rule-stdlib-reimpl' "$WORK/warm7_pre.txt"; then
  bad "7a precondition: no finding before the stdlib declares a colliding export" \
      "fired before the stdlib even declares 'probeFnNew' — scenario 7 would be vacuous"
else
  ok "7a precondition: no finding before the stdlib declares a colliding export"
fi

# The stdlib now gains an export with the SAME NAME AND DECLARED SIGNATURE as
# corpus7/target.mdk's def. target.mdk ITSELF is byte-for-byte unchanged, so a
# content-hash-only cache key would HIT and silently keep serving "no finding".
cat > "$STDROOT7/stdlib/probe.mdk" <<'EOF'
export
probeFnUnrelated : Int -> Int
probeFnUnrelated x = x

export
probeFnNew : Int -> Int
probeFnNew x = x
EOF

lint_cached7 "$WORK/warm7.txt"
lint_plain7 "$WORK/cold7.txt"

if same "$WORK/cold7.txt" "$WORK/warm7.txt"; then
  ok "7b stdlib edit: warm == uncached after the stdlib gains a colliding export"
else
  bad "7b stdlib edit: warm == uncached after the stdlib gains a colliding export" \
      "$(diff "$WORK/cold7.txt" "$WORK/warm7.txt" | head -5)"
fi

if grep -q 'rule-stdlib-reimpl' "$WORK/warm7.txt"; then
  ok "7c cached run reflects the stdlib edit (finding now fires though target.mdk never changed)"
else
  bad "7c cached run reflects the stdlib edit" \
      "target.mdk's own content never changed (content-hash cache-HIT), but the stdlib now declares a colliding export — a stale cache key would still report nothing here"
fi

# 7d: an edit that moves no row of the index (a stdlib BODY, not a name or a
# signature) leaves the index key alone, so no shard is rewritten.
cat > "$STDROOT7/stdlib/probe.mdk" <<'EOF'
export
probeFnUnrelated : Int -> Int
probeFnUnrelated x = x + 0

export
probeFnNew : Int -> Int
probeFnNew x = x
EOF
CACHE_SAVE="$CACHE"
CACHE="$WORK/corpus7/.medaka/lint-cache"
[ -d "$CACHE" ] || CACHE="$WORK/.medaka/lint-cache"
before="$WORK/s7d.before"; after="$WORK/s7d.after"
shard_state > "$before"
lint_cached7 "$WORK/warm7d.txt"
shard_state > "$after"
n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq 0 ]; then
  ok "7d stdlib body-only edit rewrote no shard (the index key did not move)"
else
  bad "7d stdlib body-only edit rewrote no shard" "$n_changed shard(s) rewritten for an edit that moved no index row"
fi
if same "$WORK/warm7.txt" "$WORK/warm7d.txt"; then
  ok "7e stdlib body-only edit: output unchanged"
else
  bad "7e stdlib body-only edit: output unchanged" "$(diff "$WORK/warm7.txt" "$WORK/warm7d.txt" | head -5)"
fi

# 7f: a signature edit moves the index key, so the file's index-reading
# findings are recomputed (one shard rewritten) and the output follows the
# uncached run.
cat > "$STDROOT7/stdlib/probe.mdk" <<'EOF'
export
probeFnUnrelated : Int -> Int
probeFnUnrelated x = x + 0

export
probeFnNew : Int -> String
probeFnNew x = "x"
EOF
before="$WORK/s7f.before"; after="$WORK/s7f.after"
shard_state > "$before"
lint_cached7 "$WORK/warm7f.txt"
shard_state > "$after"
lint_plain7 "$WORK/cold7f.txt"
n_changed="$(changed_shards "$before" "$after")"
if [ "$n_changed" -eq 1 ]; then
  ok "7f stdlib signature edit re-ran the index-reading rules (1 shard rewritten)"
else
  bad "7f stdlib signature edit re-ran the index-reading rules" "$n_changed shard(s) rewritten, expected 1"
fi
if same "$WORK/cold7f.txt" "$WORK/warm7f.txt"; then
  ok "7g stdlib signature edit: warm == uncached"
else
  bad "7g stdlib signature edit: warm == uncached" "$(diff "$WORK/cold7f.txt" "$WORK/warm7f.txt" | head -5)"
fi
CACHE="$CACHE_SAVE"

# ── 8. STDLIB-INDEX CACHE POISONING (F1) ─────────────────────────────────────
# `stdlibIndexNeeded` lets an uncached run skip `buildStdlibIndexResult` for free when
# the active `--only`/`--disable` set never reads it — but a `--cache` POPULATE
# run persists the FULL rule roster regardless of which rules are
# active, so populating with every index-reading rule disabled (`rule-stdlib-reimpl`,
# `rule-let-underscore-unit`, `rule-discarded-result`,
# `rule-foldable-on-result`, `rule-walker-wildcard`,
# `rule-comment-stale-backtick`, `rule-unused-import`, `rule-bool-simplify`,
# `rule-concat-to-interp`, `rule-double-reverse`, `rule-fuse-list-pipeline`,
# `rule-match-to-map`) must not poison the
# entry with a degraded (empty) stdlib index: a LATER default-rules `--cache`
# read of the same entry must still see the finding.
# corpus/stdlib-reimpl.mdk (copied in from test/lint_rule_fixtures above) reimplements
# `list.reverse`, so it is the fixture that fires the rule under test.
# The full corpus has wildcard imports, which build the stdlib index whatever the
# disabled set is; scenario 8 therefore runs on a corpus of the one fixture, which
# has none, so that the disabled set really is the case that skips the index.
rm -rf "$CACHE" "$XDG_CACHE_HOME" corpus8
mkdir corpus8
cp corpus/stdlib-reimpl.mdk corpus8/
DISABLE8=rule-stdlib-reimpl,rule-let-underscore-unit,rule-discarded-result,rule-foldable-on-result,rule-walker-wildcard,rule-comment-stale-backtick,rule-unused-import,rule-bool-simplify,rule-concat-to-interp,rule-double-reverse,rule-fuse-list-pipeline,rule-match-to-map
"$MEDAKA" lint --disable "$DISABLE8" --cache corpus8 > "$WORK/warm8_populate.txt" 2>&1
printf '%s\n' "$?" >> "$WORK/warm8_populate.txt"
if grep -q 'rule-stdlib-reimpl' "$WORK/warm8_populate.txt"; then
  bad "8a precondition: populate run with the rule disabled reports nothing for it" \
      "rule-stdlib-reimpl fired despite --disable — scenario 8 would be vacuous"
else
  ok "8a precondition: populate run with the rule disabled reports nothing for it"
fi
# Non-vacuity, observed on the index cache (`$XDG_CACHE_HOME`): the same disabled
# set on an UNCACHED run builds no declaration index (the degraded path
# scenario 8 guards exists), while the `--cache` populate run above built one
# anyway, because it persists the full roster.
n_populate="$(find "$XDG_CACHE_HOME" -type f 2>/dev/null | wc -l | tr -d ' ')"
rm -rf "$XDG_CACHE_HOME"
"$MEDAKA" lint --disable "$DISABLE8" corpus8 > /dev/null 2>&1
n_uncached="$(find "$XDG_CACHE_HOME" -type f 2>/dev/null | wc -l | tr -d ' ')"
if [ "$n_uncached" -eq 0 ] && [ "$n_populate" -gt 0 ]; then
  ok "8a' the disabled set skips the index uncached ($n_uncached shards) yet a --cache populate builds it ($n_populate shards)"
else
  bad "8a' the disabled set skips the index uncached yet a --cache populate builds it" \
      "uncached run left $n_uncached shard(s), populate run left $n_populate — scenario 8 would be vacuous"
fi

"$MEDAKA" lint --cache corpus8 > "$WORK/warm8.txt" 2>&1
printf '%s\n' "$?" >> "$WORK/warm8.txt"
if grep -q 'rule-stdlib-reimpl' "$WORK/warm8.txt"; then
  ok "8b default-rules cache read sees the finding a disabled-rule populate run never computed"
else
  bad "8b default-rules cache read sees the finding a disabled-rule populate run never computed" \
      "cache entry was populated against an empty stdlib index (every index-reading rule disabled, --cache) and a later default --cache read silently dropped the finding"
fi

"$MEDAKA" lint corpus8 > "$WORK/cold8.txt" 2>&1
printf '%s\n' "$?" >> "$WORK/cold8.txt"
if same "$WORK/cold8.txt" "$WORK/warm8.txt"; then
  ok "8c cached read == uncached read after a disabled-rule populate"
else
  bad "8c cached read == uncached read after a disabled-rule populate" "$(diff "$WORK/cold8.txt" "$WORK/warm8.txt" | head -5)"
fi

"$MEDAKA" lint --deny rule-stdlib-reimpl --cache corpus8 > "$WORK/warm8_deny.txt" 2>&1
deny_status=$?
if [ "$deny_status" -eq 1 ]; then
  ok "8d --deny rule-stdlib-reimpl --cache exits 1 on the real finding"
else
  bad "8d --deny rule-stdlib-reimpl --cache exits 1 on the real finding" "exit $deny_status, expected 1"
fi

printf '\n%d ok, %d failing\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
