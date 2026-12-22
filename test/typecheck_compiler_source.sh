#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# test/typecheck_compiler_source.sh — strict-typecheck gate over the COMPILER'S
# OWN SOURCE.
#
# Pain point: `make medaka` + the self-compile fixpoint run the typechecker (for
# route-stamping / dict-passing) but never consult `hadTypeErrors()` — so an
# ill-typed compiler source can build green (only an oracle's `medaka build`/
# `medaka check` would catch it, and nothing runs that over the WHOLE compiler
# today). This gate closes that hole: it runs the project-wide diagnostics
# driver (compiler/entries/diagnostics_project_main.mdk, oracle at
# test/bin/diagnostics_project_main, same one test/diff_compiler_fmt_test.mdk's
# `analyzeProjectFixtureFailures` uses) over `compiler/driver/medaka_cli.mdk` —
# the real top-level CLI entry,
# whose transitive imports pull in essentially every compiler subsystem
# (frontend/types/ir/backend/driver/tools) in one closure — and FAILS if any
# ERROR-severity diagnostic is reported anywhere in the graph.
#
# ⚠️ COVERAGE GAP (issue #472): the medaka_cli.mdk closure above only reaches
# modules IMPORTED (transitively) from the CLI. `compiler/entries/*.mdk` are
# SEPARATE probe entry points (fuzz_gen_main, core_ir_typed_modules_dump_main,
# etc.) not reachable from medaka_cli — so a type error introduced only in one
# of those was never caught here (PR #465's DData re-signing merged 12/12 green
# while fuzz_gen_main, which hand-builds AST, silently stopped typechecking;
# caught 24h later by nightly). This gate closes THAT hole too: after the
# medaka_cli pass, it also typechecks EVERY compiler/entries/*.mdk file, through
# the same oracle with the same `compiler stdlib` search roots. Both run as ONE
# synthetic root importing the CLI and every entry (see "Passes 1+2" below): the
# per-entry fan-out it replaced re-checked the shared closure 73 times.
#
# WARNING-severity diagnostics (e.g. the internal-only `arrayGetUnsafe` notes,
# non-exhaustive-match warnings) do NOT fail this gate — only `error`/`error@` is
# treated as failing, mirroring the `<severity>:` convention documented in
# compiler/entries/diagnostics_project_main.mdk's own output format.
#
# ⚠️ SLOW ORACLE, NOT SLOW GATE: the compiled oracle runs in ~75s over the
# aggregate closure (~400 modules, no incremental caching) — seconds-fast relative to
# `medaka run` (the tree-walking interpreter, which never finishes over the whole
# compiler in practice), but slow relative to the other diff_compiler_*.sh gates.
# For that reason it is NOT picked up by run_gates.sh's default
# `diff_compiler_*` glob; it is wired in as an explicit extra gate (see
# run_gates.sh's EXTRA_GATES).
#
# Usage: sh test/typecheck_compiler_source.sh
# Exit:  0 clean (zero error-severity diagnostics, entries count > 0);
#        1 an error-severity diagnostic was found (offending FILE + lines printed),
#          the oracle crashed, an entry was not analysed, or the entries glob matched zero files;
#        2 oracle missing (build it first: FORCE=1 JOBS=1 sh test/build_oracles.sh),
#          or ./medaka + ./medaka_emitter missing for pass 3 (run `make medaka`).
#
# ⚠️ TWO DRIVERS, NOT ONE (issue #1811). Passes 1 and 2 below run the CHECK
# driver (`analyzeProject`). `medaka run`/`medaka build` typecheck through a
# SECOND driver (`elaborateModules`, after a graph-global
# buildStandaloneShadowsGraph/prePassDictArg rewrite) that derives errors the
# first one structurally cannot see. Pass 3 runs that second driver over the
# same closure. See pass 3's own header for why it costs a whole `medaka build`.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELF="$ROOT/test/bin/diagnostics_project_main"
# NOTE: paths passed to the oracle must be RELATIVE to $ROOT (module ids are
# derived from these path strings — mixing an absolute entry with relative
# roots, or vice versa, makes the loader miss the module-under-root match and
# error "unknown module"). Run with cwd=$ROOT and pass everything relative.
RT="stdlib/runtime.mdk"
CORE="stdlib/core.mdk"
ENTRY="compiler/driver/medaka_cli.mdk"

[ -x "$SELF" ] || {
  echo "SKIP: build the oracle first: FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one $(basename "$SELF") (missing $SELF)"
  exit 2
}

# ── Passes 1+2: ONE aggregate closure (medaka_cli + every compiler/entries/*.mdk) ──
# Typechecking each entry as its own root re-checked the shared ~300-module compiler
# closure 73 times (~13 min wall, ~38 CPU-min). A module's diagnostics do not depend on
# which root reached it, so one synthetic root that imports the CLI and every entry
# checks the same modules once (~75s). One consequence: entries now share one scope, so
# two entries defining the same orphan impl red here as `conflicting impl` (attributed to
# the synthetic root) though each is fine alone; give such a probe a distinct type. The root lives in a temp dir passed as an extra
# search root, so nothing is written to the tree. Completeness is asserted below: every
# entry file must show up as a `## FILE` block, so a silently dropped entry reds the gate.
RESULTS="$(mktemp -d)"
elab_pid=
trap '[ -n "$elab_pid" ] && { pkill -P "$elab_pid" 2>/dev/null; kill "$elab_pid" 2>/dev/null; }; rm -rf "$RESULTS"' EXIT

entries="$(cd "$ROOT" && ls compiler/entries/*.mdk 2>/dev/null)"
n_entries=0
if [ -n "$entries" ]; then
  n_entries="$(printf '%s\n' "$entries" | wc -l | tr -d ' ')"
fi

if [ "$n_entries" -eq 0 ]; then
  echo "FAIL: compiler/entries/*.mdk glob matched ZERO files — this is a mis-glob, not a clean tree (a gate that checks nothing must not pass)."
  exit 1
fi

# Pass 3 (the elaborate-driver `medaka build`, see its header below) is independent of
# the aggregate check, so it starts now and runs alongside it; its verdict is read at pass 3.
MEDAKA_BIN="${MEDAKA:-$ROOT/medaka}"
if [ ! -x "$MEDAKA_BIN" ]; then
  echo "SKIP: the elaborate arm needs the compiler binary: run \`make medaka\` first (missing $MEDAKA_BIN)"
  exit 2
fi
if [ -z "${MEDAKA_EMITTER:-}" ] && [ ! -x "$ROOT/medaka_emitter" ]; then
  echo "SKIP: the elaborate arm needs the native emitter: run \`make medaka\` first (missing $ROOT/medaka_emitter)"
  exit 2
fi

elab_log="$RESULTS/elaborate.log"
# [D-BUILD-PIPE]: `medaka build`'s exit code does NOT survive a pipe — redirect
# to a file, read $? immediately, and read the file only afterwards.
(cd "$ROOT" && MEDAKA_STRICT=1 MEDAKA_CLANG_OPT=-O0 \
  "$MEDAKA_BIN" build "$ENTRY" -o "$RESULTS/medaka_cli.elabprobe" > "$elab_log" 2>&1; \
  echo $? > "$RESULTS/elaborate.status") &
elab_pid=$!


AGG_ROOT="$RESULTS/aggroot"
mkdir -p "$AGG_ROOT"
{
  echo "import driver.medaka_cli as Cli"
  i=0
  for e in $entries; do
    i=$((i + 1))
    echo "import entries.$(basename "$e" .mdk) as E$i"
  done
  echo "main = 0"
} > "$AGG_ROOT/typecheck_gate_all.mdk"

out="$(cd "$ROOT" && "$SELF" "$RT" "$CORE" "$AGG_ROOT/typecheck_gate_all.mdk" "$AGG_ROOT" compiler stdlib 2>&1)"
status=$?

if [ "$status" -ne 0 ]; then
  echo "FAIL: diagnostics_project_main exited $status (crash, not a diagnostic) — output:"
  printf '%s\n' "$out"
  exit 1
fi

# Bucket the flat "## FILE <path>" / "<severity>[@line:col]: <message>" stream
# by file, then report only files carrying at least one error-severity line.
errors="$(printf '%s\n' "$out" | awk '
  /^## FILE / { file = $0; next }
  /^error(@|:)/ { print file; print; next }
')"

if [ -n "$errors" ]; then
  echo "FAIL: compiler source has type errors (medaka_cli.mdk + entries closure):"
  echo "$errors"
  exit 1
fi

# Completeness (#637): every entry, and the CLI entry, must have been analysed.
seen="$(printf '%s\n' "$out" | sed -n 's/^## FILE //p')"
missing=0
for e in $entries "$ENTRY"; do
  if ! printf '%s\n' "$seen" | grep -Fxq "$e"; then
    echo "FAIL: $e produced no \`## FILE\` block — it was not typechecked; this run is INCOMPLETE, not green."
    missing=$((missing + 1))
  fi
done
[ "$missing" -eq 0 ] || exit 1

echo "PASS: medaka_cli.mdk closure is type-clean (0 error-severity diagnostics)."
echo "typechecked $n_entries entries"

# ── shared comment-filtered-mention helper (#1237) ──────────────────────────
# The producer/carrier ratchets below (and the two carrier-classification loops
# further down) all answer the same underlying question -- "does this name
# appear in this file OUTSIDE a leading-comment line?" -- with the same filter:
# `^[[:space:]]*--`, i.e. LEADING comments only (a trailing side comment or a
# string literal merely naming the pattern would trip it spuriously). That
# filter used to be copy-pasted five times; collapsing it to one home means
# hardening it (a deliberately separate, NOT-urgent change -- see #1237) is a
# one-place edit, and the next carrier family is a one-line call rather than a
# sixth copy.
#
# ratchet_name_live_in PATTERN FILE
#   Success (exit 0) iff FILE mentions the whole-word/alternation PATTERN
#   outside a leading-comment line. PATTERN is a `grep -wE` pattern (a literal
#   name or a `|`-alternation) -- `-E` is a no-op on a plain literal, so one
#   form covers both.
ratchet_name_live_in() {
  grep -wE "$1" "$2" | grep -qvE '^[[:space:]]*--'
}
# ratchet_producer_files PATTERN
#   Prints the sorted, newline-separated list of tracked-or-untracked
#   (non-ignored) `.mdk` files that mention PATTERN outside a leading-comment
#   line (empty output => no hits). `--untracked` is load-bearing: plain
#   `git grep` sees tracked files only, so a new violating file passed (#1222).
ratchet_producer_files() {
  git -C "$ROOT" grep --untracked -lwE -- "$1" -- '*.mdk' 2>/dev/null \
    | while IFS= read -r f; do
        if ratchet_name_live_in "$1" "$ROOT/$f"; then
          echo "$f"
        fi
      done | LC_ALL=C sort
}

# Self-check (#1222): the helper must see an UNTRACKED violating file. Runs against
# a throwaway repo so the real tree is never written.
(
  ROOT="$(mktemp -d)"
  trap 'rm -rf "$ROOT"' EXIT
  git -C "$ROOT" init -q
  printf 'x = OriginUnresolved\n' > "$ROOT/untracked_violator.mdk"
  got=$(ratchet_producer_files 'OriginUnresolved')
  if [ "$got" != "untracked_violator.mdk" ]; then
    echo "FAIL: ratchet_producer_files missed an untracked violating .mdk (#1222); got: '$got'"
    exit 1
  fi
) || exit 1
echo "  ok: ratchet helper sees untracked files"

# ── #1110 §8 I6.3 producer ratchet ─────────────────────────────────────────
# `OriginUnresolved` (frontend/ast.mdk) is the "no identity was available"
# inhabitant of `TyConOrigin`, and DICT-SEMANTICS.md §8 I6.3 forbids a sentinel
# origin whose meaning is decided per call site. It survives resolve in exactly
# two shapes, both honest ABSENCE: a name in no scope at all, and a loader-less
# (flat) driver that has no module id for the user's own declarations. What must
# never appear is a THIRD shape — a post-resolve site minting the sentinel onto a
# head that already had, or should have had, a real identity.
#
# That is not hypothetical: it bit the carrier PR twice (typecheck's `RScalar`
# synthesis, and `substTyVars` rebuilding a node from its name alone — both since
# moved to `tyConBuiltin` / node-preserving). This pins the producer set so a
# third one cannot land silently.
#
# TWO checks, because the first alone is a hole: `tyConUnresolved` is only the
# HELPER, and a direct `TyCon { …, tyConOrigin = OriginUnresolved }` record
# literal bypasses it entirely. So the constructor itself is pinned too. Its
# allowed set is SMALLER, and deliberately so — `frontend/{parser,desugar}.mdk`
# and the fuzz generator all go through the helper, so only the module that
# DEFINES the type and the module that CONSUMES it in a pattern may name it.
#
# ⚠️ It lives HERE, in a gate the `compiler-soundness` job runs (narrowed on
# `compiler_touched`/`soundness_corpora`), rather than in the topically-better
# `test/check_removed_constructs.sh` — that one is NIGHTLY-only, so a ratchet
# in it cannot block the PR that breaks it.
#
# ⚠️ This is a PRODUCER ratchet, not the runtime drain #1110 asks for. It cannot
# see whether a driver forgot to stamp, nor whether one stamped the WRONG id --
# the defect class review found in the first cut.
#
echo "checking #1110 OriginUnresolved producer set ..."
tyconun_allowed="compiler/entries/fuzz_gen_main.mdk
compiler/frontend/ast.mdk
compiler/frontend/desugar.mdk
compiler/frontend/parser.mdk
compiler/tools/lint_index.mdk
compiler/tools/prop_runner_test.mdk"
# `tools/lint_index.mdk` builds the result type of a constructor row (`T a b`)
# from names read off PARSED declarations; lint never resolves, so there is no
# identity to stamp (the same honest absence as the parser's own heads).
# ⚠️ THIS LIST IS FILENAMES, so it cannot tell CONSTRUCTION from a PATTERN, and a
# ⚠️ types/tc_mono.mdk IS on this list (as of #1110 unit D, in typecheck.mdk before the
# Phase 4 split), and it is the one entry that mints the sentinel at a layer this
# ratchet's prose was not written for. Its mentions are the `Mono` layer, NOT `Ty`:
# `tconUnresolved n = TCon n OriginUnresolved` and its two callers. `Mono` has no stamping pass and therefore no
# immunity rule to make a wrong first write permanent, so the hazard the paragraph
# above describes does not transfer -- what transfers is the weaker requirement that
# a site claiming "no identity available" be deliberate and few.
#
# 🚨 BUT A FILENAME ENTRY EXEMPTS THE WHOLE FILE, INCLUDING ANY FUTURE
# `Ty`-LAYER `TyCon { …, tyConOrigin = OriginUnresolved }` LITERAL IN IT -- which is
# precisely the bypass this ratchet's FAIL message exists to catch. Nothing is masked
# today, and rather than accept the forward-looking softening the exemption is made
# LINE-GRAINED by the companion check just below: the `OriginUnresolved`-bearing lines
# of typecheck.mdk and the tc_*.mdk modules are pinned by text, so a `Ty`-layer literal
# added there fails even though the filename is allow-listed.
# ⚠️ `compiler/types/route_key.mdk`: same entry, same reason, same "red since
# `B-2.2-a`" caveat as `occun_allowed` above. Its three hits are the DOCTEST FIXTURES
# `rkTyInt`/`rkTyBool`/`rkTyList` — `TyCon { …, tyConOrigin = OriginUnresolved }`,
# built to be exactly the node a LOADER-LESS driver hands the mint, because the
# doctests' whole job is to pin that the absent-origin arm still spells the bare
# interface name. A `tyConUnresolved` call would satisfy the letter of this ratchet
# and move the file onto `tyconun_allowed` instead; the literal is kept because the
# fixture is asserting the SHAPE.
# 🚨 THIS ENTRY IS NOW LINE-GRAINED BY A COMPANION CHECK (`rk_originun_allowed`,
# below the `tc_originun` one), AND THE SENTENCE THAT USED TO END THIS PARAGRAPH —
# "the file mints nothing the pipeline consumes" — IS THE REASON. It was true when
# `B-2.2-a` landed the module inert and FALSE by the time `B-2.2-b1`/`-e` wired
# `implRouteKeyWord`/`routeWordFor` into `typecheck.mdk`'s live route path, in the
# same sprint. A filename entry granted on "nothing calls this file" cannot survive
# the file acquiring callers, so the exemption is pinned to its four actual lines
# the way the typecheck family's is.
# `types/tc_env_test.mdk` holds the impl-environment probe corpus (the `ieByHead` immunity
# probe row carries an unresolved impl origin) that used to sit in `tc_env.mdk` beside the
# doctests it served; the fixture is a test input and the file feeds no pipeline stage.
# The scope and typecheck sibling tests observe unresolved default-owner origins
# in total matches. Their sole eliminator lines are pinned below; this grants no
# new constructor mint.
# `types/interface_sexp.mdk` is the interface codec: it writes the sentinel as
# `unresolved` and reads that atom back, so it reproduces an origin a frozen row
# already held and acquires none. `frontend/ast_codec.mdk` and its sibling test do
# the same for the elaborated tree: they name the constructor to write and read it.
# `frontend/parser.mdk`, `frontend/desugar.mdk` and `entries/fuzz_gen_main.mdk` build the
# four nodes that carry a constructor origin (`PCon`, `PRec`, `ERecordCreate`,
# `EVariantUpdate`) BEFORE resolve, where the field has no answer yet, so they write the
# sentinel directly; the `*_test.mdk` files listed build the same nodes as inputs. Two
# post-resolve files are here for a reason each: `ir/core_ir_eval.mdk` reads a `PCon` back
# from a Core IR head, which carries no origin and names a constructor that may be a
# user's, so `OriginBuiltin` would be false (I6.3 speaks of the typechecked surface tree,
# which this is not); `frontend/exhaust.mdk` builds witness patterns from an oracle's
# constructor NAME alone, for rendering, and never reads them back by identity. Every
# other post-resolve rebuild carries the origin it matched or writes `OriginBuiltin`.
# `frontend/resolved_check.mdk` is validator clause 1's origin half: it matches the
# sentinel to report a head left without a declaring module, and builds none.
originun_allowed="compiler/backend/bc_emit_pattern_test.mdk
compiler/backend/package_identity_sexp_test.mdk
compiler/backend/wasm_fn_values_test.mdk
compiler/entries/fuzz_gen_main.mdk
compiler/eval/eval_test.mdk
compiler/frontend/ast.mdk
compiler/frontend/ast_codec.mdk
compiler/frontend/ast_codec_test.mdk
compiler/frontend/ast_test.mdk
compiler/frontend/desugar.mdk
compiler/frontend/exhaust.mdk
compiler/frontend/exhaust_test.mdk
compiler/frontend/parser.mdk
compiler/frontend/resolve.mdk
compiler/frontend/resolved_check.mdk
compiler/frontend/resolved_check_test.mdk
compiler/ir/core_ir_eval.mdk
compiler/ir/core_ir_lower_test.mdk
compiler/ir/core_ir_sexp.mdk
compiler/ir/core_ir_sexp_parse.mdk
compiler/ir/core_opt_simplify_test.mdk
compiler/ir/core_walk_test.mdk
compiler/tools/check_policy.mdk
compiler/tools/native_props_test.mdk
compiler/tools/prop_plan.mdk
compiler/tools/prop_runner_test.mdk
compiler/types/capability_manifest.mdk
compiler/types/interface_sexp.mdk
compiler/types/prelude_elab_test.mdk
compiler/types/route_key.mdk
compiler/types/scopes_test.mdk
compiler/types/tc_diag_text.mdk
compiler/types/tc_dispatch_evidence.mdk
compiler/types/tc_env.mdk
compiler/types/tc_env_test.mdk
compiler/types/tc_mono.mdk
compiler/types/tc_solve.mdk
compiler/types/tc_solve_givens.mdk
compiler/types/tc_stamp.mdk
compiler/types/tc_state.mdk
compiler/types/tc_test_support.mdk"
tyconun_actual=$(ratchet_producer_files 'tyConUnresolved')
if [ "$tyconun_actual" != "$tyconun_allowed" ]; then
  echo "FAIL: the #1110 \`tyConUnresolved\` producer set changed."
  echo "  allowed (PRE-RESOLVE construction only):"
  printf '    %s\n' $tyconun_allowed
  echo "  actual:"
  printf '    %s\n' $tyconun_actual
  echo "  A POST-RESOLVE producer reintroduces the \`OriginUnresolved\` sentinel"
  echo "  DICT-SEMANTICS.md §8 I6.3 forbids. Use \`tyConBuiltin\` for a language-"
  echo "  provided head, or preserve the node you are rebuilding. If the new site"
  echo "  really is pre-resolve, add it to the list above and say why in the PR."
  exit 1
fi
echo "  ok: $(printf '%s\n' "$tyconun_actual" | grep -c .) pre-resolve producer file(s)"

# The DECLARATION-layer peers (#1110): `dDataUnresolved` / `dTypeAliasUnresolved` /
# `dNewtypeUnresolved` / `dInterfaceUnresolved` mint a type DECLARATION whose module
# identity has not been acquired. Same hazard as the `Ty` layer, one layer down: a
# POST-resolve call re-synthesises a decl from its projected fields and silently
# resets an identity resolve already stamped — and the immunity rule
# (`fillDeclOrigin` fills only an unresolved origin) makes that reset PERMANENT.
# The remedy is a record UPDATE (`DData { d | dataCtors = … }`), which is what every
# rebuild site in the tree now uses.
#
# ⚠️ `tools/printer.mdk` IS on this list, and it is the one entry that is not
# pre-resolve. `printNamedFieldData`'s fallback arm builds a throwaway `DData` purely
# to reach `printDecl`'s arm, and every renderer STRIPS decl identity the way `ELoc`
# is stripped — so the origin of that node is unobservable by construction, and the
# node itself is discarded in the same expression. It is listed with that reasoning
# rather than silently tolerated; a NEW entry needs its own.
# ir/dce_test.mdk constructs fresh synthetic input for the reachability tests;
# these declarations have never acquired a resolver identity.
declun_allowed="compiler/entries/fuzz_gen_main.mdk
compiler/frontend/ast.mdk
compiler/frontend/parser.mdk
compiler/ir/dce_test.mdk
compiler/tools/printer.mdk"
declun_actual=$(ratchet_producer_files 'dDataUnresolved|dTypeAliasUnresolved|dNewtypeUnresolved|dInterfaceUnresolved')
if [ "$declun_actual" != "$declun_allowed" ]; then
  echo "FAIL: the #1110 decl-layer unresolved-producer set changed."
  echo "  allowed (PRE-RESOLVE construction, plus the identity-stripping printer):"
  printf '    %s\n' $declun_allowed
  echo "  actual:"
  printf '    %s\n' $declun_actual
  echo "  A post-resolve call to one of these RESETS an acquired decl identity, and"
  echo "  the immunity rule makes that permanent. Rebuild with a record UPDATE"
  echo "  (\`DData { d | dataCtors = … }\`) instead. If the new site really is"
  echo "  pre-resolve, add it to the list above and say why in the PR."
  exit 1
fi
echo "  ok: $(printf '%s\n' "$declun_actual" | grep -c .) decl-layer producer file(s)"

# The INTERFACE-OCCURRENCE peers (#1110 PR B): `constraintUnresolved` /
# `requireUnresolved` / `superUnresolved` / `dImplUnresolved` mint a node that NAMES
# an interface at a use site (`=>` predicate, `requires`, superinterface, `impl`
# head) whose module identity has not been acquired. Same hazard, same remedy as
# the two ratchets above: a POST-resolve call re-synthesises the node from its
# projected fields and silently resets an identity resolve already stamped, and the
# immunity rule makes the reset permanent. Rebuild with a record UPDATE
# (`Constraint { c | constraintArgs = … }`, `DImpl { d | methods = … }`).
#
# Deliberately a SEPARATE list from `declun_allowed` rather than four more names in
# its alternation: an `impl` is not a DECLARATION of the interface it names, so
# `DImpl` mints no decl-layer carrier. Merging the two lists is how that distinction
# gets lost.
# ⚠️ `compiler/types/route_key.mdk` IS ON THIS LIST FOR ITS DOCTEST FIXTURES ALONE,
# and it has been RED SINCE `B-2.2-a` LANDED THAT FILE (2026-08-13) — this ratchet
# is a `git grep` over tracked and untracked files, not over an import closure, so the module was
# never invisible to it; `a` simply ran no gate beyond build/check-self/snapshot and
# nobody looked. Recorded rather than quietly fixed, because "a call-site-free module
# is in no gate" is true of the COMPILER's gates and false of this one.
# WHY IT IS SAFE: `route_key.mdk` mints route WORDS from a `Ty` it only ever READS.
# It constructs no AST node for the pipeline at all — the sole non-comment hit is the
# `constraintUnresolved` IMPORT that feeds `rkTy`'s two `TyConstrained` doctests. So
# there is no post-resolve rebuild here to reset an acquired identity, which is the
# hazard this ratchet exists to catch.
# 🚨 THAT REASONING IS ABOUT THE LINE, NOT THE FILE, AND THE FILE-LEVEL VERSION OF IT
# EXPIRED IN THE SPRINT THAT WROTE IT. `route_key.mdk` was inert when `B-2.2-a`
# landed it; `B-2.2-b1`/`-e` then put it in `typecheck.mdk`'s live import closure, so
# a whole-file exemption now covers a module the pipeline calls. Pinned to that one
# line by the companion check `rk_occun_allowed` (below the `tc_originun` one), the
# same way `typecheck.mdk`'s filename entry is.
# ir/dce_test.mdk also constructs a fresh synthetic impl to test method roots.
occun_allowed="compiler/frontend/ast.mdk
compiler/frontend/desugar.mdk
compiler/frontend/parser.mdk
compiler/ir/dce_test.mdk
compiler/types/route_key.mdk"
occun_actual=$(ratchet_producer_files 'constraintUnresolved|requireUnresolved|superUnresolved|dImplUnresolved')
if [ "$occun_actual" != "$occun_allowed" ]; then
  echo "FAIL: the #1110 interface-occurrence unresolved-producer set changed."
  echo "  allowed (PRE-RESOLVE construction only):"
  printf '    %s\n' $occun_allowed
  echo "  actual:"
  printf '    %s\n' $occun_actual
  echo "  A post-resolve call to one of these RESETS an acquired interface-occurrence"
  echo "  identity, and the immunity rule makes that permanent. Rebuild with a record"
  echo "  UPDATE (\`Constraint { c | constraintArgs = … }\`) instead. If the new site"
  echo "  really is pre-resolve, add it to the list above and say why in the PR."
  exit 1
fi
echo "  ok: $(printf '%s\n' "$occun_actual" | grep -c .) occurrence-layer producer file(s)"

originun_actual=$(ratchet_producer_files 'OriginUnresolved')
if [ "$originun_actual" != "$originun_allowed" ]; then
  echo "FAIL: the #1110 \`OriginUnresolved\` constructor site set changed."
  echo "  allowed (definition + resolve's own stamper):"
  printf '    %s\n' $originun_allowed
  echo "  actual:"
  printf '    %s\n' $originun_actual
  echo "  A direct \`TyCon { …, tyConOrigin = OriginUnresolved }\` literal bypasses the"
  echo "  \`tyConUnresolved\` helper and its ratchet above. Build pre-resolve nodes with"
  echo "  \`tyConUnresolved\`, language-provided heads with \`tyConBuiltin\`, and preserve"
  echo "  the node you are rebuilding rather than re-synthesising it from its name."
  exit 1
fi
echo "  ok: $(printf '%s\n' "$originun_actual" | grep -c .) OriginUnresolved constructor site(s)"

# The sibling test mints no unresolved sentinel and observes none.
tctest_originun_actual=$(grep -w 'OriginUnresolved' "$ROOT/compiler/types/typecheck_test.mdk" \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | LC_ALL=C sort)
if [ -n "$tctest_originun_actual" ]; then
  echo "FAIL: compiler/types/typecheck_test.mdk names OriginUnresolved; no sentinel mint."
  printf '%s\n' "$tctest_originun_actual" | sed 's/^/    /'
  exit 1
fi
echo "  ok: typecheck_test.mdk names no OriginUnresolved"

# The extracted scope service has its own total default-origin observer.
scopetest_originun_allowed='OriginUnresolved =>'
scopetest_originun_actual=$(grep -w 'OriginUnresolved' "$ROOT/compiler/types/scopes_test.mdk" \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | LC_ALL=C sort)
if [ "$scopetest_originun_actual" != "$scopetest_originun_allowed" ]; then
  echo "FAIL: the OriginUnresolved lines of compiler/types/scopes_test.mdk changed."
  echo "  Only the default-origin observer's pattern is allowed; no sentinel mint."
  printf '%s\n' "$scopetest_originun_actual" | sed 's/^/    /'
  exit 1
fi
echo "  ok: scopes_test.mdk only observes OriginUnresolved"

# Planner ambiguity and synthetic-fixture stamping only inspect the sentinel.
# Pin their exact pattern lines so their file entries permit no new mint.
check_origin_observers() {
  originobs_actual=$(grep -w 'OriginUnresolved' "$ROOT/$1" \
    | sed 's/^[[:space:]]*//' | grep -vE '^--' | LC_ALL=C sort)
  if [ "$originobs_actual" != "$2" ]; then
    echo "FAIL: the OriginUnresolved observer lines of $1 changed."
    printf '%s\n' "$originobs_actual" | sed 's/^/    /'
    return 1
  fi
  echo "  ok: $1 only observes OriginUnresolved"
}
check_origin_observers compiler/tools/prop_plan.mdk \
  'hasAmbiguousUnresolved (TypeKey _n OriginUnresolved) defs = listLength defs > 1' || exit 1
check_origin_observers compiler/tools/prop_runner_test.mdk \
  'stampBuiltinTy (ty@(TyCon { tyConName, tyConOrigin = OriginUnresolved })) =' || exit 1
check_origin_observers compiler/tools/native_props_test.mdk \
  'stampDeclOwner (decl@(DData { dataOrigin = OriginUnresolved })) =
stampDeclOwner (decl@(DNewtype { newtypeOrigin = OriginUnresolved })) =
stampTy names (ty@(TyCon { tyConName, tyConOrigin = OriginUnresolved })) =' || exit 1

# These sites observe origins or restore their explicit serialized value.
check_origin_observers compiler/ir/core_ir_sexp.mdk \
  'OriginUnresolved => "unresolved"' || exit 1
# `core_ir_sexp_parse.mdk` also rebuilds the two pattern nodes it reads from IR text,
# whose sexp prints no constructor origin.
check_origin_observers compiler/ir/core_ir_sexp_parse.mdk \
  'PCon (toStr name) OriginUnresolved (map toPat args)
PRec (toStr name) OriginUnresolved (map toRecPatField fields) (toBool rest)
SAtom "unresolved" => OriginUnresolved' || exit 1
check_origin_observers compiler/tools/check_policy.mdk \
  'frozenOrigin OriginUnresolved = "unresolved"' || exit 1
check_origin_observers compiler/types/capability_manifest.mdk \
  'OriginUnresolved => "unresolved:"' || exit 1

# The LINE-GRAINED half of the tc_mono.mdk entry above (see its comment). The
# filename allow-list cannot tell the `Mono` layer from the `Ty` layer inside one
# 20k-line file; this pins the exact lines, so a `Ty`-layer
# `TyCon { …, tyConOrigin = OriginUnresolved }` literal added to typecheck.mdk or a
# tc_*.mdk fails here even though the file is allow-listed.
# ⚠️ ONE OF THE TWO LINES IS AN ELIMINATOR ARM, NOT A CONSTRUCTION.
# `originPhrase OriginUnresolved = …` (#1111 A-2.10) renders an origin into the
# user-facing text of the same-spelling type-mismatch hint. It CONSTRUCTS nothing —
# `OriginUnresolved` is on its LEFT-hand side — and it exists to keep `originPhrase`
# TOTAL over the three inhabitants rather than closing it with a wildcard, which is
# the shape `stampTyHead`'s own comment argues for ("a fourth inhabitant should be
# MADE TO SHOW UP here"). The arm is unreachable from its only caller (a conflict
# requires two PRESENT identities, so `firstIdConflict` never hands it an absent
# one); it is answered rather than omitted so that a future caller with a laxer
# precondition gets prose instead of a non-exhaustive-match warning. Listed here
# rather than the grep widened, per the remedy this ratchet's siblings state.
# ⚠️ #1446 (P1) ADDED SIX LINES, ALL AT THE INTERFACE-OCCURRENCE LAYER AND NONE AT
# THE `Ty` LAYER — which is the distinction this pin exists to make, so they are
# listed rather than the grep widened.
#   * `ifaceRefBare` — the ONE mint for an interface occurrence whose identity is not
#     recoverable at the site (`funConstraintIfacesRef` / `schemeObligationsRef`, both
#     inside #1425's seam). Its two callers are the residual worklist; `grep -n
#     ifaceRefBare compiler/types/tc_solve.mdk` is the drain check.
#   * `oblIfaceKeys`' `OriginUnresolved => [TkBare NsIface …]` arm — an ELIMINATOR,
#     `OriginUnresolved` is on the LEFT. It constructs nothing.
#   * `emptyBuiltinClasses`' four fields — the §8 I7 built-in-class table before any
#     prelude has been seen. `OriginUnresolved` is the honest answer there (a
#     prelude-free program declares none of the four and implements none of them), and
#     it is the value a `Ty`-layer sentinel would be WRONG to have: nothing stamps this
#     table, so there is no immunity rule to make a first write permanent.
# ⚠️ U1b (#1482) ADDED ONE LINE, `ifaceRefNone`, AND IT IS A DIFFERENT FACT FROM
# `ifaceRefBare` — which is the whole reason it is a second name rather than a call.
# The slot-parallel interface channels (`funConstraintIfacesRef` and the `CSlot`
# lists derived from it) have always used the EMPTY SPELLING `""` to mean "this dict
# slot has no recoverable interface at all"; every reader tests `irName == ""` and
# SKIPS the slot. `ifaceRefBare` means the opposite kind of thing — a real interface
# whose IDENTITY is not recoverable here — and its call sites are the residual
# worklist `grep -n ifaceRefBare` drains. Routing the empty sentinel through it would
# put a permanent non-drainable hit on that worklist and make the drain check lie.
# It is at the interface-occurrence layer, not the `Ty` layer, so the same reasoning
# as the six #1446 lines applies: listed here rather than the grep widened. It mints
# no identity a `stampTyHead` immunity rule could make permanent — the value is never
# compared for identity, only for `irName == ""`.
# ⚠️ #1519 (ARCH A-3.3) ADDED TWO LINES, BOTH ELIMINATOR ARMS, SAME SHAPE AS
# `originPhrase`'s ABOVE. `ceRowOriginTag`/`ceSuperOrigin` (`CE`'s test-only
# projections of `IfaceRef.irOrigin`/`Super.superOrigin`) enumerate all three
# `TyConOrigin` inhabitants rather than closing the match with a wildcard — a
# wildcard would still be TOTAL (an earlier revision of that code argued
# exactly that and was corrected in review), but totality is not what this
# ratchet's convention protects: DISCOVERABILITY of a fourth inhabitant is,
# per `originPhrase`'s own comment ("MADE TO SHOW UP"). Neither arm
# CONSTRUCTS — `OriginUnresolved`/`OriginBuiltin` are on the LEFT in both — and
# neither is reachable on any `CeRow`/`Super` this unit's fixtures build (every
# fixture stamps `OriginModule _`); they exist only so the match stays total
# AND discoverable, exactly as `originPhrase`'s arm does. Listed here rather
# than the grep widened, per the remedy this ratchet's other entries state.
# ⚠️ ARCH B-2.1-a3 (Stage B sprint) ADDED ONE LINE, AND IT IS THE FIRST ENTRY ON THIS
# LIST THAT *CONSTRUCTS* — stated plainly because that is a stronger claim than every
# entry above it. `implOrigin = OriginUnresolved,` is inside `ieLooseImplIn`, a
# TEST FIXTURE in `compiler/types/tc_env_test.mdk` (grep `ieLooseImplIn`), not a production
# mint: the #1519 entries above have `OriginUnresolved` on the LEFT of an eliminator
# arm, whereas this one puts it on the right.
#
# Why the fixture needs it, and why widening the grep would be wrong: the fixture's
# whole purpose is to exercise the IDENTITY-LESS case. `oblIfaceKeys` mints ONE key
# (the bare leg) for an identity-less interface where every identity-bearing sibling
# gets two, and `ieByHead`'s partition is keyed on the receiver HEAD with no interface
# component — so the fixture proves a head-keyed index files `impl Loose Blob` beside
# its siblings REGARDLESS of that asymmetry. That is the property distinguishing
# `ieByHead` from `ieConcrete`/`ieHeadless`, which remain asymmetric (see the F1
# investigation, `.claude/sprint-b/DECISIONS.md` RUN-B-027/RUN-B-030: the asymmetry is
# DORMANT, not absent — it re-opens for anything that compares `TabKey`s for equality
# or renders one). Deleting the fixture would delete the only in-tree proof of that.
# Listed here rather than the grep widened, per the remedy this ratchet's other
# entries state — a widened grep would stop reporting a FOURTH inhabitant, which is
# the discoverability this ratchet exists to protect.
# ⚠️ B-2.2-b1 ADDED ONE LINE, AND IT IS THE SECOND ENTRY THAT *CONSTRUCTS* —
# `implKeyTc iface tys = implRouteKeyWord OriginUnresolved iface tys None`. It is a
# `Ty`-layer literal in the sense the failure message warns about, so it needs the
# justification stated here rather than a widened grep:
#   * `implKeyTc` no longer mints a ROUTE. After `b1` its ONLY callers are
#     `keyEntryOf`/`keyEntryOfRow`, which write `KeyEntry`'s 4th field — a field with
#     NO READER (measured: stamping a literal `"__DEAD__"` at both sites builds,
#     passes `make check-self`, and passes all three dict-semantics gates).
#     The live route words are minted from the winning ROW's own `irOrigin` at
#     `keyForSite`/`keyForSiteByIface`, which is what carries identity.
#   * It constructs no NODE. `OriginUnresolved` here is an ARGUMENT to a word mint
#     that renders it as "no module prefix"; nothing is stamped, so there is no
#     immunity rule for it to make permanent — the same reasoning `ifaceRefBare`'s
#     entry above carries, one layer further out.
# If `KeyEntry`'s key field ever acquires a reader, this line stops being justified
# and the word must come from the row like the other two.
# #2549 nominal-given classification: these two tuple patterns ELIMINATE an
# unresolved request/given origin, keeping the answer explicitly legacy. They
# mint no identity and must not license unresolved semantic given evidence.
# `sameIfaceOrUnresolved`'s two arms are the same elimination on the tyvar-keyed
# rung (#3527): with an unresolved side the interfaces can only be compared by
# spelling; with both resolved the comparison is `sameIfaceDecl`.
# `cellHeadKey`'s arm eliminates the origin of a `data`/`newtype` head to a lookup
# key (`cellTypeHeads`); it constructs no node, and keeping the match exhaustive
# is why it names the constructor rather than ending in a wildcard.
# `tc_test_support.mdk` binds `noCtorOrigin = OriginUnresolved` once and the `tc_*_test.mdk`
# files that build the constructor-origin nodes as inputs import that name, so their
# pattern and record fixtures add one line here rather than one per fixture.
# `interfaceId` (`tc_dispatch_evidence.mdk`) eliminates an interface's origin to the
# module name an explanation shows; without a module the name is left out.
tc_originun_allowed="(OriginUnresolved, _) => a.irName == b.irName
(OriginUnresolved, _) => givenAnswerResidual g
(_, OriginUnresolved) => a.irName == b.irName
(_, OriginUnresolved) => givenAnswerResidual g
OriginBuiltin | OriginUnresolved => None,
OriginUnresolved => \"<unresolved>\"
OriginUnresolved => [TkBare NsIface ir.irName]
bcEq = OriginUnresolved,
bcNum = OriginUnresolved,
bcOrd = OriginUnresolved,
bcSemigroup = OriginUnresolved,
ceSuperOrigin (Super { superOrigin = OriginUnresolved, ... }) = \"<unresolved>\"
cellHeadKey n OriginUnresolved = \"unresolved|\\{n}\"
ifaceRefBare n = IfaceRef { irName = n, irOrigin = OriginUnresolved }
ifaceRefNone = IfaceRef { irName = \"\", irOrigin = OriginUnresolved }
implKeyTc iface tys = implRouteKeyWord OriginUnresolved iface tys None
implOrigin = OriginUnresolved,
noCtorOrigin = OriginUnresolved
originPhrase OriginUnresolved = \"an unknown module\"
tconUnresolved n = TCon n OriginUnresolved"
tc_originun_actual=$(grep -hw 'OriginUnresolved' "$ROOT/compiler/types/typecheck.mdk" "$ROOT"/compiler/types/tc_*.mdk \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | LC_ALL=C sort)
if [ "$tc_originun_actual" != "$tc_originun_allowed" ]; then
  echo "FAIL: the OriginUnresolved lines of compiler/types/typecheck.mdk and tc_*.mdk changed."
  echo "  allowed (the Mono-layer mint, the eliminator arms, and nothing else):"
  printf '%s\n' "$tc_originun_allowed" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$tc_originun_actual" | sed 's/^/    /'
  echo "  The typecheck family's \`originun_allowed\` entries cover the lines above and no"
  echo "  others."
  echo "  A \`Ty\`-layer literal here bypasses \`tyConUnresolved\` and its ratchet; a"
  echo "  NEW Mono-layer sentinel site needs the same justification the two existing"
  echo "  callers carry at the call. Route it, or add the line here and say why."
  exit 1
fi
echo "  ok: the OriginUnresolved lines of typecheck.mdk and tc_*.mdk are the pinned set, no Ty-layer literal"

# ── The LINE-GRAINED half of the two `compiler/types/route_key.mdk` entries ──
# 🚨 WHY THIS EXISTS, stated plainly because the justification it replaces EXPIRED
# AS IT WAS WRITTEN. Both filename entries (`originun_allowed` and `occun_allowed`)
# were added with the reasoning "route_key.mdk is inert — it has no call sites, so
# a filename exemption over the whole file exempts nothing that runs." THE SAME
# SPRINT MOVED THAT MODULE INTO THE IMPORT CLOSURE (`B-2.2-a` minted it,
# `B-2.2-b1`/`-e` wired `implRouteKeyWord`/`routeWordFor` into `typecheck.mdk`'s
# live route path), so by the time the entries landed the premise was already
# false: a filename entry now exempts a module the pipeline actually calls.
# Derive rather than trust this paragraph:
#   grep -rn 'route_key' compiler/types/typecheck.mdk | head
#
# THE REMEDY IS THE ONE `typecheck.mdk` ALREADY USES ABOVE, and it is chosen over
# deleting the filename entries because the two producer ratchets compare EXACT
# SETS of filenames — there is no way to say "this file, these lines" in the list
# itself, so line-graining has to be a companion check. `typecheck.mdk` had one and
# this file did not; that asymmetry is the whole defect. A new `OriginUnresolved`
# or interface-occurrence mint added to route_key.mdk now FAILS here even though
# the filename stays allow-listed.
#
# WHAT THE PINNED LINES ARE, and why each is safe:
#   * three `TyCon { …, tyConOrigin = OriginUnresolved }` literals — the DOCTEST
#     FIXTURES `rkTyInt`/`rkTyBool`/`rkTyList`. They are built to be exactly the node
#     a LOADER-LESS driver hands the mint, because the doctests' job is to pin that
#     the absent-origin arm still spells the bare interface name. Nothing stamps
#     them and nothing in the pipeline consumes them, so there is no immunity rule
#     for them to make permanent.
#   * one `constraintUnresolved,` — an IMPORT, not a construction, feeding `rkTy`'s
#     two `TyConstrained` doctests.
# ⚠️ The doctest COMMENT lines that mention `OriginUnresolved` (there are many —
# `implRouteKeyWord OriginUnresolved "Show" …`) are excluded by the same `^--`
# filter the sibling checks use, so this pin does not fight the doctests it protects.
echo "checking route_key.mdk unresolved-sentinel lines ..."
rk_originun_allowed="TyCon { tyConName = \"Bool\", tyConLoc = None, tyConOrigin = OriginUnresolved }
TyCon { tyConName = \"Int\", tyConLoc = None, tyConOrigin = OriginUnresolved }
TyCon { tyConName = \"List\", tyConLoc = None, tyConOrigin = OriginUnresolved }"
rk_originun_actual=$(grep -w 'OriginUnresolved' "$ROOT/compiler/types/route_key.mdk" \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | LC_ALL=C sort)
if [ "$rk_originun_actual" != "$rk_originun_allowed" ]; then
  echo "FAIL: the OriginUnresolved lines of compiler/types/route_key.mdk changed."
  echo "  allowed (the three rkTy* doctest fixtures, and nothing else):"
  printf '%s\n' "$rk_originun_allowed" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$rk_originun_actual" | sed 's/^/    /'
  echo "  route_key.mdk is on \`originun_allowed\` for its DOCTEST FIXTURES ONLY, and"
  echo "  that module is now IN the live import closure -- the 'it is inert' reasoning"
  echo "  the filename entry was granted under no longer holds. A new sentinel site"
  echo "  here needs its own justification: add the line above and say why in the PR,"
  echo "  or build the node with \`tyConUnresolved\` / \`tyConBuiltin\` instead."
  exit 1
fi
echo "  ok: 3 doctest-fixture OriginUnresolved lines in route_key.mdk, no live mint"

rk_occun_allowed="constraintUnresolved,"
rk_occun_actual=$(grep -wE 'constraintUnresolved|requireUnresolved|superUnresolved|dImplUnresolved' \
    "$ROOT/compiler/types/route_key.mdk" \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | LC_ALL=C sort)
if [ "$rk_occun_actual" != "$rk_occun_allowed" ]; then
  echo "FAIL: the interface-occurrence unresolved lines of compiler/types/route_key.mdk changed."
  echo "  allowed (the import that feeds the TyConstrained doctests, and nothing else):"
  printf '%s\n' "$rk_occun_allowed" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$rk_occun_actual" | sed 's/^/    /'
  echo "  route_key.mdk is on \`occun_allowed\` for that ONE import, and the module is"
  echo "  now IN the live import closure. A post-resolve rebuild here would reset an"
  echo "  acquired interface-occurrence identity permanently. Rebuild with a record"
  echo "  UPDATE (\`Constraint { c | constraintArgs = … }\`) instead."
  exit 1
fi
echo "  ok: 1 doctest-feeding occurrence-layer import in route_key.mdk, no live mint"

# ── #1110 unit D: the `Mono.TCon` MINT SET ──────────────────────────────────
# `Mono.TCon` (compiler/types/typecheck.mdk) carries a `TyConOrigin` — the GOAL side
# of a dispatch key, the peer of the impl side's `headTyconTy`. Unlike the `Ty` layer
# it has NO stamping pass, so there is no `stampTyHead`-style first-write filter for
# its correctness to rest on: identity must be right AT CONSTRUCTION.
#
# "Every construction site is individually right" is a materially weaker property
# than a single filter, so the source does not rely on it. Every application of the
# constructor is funnelled through FOUR one-line mints, each named for the identity
# class it claims, and this ratchet pins that there are no others. What the pin buys
# is that a reviewer grades four lines plus the choice of helper at each call, rather
# than re-deriving what a bare third argument meant at ~90 sites.
#
# HOW IT TELLS A CONSTRUCTION FROM A PATTERN: a pattern that does not need the origin
# leaves its slot `_`, and an occurrence of `TCon` whose origin slot is anything else
# is a construction OR a pattern that binds the origin. ⚠️ The second half of that
# disjunction used to read "nothing reads the origin field yet, so every PATTERN
# leaves its slot `_`" — that stopped being true at #1111 A-2.2 (`headTyconMono`) and
# is thoroughly false since A-2.10, which made SIX comparisons read it. The filter is
# unchanged and still correct; only its rationale was overstated. The allowlist below
# is therefore the audit: four mints plus every origin-binding pattern, each listed.
# ⚠️ Do NOT write the pattern COUNT into this prose. The list is the count, and the
# label the gate prints derives it — an encoded number here is exactly the kind of
# fact that was already falsified once by the next unit to touch this file.
#
# 🚨 IT FILTERS PER OCCURRENCE, NOT PER LINE, AND THE DIFFERENCE IS A PROVEN HOLE.
# The first cut of this ratchet dropped any LINE matching the pattern shape, so a line
# carrying BOTH a pattern and a construction vanished whole. Measured against the head
# blob at the time:
#   baseline                                        -> 5 lines (decl + 4 mints)
#   + `rogue (TCon a _) = TCon a OriginBuiltin`      -> 5 lines, IDENTICAL: invisible
#   + `rogue2 x = TCon x OriginBuiltin` (own line)   -> 6 lines, caught
# 35 lines in the file already match the pattern shape and could host one — including
# `unifyN (ta@(TCon a _)) (tb@(TCon b _))` and `cohGoR _ (TCon a _) (TCon b _)`, i.e.
# exactly where the next unit edits. So patterns are ERASED IN PLACE (`sed …//g`) and
# whatever `TCon` survives is reported. ⚠️ A reported line therefore shows GAPS where
# a pattern stood — probe B below reports `rogueA () = TCon a OriginBuiltin` — and
# that is the erasure, not a corrupted source line.
#
# The trailing-comment strip in front of it closes the false positive that WAS this
# ratchet's masking path: a side comment mentioning `TCon` survives the `^--` filter,
# fails the gate, and cannot sensibly be "added to the list of mints" — so the only
# available response would have been the one thing the remedy below forbids.
#
# 🔬 POSITIVE CONTROL — append each to compiler/types/typecheck.mdk, rerun this gate,
# restore. Re-run ALL FOUR if you touch the filter; a green here means nothing unless
# B and C both fail and D does not.
#   A  (unmodified)                                  -> ok, 4 mints
#   B  rogueA (TCon a _) = TCon a OriginBuiltin      -> FAIL   (construction sharing a
#                                                       line with a pattern: the hole)
#   C  rogueB x = TCon x OriginBuiltin               -> FAIL   (own line)
#   D  rogueC : Int -> Int  -- a note about TCon     -> ok     (side comment, not a
#                                                       construction: no false positive)
#
# 🚨 REMEDY WHEN THIS FIRES: add the offending LINE to `mono_tcon_allowed` and justify
# it in the PR — never widen the regex. Widening is the masking path: the filter's
# only discriminator is the `_` in the origin slot, so relaxing it re-admits exactly
# the sites this exists to enumerate. A pattern that legitimately BINDS the origin is
# the expected first false positive; list it, and the list stays the audit.
echo "checking #1110 Mono.TCon mint set ..."
# ⚠️ ONLY FOUR OF THE LINES BELOW ARE MINTS. The declaration line and the
# origin-BINDING PATTERNS are listed here too, because the filter's discriminator is
# the `_` in the origin slot and a pattern that binds the origin cannot be erased by
# it. That is exactly the false positive the remedy predicts — "a pattern that
# legitimately BINDS the origin is the expected first false positive; list it, and
# the list stays the audit" — so they are listed rather than the filter widened.
# NONE OF THEM CONSTRUCTS A `TCon` — that is the property, and it is checked by the
# exact-set comparison, not by counting.
#
# ⚠️ THIS LINE SAID "NONE of the seven" AND THEN ENUMERATED EIGHT FUNCTIONS, two
# lines below the sentence forbidding exactly that. Do not replace it with a
# corrected number: the enumeration below is the set, and the gate's own label
# derives the arithmetic from the allowlist (`$mono_tcon_pats origin-binding
# pattern(s)`) — run the gate if you want a count.
#
#   `TCon n o => Some (headKeyOfCon o n)`  — `headTyconMono`, #1111 A-2.2: the first
#     site in the file to READ an origin, projecting the head into a `HeadKey`.
#   the SIX COMPARISONS — #1111 A-2.10: the "are these the same type?" tests, all
#     routed through `sameTyConHead` (`compiler/frontend/ast.mdk`), which owns the
#     absent-origin rule. In source order: `unifyN`, `cohGoR`, `cohStep` (two
#     lines: the general-side match and its `TCon`/`TCon` inner arm), `cohEqR`,
#     `matchStep`, `monoSameGiven` (two lines, same reason as `cohStep`).
#   `matchEqR` — checks the full type of repeated impl-head bindings, while
#     keeping the same origin-sensitive constructor identity rule.
#   `(TCon n1 o1, TCon n2 o2) =>`  — `tconIdConflict` (read by `firstIdConflict` and `headIdConflict`), #1111 A-2.10: the DIAGNOSTIC
#     side of the same rule. It finds the head whose two identities conflict so the
#     otherwise-unreadable `Type mismatch: T vs T` can name the two modules. It is a
#     READER, not a decider — nothing about acceptance goes through it.
#   `TCon "Async" (OriginModule "async") => True`  — `mainIsAsyncNow`
#     (`compiler/types/entry_outcome.mdk`, async runtime
#     review fix, #500): the `main : Async` driver rewrite must fire only for the
#     stdlib `async` module's type, so this READS the origin against a literal —
#     the bare-name match it replaced rewrote a user type named `Async` too.
#   `(Some (TCon x ox), Some (TCon y oy)) => not (sameTyConHead x ox y oy)`  —
#     `spineHeadsClash` (`compiler/types/tc_mono.mdk`): whether two spines are headed
#     by different constructors, asked through `sameTyConHead` as `unifyN` asks it of
#     two bare heads. It words a mismatch that `unify` has already refused (the whole
#     types, not an argument pair) and decides nothing about acceptance.
#   `TCon "Expectation" (OriginModule "test") => True`  — `isTestExpectation`
#     (`compiler/types/tc_infer.mdk`): a discarded value of the stdlib `test`
#     module's type is answered with `expectAll`. It READS the origin against a
#     literal, as `mainIsAsyncNow` does, so a program's own `Expectation` keeps the
#     general help; it only chooses the wording of an error already raised.
#   `TCon "Option" o => isPreludeOrUnstamped o && ppMono x == ppMono plain`  —
#     `isOptionOf` (`compiler/types/tc_diag_text.mdk`): whether one side of a refused
#     mismatch is the prelude's `Option` of the other. A READER of the origin that
#     words a hint; it decides nothing about acceptance.
#
# 🚨 THIS LIST IS THE ONLY PLACE THE COMPARISON SET IS ENUMERATED MECHANICALLY.
# ANY further comparison added without listing it here FAILS this gate, which is the
# point: the set is what a reviewer has to grade, and `AGENTS.md`'s wildcard-arm
# hazard says to audit it as a SET rather than one member.  (This sentence said "a
# seventh" while the list already held more than that — an ordinal is a count.)
mono_tcon_allowed="| TCon String TyConOrigin
TCon n o => Some (headKeyOfCon o n)
(TCon n1 o1, TCon n2 o2) =>
TCon \"Async\" (OriginModule \"async\") => True
TCon \"Expectation\" (OriginModule \"test\") => True
TCon \"Option\" o => isPreludeOrUnstamped o && ppMono x == ppMono plain
(Some (TCon x ox), Some (TCon y oy)) => not (sameTyConHead x ox y oy)
unifyN dyn (ta@(TCon a oa)) (tb@(TCon b ob)) =
cohGoR _ (TCon a oa) (TCon b ob) = sameTyConHead a oa b ob
TCon a oa => match s
TCon b ob => if sameTyConHead a oa b ob then MOk else MFail
cohEqR (TCon a oa) (TCon b ob) = sameTyConHead a oa b ob
matchEqR _ (TCon a oa) (TCon b ob) = sameTyConHead a oa b ob
TCon n2 o2 => if sameTyConHead n o n2 o2 then MOk else MFail
TCon x ox => match peelQual b
TCon y oy => sameTyConHead x ox y oy
tconBuiltin n = TCon n OriginBuiltin
tconFrom o n = TCon n o
tconTupleHead n = TCon (tupleHeadTagTc n) OriginBuiltin
tconUnresolved n = TCon n OriginUnresolved"
# #2586: `Mono` and its renderers live in compiler/types/repr.mdk since the first
# extraction; the declaration line is there, the mints stay in typecheck, and
# `mainIsAsyncNow` reads its origin in entry_outcome.mdk. One set over all three
# files, so every `TCon` mint or origin-binding pattern is graded.
mono_tcon_actual=$(cat "$ROOT/compiler/types/typecheck.mdk" "$ROOT"/compiler/types/tc_*.mdk "$ROOT/compiler/types/repr.mdk" "$ROOT/compiler/types/entry_outcome.mdk" \
  | grep -wE 'TCon' \
  | sed 's/^[[:space:]]*//' \
  | grep -vE '^--' \
  | sed -E 's/[[:space:]]--[[:space:]].*$//' \
  | sed -E 's/TCon (_|[A-Za-z0-9_]+|"[A-Za-z0-9_]+") _//g' \
  | grep -wE 'TCon' \
  | LC_ALL=C sort)
mono_tcon_expected=$(printf '%s\n' "$mono_tcon_allowed" | LC_ALL=C sort)
if [ "$mono_tcon_actual" != "$mono_tcon_expected" ]; then
  echo "FAIL: the #1110 \`Mono.TCon\` construction set changed."
  echo "  allowed (the declaration + the four mints):"
  printf '%s\n' "$mono_tcon_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$mono_tcon_actual" | sed 's/^/    /'
  echo "  A \`TCon\` built outside \`tconBuiltin\` / \`tconTupleHead\` / \`tconFrom\` /"
  echo "  \`tconUnresolved\` decides a module identity at a site nobody reviewed as"
  echo "  deciding one. Route it through the mint whose NAME states the class:"
  echo "    tconBuiltin     a head the LANGUAGE provides (§8 I6.2(a))"
  echo "    tconTupleHead   the builtin \`__tupleN__\` head"
  echo "    tconFrom        an identity ACQUIRED from a Ty.TyCon or a decl carrier"
  echo "    tconUnresolved  no identity source exists at this site -- say why"
  echo "  Do NOT widen the pattern-vs-construction filter above; add the line here."
  exit 1
fi
# ⚠️ DERIVED, not a hardcoded subtraction.  This label read `- 2` (declaration +
# one bound pattern) and would have been wrong the moment A-2.10 listed six more —
# the same "encoded fact with no derivation" `AGENTS.md` warns about, inside the
# gate that exists to keep a set honest.  The four mints are exactly the allowlist
# rows that CONSTRUCT (` = TCon `); everything else in it is the declaration or a
# pattern.  What actually prevents a silent absorption is still the exact-set
# comparison above, not this arithmetic.
mono_tcon_mints=$(printf '%s\n' "$mono_tcon_expected" | grep -c ' = TCon ')
mono_tcon_pats=$(($(printf '%s\n' "$mono_tcon_expected" | grep -c .) - mono_tcon_mints - 1))
echo "  ok: $mono_tcon_mints Mono.TCon mint(s) + $mono_tcon_pats origin-binding pattern(s), no other construction site"

# The names `tconBuiltin` claims as language-provided must be exactly that, and the
# authority is resolve's own `primitiveTypes` rather than a second hand-kept list here.
#
# ⚠️ WHAT THIS CHECK ACTUALLY BUYS, stated because the first cut claimed something
# stronger and false ("one list read by both layers, so they cannot disagree"). The `Ty`
# layer does NOT answer *from* `primitiveTypes`: the scope's answer (the prelude rung of
# the module's scope, compiler/frontend/name_scope.mdk) gives builtin heads the LOWEST
# rung, under prelude, imports and the module's own declarations. What closes the gap is
# a different fact -- `primitiveTypes` is ALSO the duplicate-type seed
# (`duplicateErrors`'s `typeSeed = primitiveTypes ++ …`, unconditional), so no module
# can declare a TYPE of one of these names and the higher layers are empty at those
# keys. Measured: `data List a = …` -> `Duplicate type: List`.
#
# ⚠️ Only the TYPE namespace: `primitiveTypes` does not seed `ifaceSeed`, so
# `interface Int a where …` is accepted (measured, exit 0). It cannot collide here
# because an interface occurrence asks the scope in the interface namespace while the
# builtin layer answers only the type namespace -- witness
# `test/references_fixtures/iface_ty_collide/`.
#
# 🚨 THEREFORE THIS CHECK IS MEMBERSHIP, NOT AGREEMENT, AND CANNOT SEE THE DAY THAT
# CHANGES. If duplicate-type rejection is ever relaxed -- resolve's own comment
# contemplates "a future prelude `data List`" -- an occurrence would carry
# `OriginModule "core"` while `tconBuiltin "List"` still hands out `OriginBuiltin`,
# and this gate would stay GREEN. Whoever relaxes it owes both sites.
prim_block=$(sed -n '/^primitiveTypes : List String$/,/^$/p' "$ROOT/compiler/frontend/resolve.mdk")
prim_names=$(grep -ohE 'tconBuiltin "[A-Za-z0-9_]+"' "$ROOT/compiler/types/typecheck.mdk" "$ROOT"/compiler/types/tc_*.mdk \
             | sed 's/.*"\(.*\)"/\1/' | LC_ALL=C sort -u)
# ⚠️ COUNTED, not just checked: an empty `prim_names` would walk zero iterations and
# print the same `ok` line as a full pass -- the "a validator that checked nothing
# reads exactly like one that passed" shape the anti-vacuity guards elsewhere in this
# suite exist for. The four ratchets above all print counts; this one now does too.
prim_n=$(printf '%s\n' "$prim_names" | grep -c .)
if [ "$prim_n" -eq 0 ]; then
  echo "FAIL: no \`tconBuiltin \"<name>\"\` call sites found in typecheck.mdk at all."
  echo "  This check just asserted nothing. Either the mint was renamed (update the"
  echo "  grep) or every builtin head moved to another mint (say which, and why)."
  exit 1
fi
prim_bad=""
for n in $prim_names; do
  case "$prim_block" in
    *"\"$n\""*) ;;
    *) prim_bad="$prim_bad $n" ;;
  esac
done
if [ -n "$prim_bad" ]; then
  echo "FAIL: \`tconBuiltin\` is claiming §8 I6.2(a)'s program-global identity for"
  echo "  head(s) that are NOT in compiler/frontend/resolve.mdk's \`primitiveTypes\`:"
  printf '    %s\n' $prim_bad
  echo "  A name outside that list CAN be declared by a module (it is the same list"
  echo "  duplicate-type rejection seeds from), so the Ty layer would attribute it to"
  echo "  that module while this mint calls it builtin. Use \`tconFrom\` with the"
  echo "  acquired origin, or \`tconUnresolved\` if this site genuinely has none."
  exit 1
fi
echo "  ok: $prim_n distinct tconBuiltin head(s), all in resolve's primitiveTypes"

# ── #1318 B-4 predicate-slot producer-authority ratchet ─────────────────────
# Function, impl-`requires`, method, recursive, and cross-module consumers share
# record-valued carriers. One complete predicate owns one dict slot; argument vectors
# and method quantifier positions are fields of that slot, never parallel authorities.
#
# The impl-`requires` producer is `registerReqSlots`, which builds the slot in the SAME
# op that registers the tyvar ids and stores the WHOLE argument vector on it
# (`psArgs = PSArgsKnown argMonos`, `psBoundIds = ids`). That is #1318's invariant in the
# form it actually takes today: `requires Ix a Char` must reach route selection with
# `Char` intact, not as the pair ("Ix","a") a tyvar-keyed producer would leave behind.
# The single stored given is `GivenEntry` on `GraphRun.gGiven`, written by the one
# writer `pushGiven` and read only through captured-scope `givensForScope`;
# `GivenMatch`/`GivenScope` are
# the soundness half of that consolidation — a vector that is ALL bare tyvars is
# `GMIdWitnessed` and readable only by a rung that supplies a tyvar-id witness, so an
# undifferentiated predicate-only reader cannot answer `Debug e` with `Debug a`.
# `implReqPredicateSlot`/`implReqPick` and the two flat tables they scanned
# (`activeDictPreds`, `implReqPredicateSlots`) are retired below: they were the SAME pair
# in opposite orders, i.e. the split authority this ratchet exists to forbid.
predicate_slot_src="$ROOT/compiler/types/typecheck.mdk"
tc_types_src="$ROOT/compiler/types/tc_types.mdk"
eval_src="$ROOT/compiler/eval/eval.mdk"
tc_env_src="$ROOT/compiler/types/tc_env.mdk"
tc_trace_sink_src="$ROOT/compiler/types/tc_solve_test_support.mdk"
# Absence anchors read every declaration of the former single file: typecheck.mdk plus the tc_*.mdk layer modules.
tc_union_src="$RESULTS/tc_union.mdk"
cat "$predicate_slot_src" "$ROOT"/compiler/types/tc_*.mdk > "$tc_union_src"
# The predicate-slot pins read typecheck.mdk, the declaration layer and the solver layer together: rows of the
# former single file that moved to tc_decls or a tc_solve_* module stay pinned by the same text.
predicate_slot_rows_src="$RESULTS/predicate_slot_rows.mdk"
predicate_slot_row_files="$predicate_slot_src $ROOT/compiler/types/tc_decls.mdk $ROOT/compiler/types/tc_solve_givens.mdk $ROOT/compiler/types/tc_solve_entail.mdk $ROOT/compiler/types/tc_solve.mdk $ROOT/compiler/types/tc_solve_check.mdk $ROOT/compiler/types/tc_shadow.mdk $ROOT/compiler/types/tc_grants.mdk $ROOT/compiler/types/tc_effects.mdk $ROOT/compiler/types/tc_occurrence.mdk $ROOT/compiler/types/tc_mark.mdk $ROOT/compiler/types/tc_groups.mdk $ROOT/compiler/types/tc_pat.mdk $ROOT/compiler/types/tc_infer_records.mdk $ROOT/compiler/types/tc_infer.mdk $ROOT/compiler/types/tc_elab.mdk $ROOT/compiler/types/tc_global.mdk $ROOT/compiler/types/tc_stamp.mdk $ROOT/compiler/types/tc_module.mdk"
cat $predicate_slot_row_files > "$predicate_slot_rows_src"
# The method-return trace publisher lives in tc_solve_test.mdk; its rows are sliced like the layer's but stay out of the concatenated source above.
predicate_slot_row_files="$predicate_slot_row_files $ROOT/compiler/types/tc_solve_test.mdk"
tc_solve_givens_src="$ROOT/compiler/types/tc_solve_givens.mdk"
tc_solve_entail_src="$ROOT/compiler/types/tc_solve_entail.mdk"
tc_occurrence_src="$ROOT/compiler/types/tc_occurrence.mdk"
# slice_rows START END: the rows from `START :` to `END :` in the module that holds START. When END is
# in another module (the rows between them were split across the layer), the slice ends at the next
# top-level signature after START, so the pin reads START's own row.
slice_rows() {
  for slice_f in $predicate_slot_row_files; do
    slice_s=$(grep -n "^$1 :" "$slice_f" | head -1 | cut -d: -f1)
    [ -n "$slice_s" ] || continue
    slice_e=$(grep -n "^$2 :" "$slice_f" | head -1 | cut -d: -f1)
    if [ -n "$slice_e" ] && [ "$slice_e" -gt "$slice_s" ]; then
      sed -n "${slice_s},${slice_e}p" "$slice_f"
    else
      slice_n=$(awk -v s="$slice_s" 'NR > s && /^[a-z_][A-Za-z0-9_'"'"']* :/ { print NR; exit }' "$slice_f")
      sed -n "${slice_s},${slice_n:-$}p" "$slice_f"
    fi
    return
  done
}
predicate_slot_required='registerReqSlots : ModuleCtx ->
  List (String, Mono) ->
  Int ->
  List Require ->
  Unit
    psArgs = PSArgsKnown argMonos,
    psBoundIds = ids,
setFunConstraintEntry : ModuleCtx -> String -> List PredicateSlot -> Unit
predicateRequestMatchesSlot : PredicateRequest -> PredicateSlot -> Bool
&& sameIfaceDecl request.prIface slot.psIface
monoVecSameGiven requestArgs slotArgs
givensForScope : GraphCtx -> ScopeId -> List GivenEntry
pushGiven gctx gm provenance slot binder =
givenInScope : GivenScope -> GivenEntry -> Bool
registerFunPredGiven : GraphCtx -> PredicateSlot -> EvidenceBinderId -> Unit
activeFunDictPredOf gctx request useScope =
goalRequestOfKind : ModuleCtx -> String -> EntailKind -> Option PredicateRequest
goalPredOf : ModuleCtx -> String -> Mono -> Option PredicateRequest
goalPredOfOp : ModuleCtx -> String -> Option PredicateRequest
activeDictVarOfEncl mctx None m _encl useScope =
map LegacyScalar (activeDictVarOf mctx.mcGraph m useScope)
activeDictVarOfEncl mctx (Some request) m encl useScope =
enclSlotIndex mctx None target encl = elemIndex target (enclSlotIds mctx encl)
enclSlotIndex mctx (Some request) target encl =
implReqDictVarOf mctx.mcGraph (Some request) m useScope
entailAssumVar mctx _ m _encl _ useScope (EKNestedTop iface _ _ rest) =
goalMatchesGiven : GraphCtx -> ScopeId -> IfaceRef -> List Mono -> Bool
mctx.mcCells.funPredicateSlotsRef :=
mctx.mcCells.methodPredicateSlotsRef :=
gctx.crossRun.crossModuleFunPredicateSlotsRef
gctx.crossRun.crossModuleFunPredicateSlotsQualRef
gctx.crossRun.crossModuleMethodPredicateSlotsRef :=
gctx.crossRun.crossModuleMethodPredicateSlotsQualRef
methodDictArityOf : ModuleCtx -> String -> Int
resolveMethodDicts : SiteCtx -> List PendingMethodDict -> Unit
pending.pmdRoutesRef :=
methodPredicateRoute : SiteCtx -> String -> ScopeId -> PredicateSlot -> Route
realizeRecDictApps : SiteCtx -> List RecDictApp -> Unit
recRoute : SiteCtx -> String -> ScopeId -> Mono -> PredicateSlot -> Route'

printf '%s\n' "$predicate_slot_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: #1318 predicate-slot producer authority is missing required source: $required"
    exit 1
  fi
done || exit 1

# A signature the formatter wraps one parameter per line is compared whole, against the
# source with line breaks and runs of blanks collapsed; a first-line prefix would stop
# constraining the signature after its first parameter. Each pin starts with a blank
# so it matches at a line start only.
predicate_slot_src_flat="$(tr '\n' ' ' < "$predicate_slot_rows_src" | tr -s ' ')"
require_signature_flat() {
  if ! printf '%s\n' "$predicate_slot_src_flat" | grep -Fq " $1"; then
    echo "FAIL: typechecker signature is missing or changed: $1"
    exit 1
  fi
}
tc_scope_src_flat="$(tr '\n' ' ' < "$ROOT/compiler/types/tc_scope.mdk" | tr -s ' ')"
require_signature_scope() {
  if ! printf '%s\n' "$tc_scope_src_flat" | grep -Fq " $1"; then
    echo "FAIL: typechecker signature is missing or changed: $1"
    exit 1
  fi
}
require_signature_flat 'registerReqSlots : ModuleCtx -> ScopeId -> SigVars -> List (String, Mono) -> Int -> List Require -> Unit'
require_signature_flat 'recordCallObligations : ModuleCtx -> List CSlot -> List Mono -> List (List Mono) -> Unit'
require_signature_flat 'dedupPredicateSlotEntry : (String, List PredicateSlot) -> (String, List PredicateSlot)'
require_signature_flat 'pushGiven : GraphCtx -> GivenMatch -> GivenProvenance -> PredicateSlot -> EvidenceBinderId -> Unit'
require_signature_flat 'activeDictVarOfEncl : ModuleCtx -> Option PredicateRequest -> Mono -> String -> ScopeId -> Option AssumAnswer'
require_signature_flat 'enclSlotIndex : ModuleCtx -> Option PredicateRequest -> Int -> String -> Option Int'
require_signature_flat 'implReqDictVarOf : GraphCtx -> Option PredicateRequest -> Mono -> ScopeId -> Option AssumAnswer'
require_signature_flat 'firstPredForEnclAt : GraphCtx -> GivenScope -> Int -> PredicateRequest -> ScopeId -> List GivenEntry -> Option AssumAnswer'
require_signature_flat 'registerActiveDictVars : GraphCtx -> ScopeId -> Int -> List PredicateSlot -> Unit'
require_signature_flat 'activeFunDictPredOf : GraphCtx -> PredicateRequest -> ScopeId -> Option AssumAnswer'
require_signature_flat 'anyGivenMatches : GraphCtx -> PredicateRequest -> ScopeId -> List GivenEntry -> Bool'
require_signature_flat 'installMethodPredicateSlots : ModuleCtx -> String -> List MethodPredicateSlot -> Unit'
require_signature_flat 'setMethodPredicateSlotEntry : ModuleCtx -> String -> List MethodPredicateSlot -> Unit'
require_signature_flat 'scopePredicateSlots : List ((String, String), List PredicateSlot) -> OrdMap Unit -> List Decl -> List (String, List PredicateSlot)'
require_signature_flat 'scopeMethodPredicateSlots : List ((String, String), List MethodPredicateSlot) -> OrdMap Unit -> List (String, List MethodPredicateSlot)'
require_signature_flat 'attributeMethodModulePredicateSlots : String -> List Decl -> List (String, List MethodPredicateSlot) -> List ((String, String), List MethodPredicateSlot)'
require_signature_flat 'methodSchemeRows : ModuleCtx -> List (String, List Kind) -> IfaceRef -> List String -> List IfaceMethod -> List MethodSchemeRow'

predicate_slot_types_required='data PredicateSlotArgs = PSArgsUnknown | PSArgsKnown (List Mono)
data PredicateRequest = PredicateRequest {
data PredicateSlot = PredicateSlot {
data MethodPredicateSlot = MethodPredicateSlot {
data PendingMethodDict = PendingMethodDict {
data GivenEntry = GivenEntry {
  geSlot : PredicateSlot,
  geMatch : GivenMatch,
data GivenMatch =
  | GMPredicate
  | GMIdWitnessed
data GivenProvenance =
  | DirectGiven
  | ProjectedGiven EvidenceBinderId (List Int)
gGiven : Ref (OrdMap (List GivenEntry)),
data GivenScope =
  | GSPredicateOnly
  | GSImplRequires
funPredicateSlotsRef : Ref (List (String, List PredicateSlot))
methodPredicateSlotsRef : Ref (List (String, List MethodPredicateSlot))
crossModuleFunPredicateSlotsRef : Ref FunSlotTable
fstRows : List (String, List PredicateSlot),
crossModuleFunPredicateSlotsQualRef : Ref (List ((String, String), List PredicateSlot))
crossModuleMethodPredicateSlotsRef : Ref (List (String, List MethodPredicateSlot))
crossModuleMethodPredicateSlotsQualRef : Ref (List ((String, String), List MethodPredicateSlot))'
printf '%s\n' "$predicate_slot_types_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$tc_types_src"; then
    echo "FAIL: #1318 predicate-slot producer authority is missing required source: $required"
    exit 1
  fi
done || exit 1

# Match the whole condition inside its owning function. Embedded newlines in a
# grep pattern are alternatives, so a multiline pattern would accept any one
# surviving argument even if the visibility call itself had been removed.
# The scan reads the use scope's ancestor chain once (`visibleChain`) and tests
# each given's binder scope against it, so both halves are pinned.
any_given_scope_body=$(slice_rows anyGivenMatches registerActiveDictVars \
  | sed '/^[[:space:]]*--/d' | tr '\n' ' ' | sed 's/[[:space:]][[:space:]]*/ /g')
for any_given_scope_guard in \
  'anyGivenOnChain request (Scopes.visibleChain (currentScopeStore gctx ()) scope) givens' \
  '&& Scopes.visibleOnChain chain (Scopes.binderScope g.geBinder) && predicateRequestMatchesSlot request g.geSlot'; do
  if ! printf '%s\n' "$any_given_scope_body" | grep -Fq "$any_given_scope_guard"; then
    echo "FAIL: #1318 anyGivenMatches dropped nominal scope visibility: $any_given_scope_guard"
    exit 1
  fi
done

# #2549 method-row preparation: declaration identity, scheme, and method-level slots
# are built in one row walk.  The Module-only driver reads its visible rows from
# `implDecls`; positional key/scheme zips and graph-lived row state are retired.
method_row_required='ifaceMethodSchemeRows : ModuleCtx -> List Decl -> List MethodSchemeRow
seedNumLitFromIntAnchor : ModuleCtx -> List MethodSchemeRow -> Unit
  List MethodSchemeRow ->
  let currentMethodRows = ifaceMethodSchemeRows mctx prog
  let visibleMethodRows = ifaceMethodSchemeRows mctx implDecls'

printf '%s\n' "$method_row_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: #2549 method-row preparation is missing required source: $required"
    exit 1
  fi
done || exit 1

if ! grep -Fq 'legacyMethodSchemes : List MethodSchemeRow -> List (String, Scheme)' "$tc_env_src"; then
  echo "FAIL: #2549 method-row preparation is missing required source: legacyMethodSchemes : List MethodSchemeRow -> List (String, Scheme)"
  exit 1
fi

method_row_types_required='data MethodSchemeRow = MethodSchemeRow {
  msrIface : IfaceRef,
  msrName : String,
  msrTyparams : List String,
  msrType : Ty,
  msrScheme : Scheme,
  msrMethodSlots : List MethodPredicateSlot,
  numLitFromIntAnchorRef : Ref (Option MethodSchemeRow),'
printf '%s\n' "$method_row_types_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$tc_types_src"; then
    echo "FAIL: #2549 method-row preparation is missing required source: $required"
    exit 1
  fi
done || exit 1

method_row_current_count="$(grep -Fc 'ifaceMethodSchemeRows mctx prog' "$tc_union_src")"
if [ "$method_row_current_count" -ne 1 ]; then
  echo "FAIL: expected exactly one current-module ifaceMethodSchemeRows construction, got $method_row_current_count"
  exit 1
fi
method_row_module_count="$(grep -Fc 'ifaceMethodSchemeRows mctx implDecls' "$tc_union_src")"
if [ "$method_row_module_count" -ne 1 ]; then
  echo "FAIL: expected exactly one visible-module ifaceMethodSchemeRows construction, got $method_row_module_count"
  exit 1
fi

method_row_retired='ifaceMethodSchemes :
declIfaceMethods :
methodSchemes :
ifaceMethodSchemeIds
declIfaceMethodIds
ifaceMethodIdRow
zipIfaceMethodSchemeIds
ifaceMethodSchemesByIdRef
numLitFromIntSchemeRef
numLitFromIntParamsRef
seedNumLitFromIntScheme
seedNumLitFromIntParams
LegacyNumLiteralAnchor
numLitFromIntParamsOf
numLitFromIntParamsDecl
pickIfaceMethodParams
pickNumLitScheme
registerMethodConstraints :'

printf '%s\n' "$method_row_retired" | while IFS= read -r retired; do
  if grep -Fq "$retired" "$tc_union_src"; then
    echo "FAIL: #2549 retired method-row authority remains: $retired"
    exit 1
  fi
done || exit 1

# Numeric literals retain their fixed Num predicate from the method-row producer
# through checking and return stamping.  Each former OblProjection reader states
# explicitly whether the unary numeric population participates.
numeric_predicate_required='  ClassPredicate(..),'

printf '%s\n' "$numeric_predicate_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: numeric return predicate migration is missing required source: $required"
    exit 1
  fi
done || exit 1

printf '%s\n' 'beginNumericPredicateTrace : Unit -> TraceSink
finishNumericPredicateTrace : TraceSink -> List NumericPredicateTraceEntry' | while IFS= read -r required; do
  if ! grep -Fxq "$required" "$tc_trace_sink_src"; then
    echo "FAIL: numeric return predicate migration is missing required source: $required"
    exit 1
  fi
done || exit 1

numeric_predicate_types_required='  | SKNumReturn ClassPredicate Mono
  | OpNumLit Mono
  | EKNumReturn ClassPredicate Mono Bool (Option Loc)
public export data NumericPredicateTraceEntry = NumericPredicateTraceEntry {'
printf '%s\n' "$numeric_predicate_types_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$tc_types_src"; then
    echo "FAIL: numeric return predicate migration is missing required source: $required"
    exit 1
  fi
done || exit 1

# Expression pins are compared whitespace-flattened, so fmt's line wrapping is not
# part of the contract.
predicate_slot_flat="$(tr '\n' ' ' < "$predicate_slot_rows_src" | tr -s ' ')"
# Full signatures of the route producers; fmt wraps them, so they are matched flattened.
route_producer_sigs='methodPredicateRoutes : SiteCtx -> String -> ScopeId -> List PredicateSlot -> List Route
recRoutes : SiteCtx -> String -> ScopeId -> Mono -> List PredicateSlot -> List Route
stampOpRouteVal : SiteCtx -> Bool -> String -> ScopeId -> String -> Mono -> String -> Route'
printf '%s\n' "$route_producer_sigs" | while IFS= read -r required; do
  if ! printf '%s\n' "$predicate_slot_flat" | grep -Fq "$required"; then
    echo "FAIL: #1318 predicate-slot producer authority is missing required source: $required"
    exit 1
  fi
done || exit 1
numeric_predicate_expr_required='_ => tagRef := numericReturnRoute route routes
let split = binopRouteSplit route'
printf '%s\n' "$numeric_predicate_expr_required" | while IFS= read -r required; do
  if ! printf '%s\n' "$predicate_slot_flat" | grep -Fq "$required"; then
    echo "FAIL: numeric return predicate migration is missing required source: $required"
    exit 1
  fi
done || exit 1
# The literal's anchor records its method-level dictionaries from the anchor row's
# slots under the instantiation's substitution; arguments between the slots and the
# substitution (the destination refs) are not part of the contract.
numlit_method_flat="$(sed -n '/^inferNumLitMethod :/,/^inferNumLitBare :/p' "$tc_occurrence_src" | tr '\n' ' ' | tr -s ' ')"
if ! printf '%s\n' "$numlit_method_flat" | grep -Eq 'recordMethodDictsFromSlots mctx node anchor\.msrMethodSlots( \([^()]*\))* \(snd inst\)'; then
  echo "FAIL: inferNumLitMethod no longer records the anchor's method dictionaries: recordMethodDictsFromSlots mctx node anchor.msrMethodSlots ... (snd inst)"
  exit 1
fi

# Ordinary and numeric returns share the matcher, so a match in the ordinary arm
# cannot establish that the numeric arm still consumes its exact predicate.
numeric_return_inst_body="$(sed -n '/^entailInst .*EKNumReturn/,/^entailInst .*EKNestedTop/p' "$tc_solve_entail_src")"
numeric_return_inst_required='  let goals = predicate.predicateArguments
  match ieSelectRowByIface sx env predicate.predicateInterface goals
      let route = RKey (rowRouteKey row) []
      let routes = implDictRoutesForRow sx encl useScope goals row'
printf '%s\n' "$numeric_return_inst_required" | while IFS= read -r required; do
  if ! printf '%s\n' "$numeric_return_inst_body" | grep -Fq "$required"; then
    echo "FAIL: numeric return instance arm is missing required source: $required"
    exit 1
  fi
done || exit 1

# Check each projection consumer in its own function.  A global occurrence count
# cannot prove that one arm was not duplicated while another reader silently lost it.
require_typecheck_arm() {
  reader_start="$1"
  reader_end="$2"
  reader_arm="$3"
  reader_body="$(slice_rows "$reader_start" "$reader_end")"
  if ! printf '%s\n' "$reader_body" | grep -Fq "$reader_arm"; then
    echo "FAIL: typechecker reader $reader_start is missing: $reader_arm"
    exit 1
  fi
}

# The flat variant compares a reader's body with line breaks collapsed, for a call the
# formatter wraps one argument per line.
require_typecheck_arm_flat() {
  reader_start="$1"
  reader_end="$2"
  reader_arm="$3"
  reader_body="$(slice_rows "$reader_start" "$reader_end" | tr '\n' ' ' | tr -s ' ')"
  if ! printf '%s\n' "$reader_body" | grep -Fq "$reader_arm"; then
    echo "FAIL: typechecker reader $reader_start is missing: $reader_arm"
    exit 1
  fi
}

require_typecheck_arm uOblArgs callOblsWindow 'OpNumLit _ => o.pred.args'
require_typecheck_arm numObligIds finalizeNumBoundary 'OpNumLit occ => monoUnboundIds occ'
require_typecheck_arm oblDispatchMonos oblDispatchMonosGo 'OpNumLit _ => []'
require_typecheck_arm registerAmbiguousGo registerOneAmbiguous 'OpNumLit _ => ()'
require_typecheck_arm liveNumVarGo generalizeGroup 'OpNumLit occ => match findTvarInMono occ id'
require_typecheck_arm noteNumericObligationChecked checkOneCallObligation '(_, OpNumLit _) =>'
require_typecheck_arm determineByUniqueInstanceGo determineGoal 'uOblArgs mctx.mcGraph o'
require_typecheck_arm checkSurvivorObligations checkSurvivorCallObligations 'OpNumLit _ =>'
require_typecheck_arm oblPredOf vecOblOfPred 'OpNumLit _ => match o.pred.args'
require_typecheck_arm ifaceForConstraintIdGo registerActiveDictVars 'OpNumLit occ => match normalize occ'

# Complete ordinary returns install one solver outcome on their request.  The checker
# consumes it, while the route adapter projects the already-selected row and semantic
# prerequisites without entering the legacy entailment ladder or selecting again.
ordinary_return_resolution_body="$(sed -n '/^public export data MethodReturnResolution =/,/^}/p' "$tc_types_src")"
ordinary_return_resolution_required='  mrrWanted : Wanted
  mrrOutcome : SolverOutcome
  mrrSelectedRow : Option ImplRow'
printf '%s\n' "$ordinary_return_resolution_required" | while IFS= read -r required; do
  if ! printf '%s\n' "$ordinary_return_resolution_body" | grep -Fq "$required"; then
    echo "FAIL: ordinary return resolution is missing required source: $required"
    exit 1
  fi
done || exit 1

if ! grep -Fq '  SolverOutcome(..),' "$predicate_slot_rows_src"; then
  echo "FAIL: ordinary return production code does not import SolverOutcome"
  exit 1
fi

ordinary_return_solver_body="$(slice_rows solveExactReturnOnce exactReturnDefers)"
ordinary_return_solver_required='solveExactReturnOnce sx request = match request.mrrResolution.value
    request.mrrResolution := Some resolution
        mrrOutcome = Solved (assumAnswerEvidence answer)
        mrrOutcome =
          Solved
            (InstanceEvidence'
printf '%s\n' "$ordinary_return_solver_required" | while IFS= read -r required; do
  if ! printf '%s\n' "$ordinary_return_solver_body" | grep -Fq "$required"; then
    echo "FAIL: ordinary return one-outcome solver is missing required source: $required"
    exit 1
  fi
done || exit 1
# A superclass of a given is that given's projection (`ProjectedGiven` →
# `SuperclassEvidence`), never a separately registered alias answering on its own.
if grep -rqE 'LegacySuperclassAlias|LegacySuperAlias|ATLegacySuperclass' "$ROOT/compiler"; then
  echo "FAIL: a retired superclass-alias given kind is back; supers are projections of their given"
  exit 1
fi
# #993/#679: a superinterface takes no dict slot of its own — a dictionary carries its
# supers (`RKey`'s third list) and a given's super is its projection (`RProj`).  The
# flat super-slot expansion and the per-instance super-word table are retired.  A2: an
# inherited default receives its receiver as a real parameter of its row's entry, so
# the per-instance receiver rebuild and desugar's same-module default copy are too.
if grep -rqwE 'expandSupersTable|expandSupersVecs|expandFunPredicateSlots|expandPredicateSlots|userSuperLookup|userIfaceNamesRef|expandImplRequires|expandImplRequiresPaths|argExpandedImplReqRoutes|instanceSuperWords|isSuperWords|rrSuperWords|ReceiverRemap|receiverRemapRef|isDictWord|isSupers|fillImplDefaults' --include='*.mdk' "$ROOT/compiler"; then
  echo "FAIL: a retired flat super-slot name is back; a dictionary carries its supers and a given's super is an RProj"
  exit 1
fi
# #1403 X-E.C: a dictionary word is ALWAYS the selected instance's canonical key, so
# no side re-derives a bare-vs-canonical verdict, no dispatcher arm ORs two words,
# and no engine keeps a general-instance fall-through tier on the dictionary path.
if grep -rqwE 'methodRouteKeyForRow|methodRouteKeyOfSelection|predicateRouteKeyForRow|routeWordFor|ieHeadCollidesByMethod|ieHeadCollidesByIface|ieCountHeadByMethod|ieCountHeadByIface|ifaceDeclHeadUnique|ifaceImplRouteKeys|declRouteKey|declHeadOfRouteWord|implEntryRouteWords|emitRouteWordMatch|emitRouteWordMatchOr|implEntryRouteKey|implEntryRouteKeyE|implEntryRouteKeyW|emitGeneralRKey|emitGeneralRKeyRef|isGeneralEntry|firstGeneralImplW|findByTagW|usedDictRouteKeys|implReqDictCount|implIsInheritedW|pickByTag|pickTagFallback|keyForSiteByIface' --include='*.mdk' "$ROOT/compiler"; then
  echo "FAIL: a retired route-word hedge is back; a dictionary word is the selected instance's canonical key"
  exit 1
fi
if [ "$(printf '%s\n' "$ordinary_return_solver_body" | grep -c 'ieSelectRowByIface')" -ne 1 ]; then
  echo "FAIL: ordinary return one-outcome solver must contain exactly one instance selector"
  exit 1
fi

require_typecheck_arm publishMethodReturnTrace lookupTraceEvidence 'goal <- entry.mrtGoal'
require_typecheck_arm publishMethodReturnTrace lookupTraceEvidence 'mrtPublished = published'

require_typecheck_arm pushExactReturnObl methodReturnRequest 'pred = Predicate { iface = request.mrrIface, args = [] }'
require_typecheck_arm pushExactReturnObl methodReturnRequest 'oblProj = OpExactReturn request'
require_typecheck_arm uOblArgs callOblsWindow 'OpExactReturn request => optionOr [] (methodReturnArgs gctx request)'
require_typecheck_arm checkCallObligationsU noteNumericObligationChecked 'let occs = uOblArgs mctx.mcGraph o'
require_typecheck_arm recordSite recordNumLitSite 'Some request => SKExactReturn implRef request'
require_typecheck_arm recordSite recordNumLitSite 'Some request => optionOr ev request.mrrGoalEv'
require_typecheck_arm recordSite recordNumLitSite '      siteEv)'
require_typecheck_arm recordSite recordNumLitSite '        recordMethodDictsFromSlots'
require_typecheck_arm recordSite recordNumLitSite '          row.msrMethodSlots'
require_typecheck_arm recordSite recordNumLitSite '          subst.misTypeSubst'
require_typecheck_arm recordMethodLevelSlotsOwned recordInstantiatedMethodLevelSlots 'instantiateMethodPredicateSlots mctx.mcGraph row.msrMethodSlots subst'

# The other projection readers retain their own policies; presence in one reader
# cannot cover an omitted arm in another reader.
require_typecheck_arm numObligIds finalizeNumBoundary 'monoUnboundIds request.mrrOccurrence'
require_typecheck_arm oblDispatchMonos oblDispatchMonosGo 'OpExactReturn request =>'
require_typecheck_arm registerAmbiguousGo registerOneAmbiguous 'request.mrrScope'
require_typecheck_arm liveNumVarGo generalizeGroup 'findTvarInMono request.mrrOccurrence id'
require_typecheck_arm checkSurvivorObligations checkSurvivorCallObligations 'OpExactReturn request =>'
require_typecheck_arm oblPredOf vecOblOfPred 'OpExactReturn request => match methodReturnArgs gctx request'
require_typecheck_arm ifaceForConstraintIdGo registerActiveDictVars 'OpExactReturn request => match normalize request.mrrOccurrence'

ordinary_return_check_body="$(sed -n '/^checkCallObligationsU mctx deferNonGround univ xs0 = go xs0/,/^consumeExactReturnOutcome :/p' "$ROOT/compiler/types/tc_solve_check.mdk")"
# The complete arm (`methodReturnWanted` is `Some`) is compared whitespace-flattened,
# so the call's line breaks are not part of the contract; its whole body must be the
# consumption of the one solver outcome.
ordinary_return_arm="$(printf '%s\n' "$ordinary_return_check_body" | sed -n '/^        OpExactReturn request =>/,/^        _ =>/p')"
ordinary_return_complete_check="$(printf '%s\n' "$ordinary_return_arm" | sed -n '/match methodReturnWanted mctx request/,/ None =>/p')"
ordinary_return_complete_flat="$(printf '%s\n' "$ordinary_return_complete_check" | tr '\n' ' ' | tr -s ' ')"
ordinary_return_complete_required='match methodReturnWanted mctx request Some _ => consumeExactReturnOutcome mctx univ request (solveExactReturnOnce (siteFor mctx) request) None =>'
if ! printf '%s\n' "$ordinary_return_complete_flat" | grep -Fq "$ordinary_return_complete_required"; then
  echo "FAIL: complete ordinary return checker does not consume the one outcome: $ordinary_return_complete_required"
  exit 1
fi
if ! printf '%s\n' "$ordinary_return_arm" | grep -Fq 'noteMethodReturnTrace mctx MRTChecked request None []'; then
  echo "FAIL: ordinary return checker no longer records its checked trace"
  exit 1
fi
if printf '%s\n' "$ordinary_return_complete_check" | grep -Fq 'checkOneCallObligation'; then
  echo "FAIL: complete ordinary return still reaches the independent obligation selector"
  exit 1
fi
# The absent-formals and non-return projections are the licensed legacy arms.
ordinary_return_legacy_check="$(printf '%s\n' "$ordinary_return_check_body" | sed -n '/      None =>/,/    _ =>/p' | tr '\n' ' ' | tr -s ' ')"
if ! printf '%s\n' "$ordinary_return_legacy_check" | grep -Fq 'checkOneCallObligation mctx deferNonGround univ iface occs loc o.uoScope'; then
  echo "FAIL: absent-formals ordinary return no longer retains the legacy checker"
  exit 1
fi

ordinary_return_stamp_body="$(slice_rows resolveExactReturnSite resolveNumLitSite; slice_rows exactReturnRoutes numericReturnRoute)"
ordinary_return_stamp_required='      let resolution = solveExactReturnOnce sx request
        exactReturnRoutes sx name encl scope (omHasKey name rpNames) resolution
exactReturnRoutes sx name encl scope isReturnPosition resolution = match (
    methodReturnEvidenceRoutes sx encl scope prerequisites,'
printf '%s\n' "$ordinary_return_stamp_required" | while IFS= read -r required; do
  if ! printf '%s\n' "$ordinary_return_stamp_body" | grep -Fq "$required"; then
    echo "FAIL: ordinary return route adapter is missing required source: $required"
    exit 1
  fi
done || exit 1
if printf '%s\n' "$ordinary_return_stamp_body" | grep -Eq '(^|[^A-Za-z])entail[[:space:](]|ieSelectRowBy'; then
  echo "FAIL: ordinary return route adapter retains an independent entailment or selector"
  exit 1
fi
if grep -Fq 'EKExactReturn' "$tc_union_src"; then
  echo "FAIL: retired EKExactReturn entailment arm remains"
  exit 1
fi

# A queued descriptor retains one request-owned result cell, never the producer's
# live Scheme or a second, independently mutable route destination.
ordinary_return_request_body="$(sed -n '/^public export data MethodReturnRequest =/,/^}/p' "$tc_types_src")"
if [ -z "$ordinary_return_request_body" ] || printf '%s\n' "$ordinary_return_request_body" | grep -Eq ':.*(Scheme|SolverOutcome|SolverEvidence)'; then
  echo "FAIL: ordinary return request is absent or embeds a scheme or duplicate outcome"
  exit 1
fi
if ! printf '%s\n' "$ordinary_return_request_body" | grep -Fq 'mrrResolution : Ref (Option MethodReturnResolution)'; then
  echo "FAIL: ordinary return request does not own its one resolution cell"
  exit 1
fi

# Arithmetic with a prelude Num declaration carries that exact predicate through
# its single route goal. The scalar-only recorder remains only as the fallback
# inside recordBinopGoals for prelude-free arithmetic.
numeric_operator_required='  recordBinopGoals at.teDyn.dcModule ev op dref lt
goalRequestOfKind _mctx _ (EKPredicateOp _ _ predicate) = Some
entailAssumVar mctx request m encl _ useScope (EKPredicateOp _ _ _) =
entailInst sx name m encl useScope _ (EKPredicateOp _ _ predicate) =
  (stampPredicateOpRouteVal sx encl useScope name m predicate, [])'
printf '%s\n' "$numeric_operator_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: exact numeric operator predicate transport is missing: $required"
    exit 1
  fi
done || exit 1

numeric_operator_types_required='  | SKPredicateOp Bool ClassPredicate
  | EKPredicateOp Bool Bool ClassPredicate
  | NPTArithmetic'
printf '%s\n' "$numeric_operator_types_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$tc_types_src"; then
    echo "FAIL: exact numeric operator predicate transport is missing: $required"
    exit 1
  fi
done || exit 1

if grep -Fq 'recordArithSite :' "$tc_union_src"; then
  echo "FAIL: retired parallel arithmetic site recorder remains"
  exit 1
fi

# Every numeric boundary supplies one explicit descriptor. All eight boundaries name
# their ambiguity owner; the one method-body driver captures it inside its own balanced
# inference window. SCC defaulting remains explicitly unrestricted while its ambiguity channel owns
# the just-exited level. A test or property body settles as a method body does, after
# its caller (`inferPropBodiesGo`, `inferTestBodies`) has exited the body's level, so
# its owner is the level just exited.
numeric_boundaries='blockRecLet blockLet NumBoundaryOwnedMember
blockLet inferRecordCreate NumBoundaryOwnedMember
inferRecLet registerLocalScheme NumBoundaryOwnedMember
inferLetSimple inferLetBody NumBoundaryOwnedMember
processLetGroup inferLetBinds NumBoundaryOwnedGroup
processSCC sccSchemes NumBoundaryOwnedScc
inferMethodBody openMethodBodyScope NumBoundaryOwnedMethodBody
settleClosedBody extendPropParams NumBoundaryOwnedMethodBody'
printf '%s\n' "$numeric_boundaries" | while read -r reader next disposition; do
  require_typecheck_arm "$reader" "$next" 'finalizeNumBoundary'
  require_typecheck_arm "$reader" "$next" 'NumBoundary {'
  require_typecheck_arm "$reader" "$next" 'nbDisposition ='
  require_typecheck_arm "$reader" "$next" "$disposition"
  require_typecheck_arm "$reader" "$next" 'nbMembers ='
  require_typecheck_arm "$reader" "$next" 'nbSurvivingIds ='
  if [ "$reader" = settleClosedBody ]; then
    require_typecheck_arm inferPropBodiesGo inferTestBodies 'exitLevel env.teDyn.dcModule ()'
    require_typecheck_arm_flat inferPropBodiesGo inferTestBodies 'settleClosedBody env.teDyn.dcModule (tconBuiltin "Bool")'
    require_typecheck_arm inferTestBodies settleClosedBody 'exitLevel env.teDyn.dcModule ()'
    require_typecheck_arm_flat inferTestBodies settleClosedBody 'settleClosedBody env.teDyn.dcModule (tconUnresolved "Expectation")'
    require_typecheck_arm "$reader" "$next" 'let level = mctx.mcCells.currentLevel.value + 1'
    require_typecheck_arm "$reader" "$next" 'NumBoundaryOwnedMethodBody level'
    continue
  fi
  require_typecheck_arm "$reader" "$next" 'exitLevel env.teDyn.dcModule ()'
  if [ "$disposition" = NumBoundaryOwnedMethodBody ]; then
    require_typecheck_arm "$reader" "$next" 'let bodyLevel = env.teDyn.dcModule.mcCells.currentLevel.value'
    require_typecheck_arm "$reader" "$next" 'NumBoundaryOwnedMethodBody bodyLevel'
  else
    require_typecheck_arm "$reader" "$next" '(env.teDyn.dcModule.mcCells.currentLevel.value + 1)'
  fi
done || exit 1

numeric_boundary_expected="$(printf '%s\n' "$numeric_boundaries" | wc -l | tr -d ' ')"
# A group, a method body and a test or property body keep the candidates D3 clause 3
# withheld for their verdict.
numeric_boundary_actual="$(grep -Ec 'let (_|withheld) = finalizeNumBoundary' "$predicate_slot_rows_src")"
if [ "$numeric_boundary_actual" -ne "$numeric_boundary_expected" ]; then
  echo "FAIL: numeric boundary descriptor census changed: $numeric_boundary_actual calls, $numeric_boundary_expected checked boundaries"
  exit 1
fi

require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'NumBoundaryOwnedMember owner => Some owner'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'NumBoundaryOwnedGroup owner => Some owner'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'NumBoundaryOwnedScc _ => None'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'NumBoundaryOwnedScc owner => Some owner'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'NumBoundaryOwnedMethodBody owner => Some owner'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'let ambiguityOwner = match boundary.nbDisposition'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'registerAmbiguousConstraintsOwnedBy'
require_typecheck_arm finalizeNumBoundary defaultAmbiguousNumWith 'None => ()'
require_typecheck_arm numDefaultOwnerAllows groundNumVarsWith 'numDefaultOwnerAllows (Some level) m = match normalize m'
require_typecheck_arm numDefaultOwnerAllows groundNumVarsWith 'Unbound _ owner => owner == level'
require_typecheck_arm numDefaultOwnerAllows groundNumVarsWith 'numDefaultOwnerAllows None _ = True'
require_typecheck_arm defaultBodyLocalNumWith defaultEachMemberWith 'groundNumVarsWith'
require_typecheck_arm defaultEachMemberWith registerAmbiguousConstraintsOwnedBy 'defaultAmbiguousNumWith dyn ownerPolicy'
require_typecheck_arm registerAmbiguousConstraintsOwnedBy oblDispatchMonos 'registerAmbiguousGo'

# Impl bodies read their method declaration and graded scope from one identity-keyed
# ClassEnv row at the module ordinal.  The spelling-keyed fast/slow pair is retired.
require_signature_flat 'inferImplBodies : TcEnv -> List String -> ClassEnv -> Int -> List (Option Loc, Decl) -> Unit'
ce_method_required='inferUserImplBodies : TcEnv -> List Decl -> ClassEnv -> Int -> List Decl -> Unit
match ceMethodTyAt iface mname cur ce'
printf '%s\n' "$ce_method_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: impl-body ClassEnv lookup is missing required source: $required"
    exit 1
  fi
done || exit 1
ce_method_env_required='ceMethodTyAt : IfaceRef ->
  row <- ceLookupAt key cur ce
    ceMethodTyIn (ceRowTyparams row) mname (ceRowMethods row)'
printf '%s\n' "$ce_method_env_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$tc_env_src"; then
    echo "FAIL: impl-body ClassEnv lookup is missing required source: $required"
    exit 1
  fi
done || exit 1

ce_method_retired='useFastIfaceMethodTy
ifaceMethodTyResolved
ifaceMethodTy : List Decl ->
methodTyOf :'
printf '%s\n' "$ce_method_retired" | while IFS= read -r retired; do
  if grep -Fq "$retired" "$tc_union_src"; then
    echo "FAIL: retired impl-body method lookup remains: $retired"
    exit 1
  fi
done || exit 1

# Eval sizes an elaborated impl definition from its leading dictionary patterns and
# registers it under its instance's canonical key.  Interface declaration arity was a
# second, colliding authority and must not return.
eval_req_count_required='flatMap (implMethodReqCounts dispositions) prog
DImpl { iface, tys, methods, implOrigin, ... }
let key = implRouteKeyWord implOrigin iface tys None
((mname, key), leadingImplDictPats pats)
leadingImplDictPats : List Pat -> Int'
printf '%s\n' "$eval_req_count_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$eval_src"; then
    echo "FAIL: eval method requires-count authority is missing: $required"
    exit 1
  fi
done || exit 1

eval_req_count_retired='methodDeclArities
ifaceMethodArity
implMethodReqCountEntry arities'
printf '%s\n' "$eval_req_count_retired" | while IFS= read -r retired; do
  if grep -Fq "$retired" "$eval_src"; then
    echo "FAIL: retired eval method requires-count authority remains: $retired"
    exit 1
  fi
done || exit 1

numeric_infer_block=$(sed -n '/^inferNumLitMethod :/,/^inferNumLitBare :/p' "$tc_occurrence_src")
if printf '%s\n' "$numeric_infer_block" | grep -Fq 'recordMethodDicts "fromInt"'; then
  echo "FAIL: numeric literal method slots still use the spelling-keyed registry"
  exit 1
fi
if printf '%s\n' "$numeric_infer_block" | grep -Fq 'recordSite "fromInt"'; then
  echo "FAIL: numeric literal return routing still uses the spelling-derived site payload"
  exit 1
fi

predicate_slot_old_consumers='setFunConstraintEntry : String -> List CSlot -> Option (List (List Mono)) -> Unit
registerActiveDictVars : String -> Int -> List Int -> Unit
recordCallObligations : List CSlot -> List Mono -> Unit
predArgsAgreeEncl : List Mono -> List Mono -> Bool
predArgsAgreeSameInstantiation : List Mono -> List Mono -> Bool
registerFunPredGiven : String -> PredicateSlotArgs -> String -> Unit
activeFunDictPredOf : String -> List Mono -> String -> Option String
activeDictPreds : Ref (List (String, List Mono, String))
implReqPick : Int -> Predicate -> String -> Bool -> List (String, PredicateSlot) -> Option String
enclSlotIndex : Option Predicate -> Int -> String -> Option Int
enclSlotIndex (Some p) target encl = match indexOfPred target p (enclPreds encl)
None => indexOfId target (enclSlotIds encl)
entailAssumVar m encl _ (EKNestedTop _ _ _ _ _) = activeDictVarForEncl m encl'

printf '%s\n' "$predicate_slot_old_consumers" | while IFS= read -r retired; do
  if grep -Fq "$retired" "$tc_union_src"; then
    echo "FAIL: #1318 retired predicate-slot consumer is present: $retired"
    exit 1
  fi
done || exit 1

# Deferred operator routes keep their lexical evidence owner through the concrete-head
# stamper. The scalar registry is graph-lived, so a site must not borrow another
# body's dict: every hit is gated on the binder's scope being visible from the site
# (`firstDictForEncl`'s `givenVisibleFrom`), which is what also lets a test or prop
# body -- no enclosing declaration name -- read a local binding's own givens.
lexical_dict_block="$(slice_rows activeDictVarOf activeDictVarAnswering)"
first_dict_block="$(sed -n '/^firstDictForEncl :/,/^$/p' "$tc_solve_givens_src")"
printf '%s\n' "$first_dict_block" | grep -Fq 'Scopes.givenVisibleFrom' || {
  echo "FAIL: firstDictForEncl must gate every hit on lexical scope visibility"
  exit 1
}
printf '%s\n' "$lexical_dict_block" | grep -Fq 'TVar cell =>' || {
  echo "FAIL: activeDictVarOf must retain its type-variable lookup arm"
  exit 1
}
printf '%s\n' "$lexical_dict_block" | grep -Fq 'firstDictForEncl' || {
  echo "FAIL: activeDictVarOf must use the scoped binder lookup"
  exit 1
}

operator_owner_required='argImplDictRoutesForEncl sx encl useScope dictName tag subject goals
entailInst sx name m encl useScope tag (EKOp isBinop _) =
(stampOpRouteVal sx isBinop encl useScope name m tag, [])'
printf '%s\n' "$operator_owner_required" | while IFS= read -r required; do
  if ! grep -Fq "$required" "$predicate_slot_rows_src"; then
    echo "FAIL: operator route dropped its evidence owner: $required"
    exit 1
  fi
done || exit 1
operator_scope_guard='| eid == id && Scopes.givenVisibleFrom (currentScopeStore gctx ()) useScope (Scopes.binderScope binder) = Some binder'
operator_scope_body=$(slice_rows firstDictForEncl activeDictVarOfEncl \
  | sed '/^[[:space:]]*--/d' | tr '\n' ' ' | sed 's/[[:space:]][[:space:]]*/ /g')
if ! printf '%s\n' "$operator_scope_body" | grep -Fq "$operator_scope_guard"; then
  echo "FAIL: operator route dropped its nominal evidence owner: $operator_scope_guard"
  exit 1
fi
if grep -Fq 'argImplDictRoutesFor :' "$tc_union_src"; then
  echo "FAIL: owner-erasing argImplDictRoutesFor wrapper remains"
  exit 1
fi

op_dict_block="$(slice_rows opDictVarOf resolveOpSite)"
printf '%s\n' "$op_dict_block" | grep -Fq '| inImpl = map LegacyScalar (activeDictVarOf mctx.mcGraph m useScope)' || {
  echo "FAIL: direct opDictVarOf in-impl residual must retain legacy classification and captured scope"
  exit 1
}

# The four consumers are `indexOfPredGo` (the declared-slot index), `firstPredForEncl`
# (the predicate-only scan), `firstPredForEnclAt` (the id-witnessed scan, serving BOTH
# rungs through `GivenScope`) and `anyGivenMatches`. It was five while `implReqPick`
# scanned `implReqPredicateSlots` with a test term-for-term identical to
# `firstPredForEnclAt`'s; merging the two tables into `gGiven` merged the two scans, so
# the drop from six to five is the split authority going away, not a consumer losing the
# relation.
predicate_relation_uses=$(grep -F 'predicateRequestMatchesSlot request' "$tc_union_src" \
  | grep -cvE '^[[:space:]]*--')
if [ "$predicate_relation_uses" -ne 5 ]; then
  echo "FAIL: #1318 shared request/slot relation must serve all four identity consumers plus its definition (got $predicate_relation_uses)"
  exit 1
fi

predicate_slot_retired='implReqPreds
givensHere
implReqPredicateSlot
implReqPredicateSlots
implReqPick
activeDictPreds
funConstraintsRef
funConstraintIfacesRef
funConstraintArgsRef
crossModuleFunConstraintsRef
crossModuleFunConstraintsQualRef
crossModuleFunConstraintIfacesRef
crossModuleFunConstraintIfacesQualRef
crossModuleFunConstraintArgsQualRef
methodConstraintsRef
methodConstraintIdsRef
methodConstraintPositionsRef
crossModuleMethodConstraintsRef
crossModuleMethodConstraintsQualRef
legacyCSlotsOfPredicateSlots
legacyArgsOfPredicateSlots
predicateSlotOfImplReq
legacyImplReqOfPredicateSlot
predicateSlotShadowCompare
shadowImplReqEntry
unknownPredicateSlot
unknownPredicateSlotsEntry
unknownPredicateSlotsTable
predicateSlotIdsEntry
predicateSlotIdsTable
alignedMethodConstraintIds
positionMatch
bestAlignedEntry
countInSubst
scopeMethodArities
attributeMethodModuleConstraints'

printf '%s\n' "$predicate_slot_retired" | while IFS= read -r retired; do
  if grep -w "$retired" "$tc_union_src" \
    | grep -vE '^[[:space:]]*--' >/dev/null; then
    echo "FAIL: #1318 retired predicate-slot authority is present in live source: $retired"
    exit 1
  fi
done || exit 1
echo "  ok: #1318 predicate-slot exclusive authority present; retired split authorities absent"

# ── #1111 Stage A-2 unit A-2.8: registry keying ratchet ─────────────────────
# Mechanical enforcement for the registry-keying arc (re-keying ~15
# program-global cross-module tables from bare names to qualified identity):
# pins CrossRun's and GraphCtx's field sets, their setRef write targets,
# and the three engine module drivers' frame-seeding parity. Deliberately
# NOT a standalone test/*.sh gate -- see test/registry_keying_ratchet.sh's own
# header for why it rides inside this already-CI-wired script instead.
if ! sh "$ROOT/test/registry_keying_ratchet.sh" "$ROOT"; then
  exit 1
fi

# ── #4200 architecture growth ratchet (typecheck.mdk size, arch pin goldens) ──
# Compares git revisions of the PR range; trailers and base resolution are
# documented in test/arch_ratchet.sh.
if ! sh "$ROOT/test/arch_ratchet.sh" "$ROOT"; then
  exit 1
fi

# ── Pass 3: the ELABORATE driver's view of the SAME closure (issue #1811) ───
#
# ⚠️ SCOPE, STATED UP FRONT: passes 1-2 cover the FULL compiler-source closure
# (`medaka_cli.mdk` plus every entry point under compiler/entries/, checked as one aggregate
# root); pass 3 covers `medaka_cli.mdk` ALONE — 1 closure, not the set.
# The reason is cost, not principle: this arm
# pays a whole `medaka build` per closure (~40s at -O0, see below) against the
# compiler-soundness job's time budget, so running it per entry does not fit. The
# PASS lines at the end of this pass are scoped to match; keep them that way.
#
# Passes 1 and 2 run ONE driver: `analyzeProject` / `diagnostics_project_main` —
# the same pass `medaka check` uses.  `medaka run` / `medaka build` do NOT use it
# alone: they run a SECOND typecheck through `elaborateModules`, which first runs
# `buildStandaloneShadowsGraph` + `prePassDictArg` over the WHOLE graph (mangled,
# graph-global) and only then typechecks.  A type error that only that rewrite
# derives is invisible to passes 1 and 2 by construction — `check` exits 0 while
# `run`/`build` exit 1 with "type error … detected during elaboration" (#1812).
#
# That was not hypothetical: a four-module corpus (an alias import plus an imported
# standalone shadowing an interface method) once read `check=0 build=1` here.  That
# particular axis has since closed — the diagnostics selection runs the same
# method-alias rewrite the tree selection does, so both drivers see one program
# (`test/run_check_agreement_fixtures/accept_1812_alias_import_order.mdk` asserts the
# three verbs agree on it: all accept and print 99) — but the selections still differ on promotion, so the
# class this pass covers is not empty.  So `compiler-soundness` — the job that exists because "ALL the gate
# shards pass on an ill-typed compiler" — was vetting the compiler with an
# instrument blind to a whole class of ill-typedness.  This pass closes that:
# it puts the compiler's own closure through the elaborate driver's gate, which
# is exactly what `medaka build` does: it elaborates the modules and gates on the
# type errors they recorded.
#
# WHY THE WHOLE `build`, AND NOT SOMETHING NARROWER.  No entry point exposes
# "elaborate + hadTypeErrors" on its own: the emit drivers (entry_support.mdk's
# runEmitWith) call `elaborateModules` and never read `hadTypeErrors`, so they
# are not fail-capable for this.  `medaka build` is the only shipped consumer of
# that gate that reaches a whole project, so the arm pays for the emit + clang
# tail it does not need.  MEDAKA_CLANG_OPT=-O0 keeps that tail cheap (the binary
# is discarded): 40s at -O0 against 77s at the -O2 default, measured on the dev
# box.  If a narrower fail-capable seam ever exists, this should move to it.
#
# ⚠️ MEDAKA_STRICT=1 is deliberate ([B-STALENESS]): the arm is only meaningful if
# ./medaka was built from THIS compiler/ tree, and a stale binary must say so
# loudly rather than answer about someone else's source.  The failure branch
# below discriminates that case, and a non-type failure generally, from the type
# diagnostic this arm exists to surface.
wait "$elab_pid"
elab_status=$(cat "$RESULTS/elaborate.status" 2>/dev/null || echo 99)

if [ "$elab_status" -ne 0 ]; then
  if grep -q 'may be stale; rebuild' "$elab_log"; then
    echo "FAIL: the elaborate arm ran a STALE ./medaka (MEDAKA_STRICT=1 tripped) — this says"
    echo "  nothing about the compiler source. Rebuild with \`make medaka\` and re-run."
  elif grep -qE '^error(@|:)|error: type error in' "$elab_log"; then
    echo "FAIL: compiler source has a type error the CHECK driver does not derive"
    echo "  (medaka_cli.mdk closure, elaborate driver — passes 1/2 above were GREEN)."
    echo "  This is the #1811 class. Do NOT weaken or narrow this arm to make it pass."
  else
    echo "FAIL: the elaborate arm exited $elab_status with no type diagnostic — that is a"
    echo "  defect in THIS arm's mechanism (emitter gap, clang, resource limit), not a"
    echo "  finding about the compiler's types. Fix the arm, do not bless the output."
  fi
  cat "$elab_log"
  exit 1
fi

echo "PASS: elaborate driver clean for ONE closure only: $ENTRY (medaka build's"
echo "  elaborate + hadTypeErrors gate). The $n_entries entries passes 1-2 cover are NOT"
echo "  covered by this arm — see the cost note in pass 3's header."

echo "PASS: compiler source is type-clean (0 error-severity diagnostics; CHECK driver across"
echo "  $ENTRY + $n_entries entries, ELABORATE driver across $ENTRY only)."
exit 0
