#!/usr/bin/env bash
# shell-because: instrumentation — valgrind/cachegrind/wall-clock instrumentation plus statistics; wrap gains nothing
# diff_wasm_emitted_size.sh — Slice S5 gate (#2359 closure, epic #2036 G1/G2,
# #2377).  Asserts ABSOLUTE CEILINGS on what the WasmGC backend actually
# EMITS, on all three wasm corpora (modules / plain / typed):
#
#   (a) total assembled .wasm bytes, per corpus
#   (b) the emitted-vs-reachable function-count ratio, per corpus
#
# This is the FIRST absolute ceiling on anything the wasm backend emits, as
# opposed to a relative-reduction ratio a "count the box ops"-style metric
# could lie about (F8: static op density does not predict runtime).  It is
# also the sole thing that closes #2359 — per the sprint contract's §5
# issue-closure policy, #2359 closes only when THIS instrument re-derives the
# emitted-vs-reachable ratio, not when a slice report claims a prune landed.
#
# ── "reachable" is S1's notion, not a re-derived one ─────────────────────────
# `backend/wasm_reach.mdk`'s `wasmReachPass` (landed S1) is the ONLY thing
# in this compiler that PRUNES the WasmGC MODULES emit path to what a
# program's dispatchable method names can actually reach — see that module's
# header for the exact rule.  Re-deriving reachability independently here
# (e.g. via a fresh `wasm-opt --remove-unused-module-elements` run) would
# grade something OTHER than what S1-S4 changed, and could go green while
# reporting a number that means nothing (the contract's named S1^S5
# shared-decision risk).  So the MODULES corpus's ratio is computed from the
# UNIT COUNT `wasmReachPass` itself operates over (top-level bind groups +
# impl entries — see `programUnitCount` in
# `compiler/entries/wasm_emit_modules_main.mdk`), reported via a
# MEDAKA_STATS-gated hook on that entry (same convention as
# `llvm_emit.mdk`'s `emitProgramWithStats`/`support/timer.mdk`'s
# `statsEnabled`: OFF by default, so every other gate that diffs this entry's
# stdout stays byte-identical).
#
# The PLAIN (`wasm_emit_main`, W1-W4) and TYPED (`wasm_emit_typed_main`, W5)
# entries never call `wasmReachPass` at all — that filter's documented
# SCOPE is "called ONLY from wasm_emit_modules_main.mdk" (each of those two
# entries builds its own minimal, already-small impl set, no real prelude, no
# DCE).  There is no "reachable" notion to re-derive there without inventing
# one S1 never computed — which the contract's constraint forbids — so their
# ratio is the mechanically true fact for an unfiltered path: emitted /
# emitted = 1.0 exactly.  Asserted (not skipped) as a fixed tautology print —
# it computes nothing today, and would only start being a real ceiling if one
# of these entries were ever wired to an actual reachability filter, which
# would require real code changes at that point (not just this line "starting
# to be real" on its own).
#
# ── toolchain ─────────────────────────────────────────────────────────────
# wasm-tools + node>=24 ONLY (no wasm-opt/binaryen — not in any gate's
# toolchain list).  Bytes = assembled `.wasm` file size.  Function count =
# `wasm-tools print` piped through the `^  (func ` anchor (F1's method — a
# naive `(func` grep inverts the answer by also matching `(func` type decls).
#
# Skips (exit 2) exactly like its `wasm/diff_wasm*` siblings when the
# toolchain or the prebuilt oracle binaries are missing.
# Under another shell (`sh <script>`), start again in bash: dash stops at bash syntax
# with exit 2, the code of a toolchain skip.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# A program's trap-site file table spells each source path as the emitter was
# given it, so the emitter runs from the root on relative paths: the same source
# then measures the same bytes in every checkout.
cd "$ROOT" || exit 2
RUNTIME="stdlib/runtime.mdk"
CORE="stdlib/core.mdk"

EMITBIN_MAIN="$ROOT/test/bin/wasm_emit_main"
EMITBIN_TYPED="$ROOT/test/bin/wasm_emit_typed_main"
EMITBIN_MODULES="$ROOT/test/bin/wasm_emit_modules_main"

FIXDIR_PLAIN="test/wasm/fixtures"
FIXDIR_TYPED="test/wasm/fixtures_typed"
FIXDIR_MODULES="test/wasm/fixtures_modules"

# ── absolute ceilings (S5 landing measurement, post S1-S4, sprint-branch head
#    6a93aae55 + this slice's stats-hook commit) — headroom ~15-20% over the
#    measured total so ordinary fixture churn doesn't false-positive, while a
#    reverted S1 filter (ratio -> ~1.0, byte/func count -> ~10x) still reds
#    hard.  Re-baseline via a follow-up commit if a legitimate corpus/feature
#    addition grows these for real reasons.
#    Re-baselined for #3377 (N4) at modules 2944491 B / 4283 funcs, plain
#    422794 B / 2896 funcs, typed 19943 B / 124 funcs.  Three causes: the
#    prelude's `Num`/`Eq`/`Ord U64` and U64 hash folds moved into core.mdk
#    (already past the old modules ceilings before any wasm change); the checked
#    Int operators and shifts every module that does Int arithmetic now carries
#    (`intRuntimeLines`, about +1.2% bytes on the modules corpus); and seventeen
#    new overflow/shift fixtures.
#    Re-baselined for #3298 to the measured 3495311 B / 5445 funcs (F1-floor
#    ratio 3586), with no headroom.  The `Debug`/`Display` impls for `Option`
#    and `Result` now parenthesize a nested payload through `derivedDisplayWrap`,
#    and DCE keeps those impls whole, so nearly every modules program carries
#    that wrap: three core functions plus the nine-function UTF-8 codec that
#    `stringToChars` pulls in.  Over the measured 3315557 B / 4816 funcs
#    without the wrap, that is about +3 KB and +11 funcs per program.
#    Re-baselined to the measured 3497378 B / 5504 funcs (F1-floor ratio 3625),
#    with no headroom.  The `mdk_entry_split` export marker costs one function
#    and about 35 B in every modules program; the cost is intentional, since it
#    stops an old-shape module from running `main` twice under a new host.
#    Re-baselined to the measured values below, with no headroom.  Three
#    causes stack.  Located traps: every Int arithmetic call carries its site
#    as one more i64 argument, and a module that can trap carries the location
#    writer (`$mdk_write_err_loc`, one function) plus, once it has a located
#    match, the shared non-exhaustive-match trap: about +0.5 KB and +1 function
#    per program.  The Mappable/Foldable/Semigroup/Monoid impls for Array live
#    in core.mdk, so every modules program carries them (about +71 KB and +130
#    funcs over the modules corpus).  A function declares only the W7 scratch
#    locals its own body references (#3882), which removes about 14% of the
#    bytes.  The bytes include each program's trap-site file table, which
#    spells the fixture and core.mdk paths as the emitter was given them.
#    Re-baselined to the measured 3206970 B / 5858 funcs (F1-floor ratio 3859),
#    with no headroom, for one new fixture: `tail_sites.mdk` (the tail-call
#    shapes of #1349 and #2577 at a depth that needs constant stack) is 101544 B
#    and 142 funcs on its own; the other 59 programs measure 3105426 B and 5716
#    funcs, inside the previous ceilings.
#    The modules figures are 2871821 B (CI), 6190 funcs and F1-floor ratio 4077,
#    for 61 programs: `fnctx_trmc_lambda_no_leak.mdk` is the 61st.  The funcs
#    ceiling is exact: each distinct fixed trap text a program streams is one
#    `$trapmsg_K` function called from every site, which is the 251 funcs over
#    5858 across the first 60 programs.  Those helpers are reachable, so the
#    unit-kept ratio is 2730/23524.  The bytes ceiling is the measured size rounded up to the
#    next 10000 B, so unrelated corpus growth does not trip it.
#    Re-baselined for the W8c string externs (stringStartsWith, stringEndsWith,
#    stringCountOccurrences, stringLastIndexOf).  Five helpers are added to the
#    runtime blocks that a program carries whole (`$mdk_bytes_match_at`,
#    `$mdk_str_starts_with`, `$mdk_str_ends_with` in the leaf block;
#    `$mdk_str_count_occ`, `$mdk_str_last_index_of` in the search block), so every
#    modules program pays five functions: 60 x 5 = 300 over the 6105 funcs and
#    2836325 B measured before the change.  Measured now: 2875296 B / 6403 funcs
#    (F1-floor ratio 4218).  The plain corpus gains the two new fixtures
#    `w8c_string_affix_search` and `w8c_string_count_last_index`, measured 463399 B /
#    3507 funcs.
#    W8d (stringToInt, stringReverse, stringJoin) adds three runtime blocks, each
#    behind its own use flag, so only a program that demands one pays for it.  No
#    modules program does, so the modules figures stand unchanged.  The plain corpus
#    gains the two fixtures `w8d_string_to_int` and `w8d_string_reverse_join`, which
#    carry all three blocks: 31 + 32 = 63 funcs, and 474514 B against 463399 B
#    before them (+11115 B for the two fixtures together).
#    Re-baselined for sprint lint-lang-2-stdlib-surface: the `Foldable.foldUntil`
#    method and its default, the `any`/`all`/`find`/`elem` rewrite over it,
#    `ControlFlow` with its derived Eq/Ord/Debug/Hashable, and the new
#    string externs.  Modules 2983469 B / 6613 funcs (was 6493); plain 3685
#    funcs (was 3610); the plain bytes stay inside their ceiling.
# Descriptor spelling migration: on identical writer-tree inputs the 61 old
# modules grew from 2991434 to 3136797 bytes with 6613 functions unchanged.
# physical_local_identity adds 46886 bytes and 104 functions. The
# ceiling is the measured 3183683 rounded up to the next 10000.
#
# Method tables (interp-v0-1-method-tables, S-method-table-wasm): a dictionary is a
# table of slot functions and a dictionary-routed call is a slot load, so the
# per-site dispatch chains are gone and a per-(instance, method) slot function takes
# their place.  The modules corpus measures 1459955 B (down from 3183683 B) and 6884
# funcs (up from 6717); the plain corpus 510856 B; the typed corpus 146 funcs.
# Each slot also holds a closure of the impl's own value count, for a site whose
# argument count is not the declared one: one `$codety` function per
# (instance, method) slot.
#
# Stack-safe renderers and folds: `debug` and `display` of a list render through
# one chunked renderer (1024 elements per direct loop), `foldRight` and `traverse`
# for lists fold over a reversed list, and the `Debug` impls for `Option` and
# `Result` parenthesize through the literal-aware `derivedDebugWrap`, beside the
# quote-blind `derivedDisplayWrap` that `Display` keeps.  DCE keeps
# those impls whole, so every modules program carries the chunk helpers and both
# scan modes.  The modules corpus measures 1587089 B / 7061 funcs; the plain and
# typed corpora do not carry them.  The scan's literal mode stays an `Int`,
# because a six-constructor `data` for it measured 1632812 B / 7124 funcs.  The
# funcs ceiling is exact.
#
# `stdlib/list.mdk` gained the value global `walkChunk` (the chunk length shared
# by `unsnoc` and `isSortedBy`), and a module with a value global emits one
# `$f.init.<module>` function.  Two modules fixtures reach `list` through `map`
# (`w7_map_key_not_found.mdk`) and through `hash_map` (`user_list_beside_hash_map/`),
# and each gains that one function, so the corpus goes from 7060 to 7062 funcs.  `reverse` now calls the top-level
# `reverseOnto` that `unsnoc` shares, which replaces its local `go` function
# one for one.  Inlining the literal at the two uses measured 7060 again, so the
# constant is the whole cost.  The F1-floor ratio ceiling stayed at 4652 then
# (7062 * 1000 / 1518 = 4652.2); the next block raises it.
# `debug` of a String or Char writes every control character as `\u{h}`, and
# `$mdk_dbg_quote` reads a two-byte C1 control as one unit to do it.  The
# function is in the string-leaf group every modules fixture carries, so the
# corpus grows by about 285 B a fixture: 1610058 -> 1628268 B.  No function is
# added, so the counts and the ratio stand.
MODULES_BYTES_CEIL=660000   # measured 644108 B; relative trap paths, the same in every checkout
# `map`, `set` and `string` import `seq` for their `toSeq` / `toSeqFrom`
# adapters, which pulls `seq`'s instances and the private tree enumerations of
# `map` and `set` into the modules corpus: 7062 -> 7085 funcs (+23).  `Eq` and
# `Ord` on `Map` and `Set` then became lockstep walks of those enumerations,
# and an impl is kept whole, so every fixture that reaches them gains the walk's
# functions: 7085 -> 7090 (+5).  The F1-floor ratio goes 4652 -> 4670.  Bytes
# stay under their ceiling (1595118 B), so only the function count and its ratio move.
# `split`, `replaceAll` and `lines` in `string` search with the byte-offset
# extern `stringFindBytesFrom`, which lowers to the runtime function
# `$mdk_str_find_from` in the string-search group: 7090 -> 7149 funcs (+59), and
# 1595118 -> 1610058 B.  The F1-floor ratio goes 4670 -> 4709.
# `sortBy` in `list` is a merge sort over the natural runs of an array, and
# `sort` and `sortOn` go through it.  Two modules fixtures reach `list`, through
# `map` (`w7_map_key_not_found.mdk`) and through `hash_map`
# (`user_list_beside_hash_map/`), and each gains the sort's 14 functions:
# 7149 -> 7177 funcs (+28), and 1628268 -> 1634572 B.  The F1-floor ratio goes
# 4709 -> 4727.  The sort bounds its indices with comparisons: `min` and `max`
# are methods of `Ord Int`, an impl is kept whole and so is every default of an
# interface once one instance reaches it, and with them the two fixtures gained
# 112 functions (7261).
# `writeStderr` lowers to `$mdk_eprint_bytes`, one function in the stderr
# group that `ePutStr` and every panic path carry.  Seven modules fixtures carry
# that group, and each gains the function: 7177 -> 7184 (+7).  The F1-floor
# ratio goes 4727 -> 4732 (7184 * 1000 / 1518 = 4732.2).
# `core_named_entry.mdk` maps, folds and prints a list, which keeps the prelude impls
# those reach.  It measures 329 funcs and 87772 B; the corpus without it is 7082 funcs
# and 1610703 B.  The F1-floor ratio is 4882 (7411 * 1000 / 1518 = 4882.1).
# `fromList` in `map` sorts a list that is not ascending in an array (insertion-sorted
# runs, bottom-up merges) and builds the tree from the array.  One modules fixture
# reaches it (`w7_map_key_not_found.mdk`) and gains the sort's functions, the array
# runtime functions they call and `map`'s `$f.init` for the run-width global:
# 7411 -> 7429 funcs (+18), and 1698475 -> 1707820 B.  The F1-floor ratio goes
# 4882 -> 4893 (7429 * 1000 / 1518 = 4893.9).  Inlining the run width measured 7427.
# Reach follows dictionary routes, so an instance no route names is dropped with what
# only it reached, and a trap text is written by words through `$mdk_write_err_word`:
# with `dict_only_instance.mdk` added the corpus is 3791 funcs and 644108 B, and keeps
# 835 of 29405 units.  The F1-floor ratio is 2497 (3791 * 1000 / 1518 = 2497.3).
# A program that calls an extern with a size, an offset or an index carries the function
# that narrows an `Int` to i32 (`$mdk_int_i32`), or the three that check one
# (`argCheckRuntimeLines`): 3791 -> 3803 funcs (+12) and 647651 B.  The F1-floor ratio
# goes 2497 -> 2505 (3803 * 1000 / 1518 = 2505.3).
MODULES_FUNCS_CEIL=3803   # measured, exact
MODULES_RATIO_CEIL_X1000=30   # ratio * 1000, integer-only arithmetic (no bc/awk float compare)

# Descriptor migration measured 508888 plain bytes and 3685 functions; the
# merged corpus measures 509264 bytes and 3689 functions. Four RNG fixtures
# add one mdk_rng_ensure each.
#
# Value globals initialise at startup in per-module `$f.init.*` functions and carry
# no force function.  The ceilings below were set when a call-bearing global carried
# a `$force_` function plus the checked-arithmetic helpers and trap texts its body
# calls; they stand, with room.  The Num Int fromInt fold shrinks the modules corpus
# to 1368797 B (CI) / 6310 funcs; its ceilings stand.
# `str_extern_in_guard_only.mdk` and `clos_call_in_guard_only.mdk` measure 62 funcs and
# 8981 B together; the corpus without them is 3713 funcs and 523139 B.
# `$mdk_write_err_word` is one function in each module that writes a trap text: 105 of
# the plain fixtures and 12 of the typed ones.
# The same functions add 20 to the plain fixtures: 3903 -> 3923.
PLAIN_BYTES_CEIL=520000   # measured 516263 B
PLAIN_FUNCS_CEIL=3923   # measured, exact

# The three sentinel_param_* fixtures (a user binder spelled like a generated
# sentinel) measure 2763 + 2353 + 2739 = 7855 B and 19 + 18 + 19 = 56 funcs;
# both ceilings count them.
TYPED_BYTES_CEIL=31000   # measured 30350 B
TYPED_FUNCS_CEIL=237   # measured, exact

# ── exact per-corpus fixture-count floors (F2/S1-2 closure) ────────────────
# These corpus sizes are fixed and every prior sprint measurement (S1-S5's own
# reports) found 0 gap on all three. `checked == 0` alone only catches "compared
# NOTHING" — it stays green when SOME fixtures silently degrade to gap while
# every ceiling above still improves (fewer bytes/funcs/ratio look like a win
# when they're actually fixtures dropping out). A gap appearing at all here is
# itself the regression signal this gate exists to catch.
# The modules entry gets the stdlib root as its fifth argument, as
# diff_wasm_modules.sh passes it, so a fixture that imports a stdlib module
# (`w7_map_key_not_found.mdk`, `user_list_beside_hash_map/`) emits instead of
# counting as a gap: 62 ok / 1 gap became 64 ok / 0 gap, 1249673 B / 5817 funcs
# became 1388078 B / 6300 funcs, inside the ceilings above.
MODULES_OK_EXACT=66
PLAIN_OK_EXACT=175
TYPED_OK_EXACT=13

# ── F1's wasm-opt-derived function-count floor (F2/S2-4) ───────────────────
# 1,518 — a FIXED historical reference number from F1's research pass (the
# modules corpus as it stood then, aggregate), not a fresh reachability
# computation (that would violate the S1^S5 shared-decision constraint — see
# the header note above). Used only as the denominator for a second,
# function-level ratio the contract's §7 exit criterion 2 literally asks for
# ("emitted-vs-reachable FUNCTION ratio") — the existing reach-ratio is a UNIT
# ratio (S1's own notion), not this.
F1_MODULES_FUNCS_FLOOR=1518
MODULES_F1_RATIO_CEIL_X1000=2505  # 3803 * 1000 / 1518 = 2505.3, see the ceilings above

command -v wasm-tools >/dev/null 2>&1 || { echo "wasm-tools not on PATH — skipping S5 emitted-size gate"; exit 2; }
NODE=node
major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$major" -lt 24 ]; then
  export NVM_DIR="$HOME/.nvm"
  # shellcheck disable=SC1091
  [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh" >/dev/null 2>&1 && nvm use 24 >/dev/null 2>&1 || true
  major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
fi
[ "$major" -ge 24 ] || { echo "S5 SKIP  Node >= 24 required (have $($NODE --version 2>/dev/null))"; exit 2; }
[ -x "$EMITBIN_MAIN" ]    || { echo "build the wasm emitter oracles first: sh test/wasm/build_wasm_oracle.sh (missing $EMITBIN_MAIN)"; exit 2; }
[ -x "$EMITBIN_TYPED" ]   || { echo "build the wasm emitter oracles first: sh test/wasm/build_wasm_oracle.sh (missing $EMITBIN_TYPED)"; exit 2; }
[ -x "$EMITBIN_MODULES" ] || { echo "build the wasm emitter oracles first: sh test/wasm/build_wasm_oracle.sh (missing $EMITBIN_MODULES)"; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0

# ── PLAIN corpus (W1-W4, no reach filter — ratio is a tautology canary) ────
plain_bytes=0; plain_funcs=0; plain_ok=0; plain_gap=0
for f in "$FIXDIR_PLAIN"/*.mdk; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  wat="$WORK/plain.$name.wat"; err="$WORK/plain.$name.err"; wasm="$WORK/plain.$name.wasm"
  if ! "$EMITBIN_MAIN" "$f" > "$wat" 2>"$err"; then plain_gap=$((plain_gap+1)); continue; fi
  if ! wasm-tools parse "$wat" -o "$wasm" 2>>"$err"; then plain_gap=$((plain_gap+1)); continue; fi
  if ! wasm-tools validate --features=all "$wasm" 2>>"$err"; then plain_gap=$((plain_gap+1)); continue; fi
  sz=$(wc -c < "$wasm")
  fc=$(wasm-tools print "$wasm" 2>/dev/null | grep -c '^  (func ')
  plain_bytes=$((plain_bytes+sz)); plain_funcs=$((plain_funcs+fc)); plain_ok=$((plain_ok+1))
done

# ── TYPED corpus (W5, no reach filter — ratio is a tautology canary) ───────
typed_bytes=0; typed_funcs=0; typed_ok=0; typed_gap=0
for f in "$FIXDIR_TYPED"/*.mdk; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  wat="$WORK/typed.$name.wat"; err="$WORK/typed.$name.err"; wasm="$WORK/typed.$name.wasm"
  if ! "$EMITBIN_TYPED" "$RUNTIME" "$f" > "$wat" 2>"$err"; then typed_gap=$((typed_gap+1)); continue; fi
  if ! wasm-tools parse "$wat" -o "$wasm" 2>>"$err"; then typed_gap=$((typed_gap+1)); continue; fi
  if ! wasm-tools validate --features=all "$wasm" 2>>"$err"; then typed_gap=$((typed_gap+1)); continue; fi
  sz=$(wc -c < "$wasm")
  fc=$(wasm-tools print "$wasm" 2>/dev/null | grep -c '^  (func ')
  typed_bytes=$((typed_bytes+sz)); typed_funcs=$((typed_funcs+fc)); typed_ok=$((typed_ok+1))
done

# ── MODULES corpus (W9, S1's reach filter — the real ratio) ───────────────
mod_bytes=0; mod_funcs=0; mod_reach_total=0; mod_reach_kept=0; mod_ok=0; mod_gap=0
process_modules_one() {
  name="$1"; entry="$2"; root="$3"
  wat="$WORK/mod.$name.wat"; err="$WORK/mod.$name.err"; wasm="$WORK/mod.$name.wasm"
  if ! MEDAKA_STATS=1 "$EMITBIN_MODULES" "$RUNTIME" "$CORE" "$entry" "$root" stdlib > "$wat" 2>"$err"; then mod_gap=$((mod_gap+1)); return; fi
  if ! wasm-tools parse "$wat" -o "$wasm" 2>>"$err"; then mod_gap=$((mod_gap+1)); return; fi
  if ! wasm-tools validate --features=all "$wasm" 2>>"$err"; then mod_gap=$((mod_gap+1)); return; fi
  sz=$(wc -c < "$wasm")
  fc=$(wasm-tools print "$wasm" 2>/dev/null | grep -c '^  (func ')
  rt=$(grep 'wasm-reach-total-units' "$err" | awk -F'\t' '{print $2}')
  rk=$(grep 'wasm-reach-kept-units' "$err" | awk -F'\t' '{print $2}')
  mod_bytes=$((mod_bytes+sz)); mod_funcs=$((mod_funcs+fc))
  mod_reach_total=$((mod_reach_total+rt)); mod_reach_kept=$((mod_reach_kept+rk))
  mod_ok=$((mod_ok+1))
}
for f in "$FIXDIR_MODULES"/*.mdk; do
  [ -f "$f" ] || continue
  process_modules_one "$(basename "$f")" "$f" "$(dirname "$f")"
done
for dir in "$FIXDIR_MODULES"/*/; do
  [ -d "$dir" ] || continue
  entry="${dir%/}/entry.mdk"
  [ -f "$entry" ] || continue
  process_modules_one "$(basename "${dir%/}")" "$entry" "${dir%/}"
done

checked=$((plain_ok+typed_ok+mod_ok))
if [ "$checked" -eq 0 ]; then
  echo "FAIL  0 fixtures checked across all three corpora — this is NOT a pass"
  exit 1
fi

echo "S5 emitted-size — modules: $mod_ok ok / $mod_gap gap, plain: $plain_ok ok / $plain_gap gap, typed: $typed_ok ok / $typed_gap gap"

check_exact() {
  label="$1"; actual="$2"; expect="$3"
  if [ "$actual" -ne "$expect" ]; then
    echo "FAIL  $label = $actual, expected exactly $expect (a fixture silently degraded to gap)"
    fail=1
  else
    echo "ok    $label = $actual (expected exactly $expect)"
  fi
}
check_exact "modules ok-count" "$mod_ok"   "$MODULES_OK_EXACT"
check_exact "plain ok-count"   "$plain_ok" "$PLAIN_OK_EXACT"
check_exact "typed ok-count"   "$typed_ok" "$TYPED_OK_EXACT"

check_ceil() {
  label="$1"; actual="$2"; ceil="$3"
  if [ "$actual" -gt "$ceil" ]; then
    over=$((actual-ceil))
    echo "FAIL  $label = $actual exceeds ceiling $ceil (over by $over)"
    fail=1
  else
    echo "ok    $label = $actual (ceiling $ceil)"
  fi
}

check_ceil "modules bytes"        "$mod_bytes"  "$MODULES_BYTES_CEIL"
check_ceil "modules funcs"        "$mod_funcs"  "$MODULES_FUNCS_CEIL"
mod_ratio_x1000=$(( mod_reach_total > 0 ? (mod_reach_kept * 1000) / mod_reach_total : 1000 ))
check_ceil "modules unit-kept-ratio*1000 (kept=$mod_reach_kept/total=$mod_reach_total)" "$mod_ratio_x1000" "$MODULES_RATIO_CEIL_X1000"
# Function-level ratio the contract's §7 exit criterion 2 literally names
# ("emitted-vs-reachable FUNCTION ratio") — distinct from the unit-kept-ratio
# above (which moves only with how much of S1's INPUT the filter keeps, and
# barely varies since the prelude dominates the denominator). Compares actual
# emitted function count against F1's fixed, already-measured floor.
mod_f1_ratio_x1000=$(( (mod_funcs * 1000) / F1_MODULES_FUNCS_FLOOR ))
check_ceil "modules emitted/F1-floor-ratio*1000 (funcs=$mod_funcs/F1-floor=$F1_MODULES_FUNCS_FLOOR)" "$mod_f1_ratio_x1000" "$MODULES_F1_RATIO_CEIL_X1000"

check_ceil "plain bytes"          "$plain_bytes" "$PLAIN_BYTES_CEIL"
check_ceil "plain funcs"          "$plain_funcs" "$PLAIN_FUNCS_CEIL"
# no reach filter on this entry (wasm_reach.mdk SCOPE) — emitted/emitted = 1.0 always
echo "ok    plain reach-ratio = 1.000 (no reach filter wired; tautology canary)"

check_ceil "typed bytes"          "$typed_bytes" "$TYPED_BYTES_CEIL"
check_ceil "typed funcs"          "$typed_funcs" "$TYPED_FUNCS_CEIL"
echo "ok    typed reach-ratio = 1.000 (no reach filter wired; tautology canary)"

exit "$fail"
