#!/bin/sh
# test/registry_keying_ratchet.sh — #1111 Stage A-2 unit A-2.8: the registry
# keying RATCHET.
#
# NOT A STANDALONE GATE. Invoked from test/typecheck_compiler_source.sh (which
# already runs in the required `soundness` CI job) rather than wired directly
# into ci.yml. Reason: a new top-level test/*.sh matching the
# `test/diff_compiler_*.sh` shape but absent from any shard pattern in
# .github/workflows/ci.yml SILENTLY NEVER RUNS -- diff_compiler_ci_shard_coverage.sh
# bounces exactly that PR shape. Folding into an already-wired gate sidesteps
# the whole hazard: no new CI wiring, no CI-COVERAGE-*.txt row, no chance of a
# silent no-run. Verified directly against this tree:
#   grep -n typecheck_compiler_source .github/workflows/ci.yml
# -> matched only inside run_gates.sh's own EXTRA_GATES wiring (which
#    typecheck_compiler_source.sh's own header comment documents), which the
#    `soundness` job in ci.yml invokes via `sh test/run_gates.sh` with
#    EXTRA_GATES engaged. There is no direct `ci.yml` line naming this script,
#    which is exactly why THIS gate must ride inside it rather than beside it.
#
# WHAT THIS PINS. Stage A-2 (#1111) is re-keying ~15 program-global
# cross-module tables from bare names to qualified (module, name) identity,
# because two modules declaring the same type/interface/method/constructor
# name currently collapse into one table entry, silently. This script is the
# MECHANICAL ENFORCEMENT, not a re-keying -- it does not change any table's
# representation. It buys two things:
#   1. no *new* bare-name-keyed cross-module table/accumulator/write-site can
#      be added without a reviewer consciously touching an allowlist here;
#   2. each later A-2 unit's progress is visible as a row LEAVING an
#      allowlist as it re-keys (or consolidates a bare/qualified field pair
#      into one) a table this pins.
#
# SIX CHECKS:
#   1. CrossRun + GraphCtx FIELD allowlist (compiler/types/tc_types.mdk)
#   2. the cross-module WRITER ratchet: the SET of `CrossRun` and `GraphCtx` fields
#      assigned anywhere in the compiler -- `setRef <path>.<field> v` or
#      `<path>.<field> := v`, both live, whatever the receiver -- pinned by FIELD,
#      plus a collision test against every other record's field names (load-bearing)
#   3. the TWO parallel engine module-state builders' frame-seeding parity,
#      plus exact delegation by the three wrappers
#      (buildRootModuleStateWith / cevalModules;
#      evalModulesWith / evalModulesRootEnvFacts / evalModulesRootEvalEnvFacts)
#   4. #1112 A-3.4 the IE namespace ratchet
#   5. #1519 A-3.3 the CE construction ratchet
#   6. #2796 Module-mode ENTRY PARITY: `checkModulesPreambleK` and
#      `elaborateModules` must carry the SAME whole-graph writer/seed set
#      (TYPECHECK-TARGET-ARCHITECTURE.md SA-10a item 14), plus the one ordering
#      constraint item 14 states (populateEffectDomainsGraph before declEnvsRef :=)
#   7. the parent and the emitter child hand the drive the same inputs
#   8. #4332 `ModuleCtx`: its field allowlist, its receiver-independent writer set, and
#      a collision test against every other record's field names
#
# 🚨 REMEDY WHEN ANY CHECK FIRES: add the offending FIELD/LINE to the relevant
# allowlist below and justify it in the PR -- never widen a pattern to make a
# check stop firing. Widening is the masking path: every pattern here matches
# on the THING being enumerated (a field name, a qualified write target, a
# fixed call shape) and relaxing it re-admits exactly what the check exists to
# name. A later A-2 unit legitimately EDITING a pinned site is expected to
# touch the allowlist in the same PR -- that edit is the review point, not a
# thing to avoid.
#
# 🔬 POSITIVE CONTROL -- apply each to compiler/types/typecheck.mdk (or the
# named file), rerun this script, restore. RUN ALL SIX if you touch any
# extraction/filter in this file. Green means NOTHING unless B, C, D and E all
# FAIL and A, F pass.
#   A  (unmodified tree)                                            -> pass
#   B  add `rogueRef : Ref (OrdMap Int),` as a new CrossRun field    -> FAIL (check 1)
#   C  add `  gctx.graphAdmittedMethodsRef := omEmpty` on its OWN line inside
#      appendUniverseAccums (a field only the mint sets)            -> FAIL (check 2)
#   D  add, ON ONE LINE, an allowlisted write AND a rogue one:
#      `let _ = setRef gctx.effectDomains [] in
#       setRef gctx.graphAdmittedMethodsRef omEmpty`                 -> FAIL (check 2)
#         <- THE A-1 HOLE. If D passes while C fails, the filter is
#            per-LINE (treats "line contains an allowed substring" as
#            "line is accounted for") instead of per-OCCURRENCE, and
#            this ratchet is already holed exactly like that one was.
#   E  delete the `installDispatchTables dispositions allDecls` line from ONE of
#      the three module-state builders (eval.mdk's evalModulesWith or
#      buildRootModuleStateWith, or core_ir_eval.mdk's cevalModules)  -> FAIL (check 3)
#      Change either root wrapper's `buildRootModuleStateWith` call to use
#      different arguments                                             -> FAIL (check 3)
#   F  add a COMMENT line mentioning `gctx.graphAdmittedMethodsRef := omEmpty` -> pass
#      (a side comment is not a write: must not false-positive)
#
# All six were actually executed against this tree while writing this script
# (mutate, rerun, restore) -- not reasoned about. See the PR description / the
# authoring report for the six observed results.
#
# Implementation note on how D is made to fail correctly: every extraction
# below uses `grep -oE` (extract ALL non-overlapping occurrences on a line),
# never a line-level "does this line contain an allowed substring" test. A
# line carrying two write targets yields TWO extracted
# tokens, each independently checked against the allowlist -- so an allowed
# token sharing a line with a rogue one cannot hide the rogue one. This is the
# occurrence-level discipline the #1110 Mono.TCon ratchet's own header
# demands (`sed '...'//g` erase-in-place); grep -oE gets the same property
# here without needing an erase step, because it already decomposes a line
# into independent matches rather than testing the line as one unit.
#
# Comments are stripped (full `--`-led lines dropped, trailing ` -- ...` cut)
# before any extraction, so control F cannot false-positive.
#
# Usage: sh test/registry_keying_ratchet.sh [ROOT]
# Exit:  0 all six checks pass; 1 a ratchet fired (offending item printed).
set -u

if [ "${1:-}" != "" ]; then
  ROOT="$1"
else
  ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fi
TC="$ROOT/compiler/types/typecheck.mdk"
# The IE and CE registry blocks, and the driver-state publishers, sit in the layer modules beside
# typecheck.mdk: tc_env holds both blocks (the CE block ends in tc_state), tc_*.mdk hold the publishers.
TCENV="$ROOT/compiler/types/tc_env.mdk"
TCSTATE="$ROOT/compiler/types/tc_state.mdk"
TCT="$ROOT/compiler/types/tc_types.mdk"
EV="$ROOT/compiler/eval/eval.mdk"
CIE="$ROOT/compiler/ir/core_ir_eval.mdk"

# ── shared helpers ──────────────────────────────────────────────────────────

# join_setref FILE: this codebase writes some `setRef` calls as
#   setRef
#     <target>
#     (<value>)
# (bare `setRef` at the end of one line, the target alone on the next) as well
# as the single-line `setRef <target> (<value>)` form. A grep for the literal
# substring `setRef <path>.<field>` on its own MISSES the split form outright
# -- verified against this file: the naive single-line grep the #1111 brief
# itself suggests undercounts CrossRun's writer set by one field
# (that field was `universeIfaceRequiredRef` until #1557 A-3.5a RETIRED it; the
# helper is still required for GraphCtx below, and re-deriving the current
# split-form set is one command -- `grep -n -B1 '^ *setRef$' compiler/types/typecheck.mdk`)
# and GraphCtx's by two
# (effectDomains,
# abstractRecordTypesRef). This helper joins a bare trailing `setRef` line
# with the line that follows it -- as an EXTRA synthesized line emitted ahead
# of the untouched original stream, so nothing is dropped and the single-line
# form still matches exactly as before.
join_setref() {
  awk '
    {
      if (pend) { print pendline " " $0; pend = 0 }
      line = $0
      trimmed = line
      gsub(/^[ ]+/, "", trimmed)
      gsub(/[ ]+$/, "", trimmed)
      if (trimmed == "setRef" || trimmed ~ /^.* setRef$/) { pend = 1; pendline = line }
      print line
    }
  ' "$1"
}

# strip a full-comment line outright; cut a trailing side comment in place.
strip_comments() {
  grep -vE '^[[:space:]]*--' | sed -E 's/[[:space:]]--[[:space:]].*$//'
}

# assigned_fields FILE...: the name after the last dot of EVERY write target
# `<path>.<name> :=` and `setRef <path>.<name>`, whatever the receiver, one per
# line, deduped.

# There are two spellings, and both are live. `setRef r v` was the only spelling
# until the `setRef` -> `:=` codemod; that migration left multi-line calls on
# `setRef` (their RHS spans lines, which the cold-bootstrap seed's parser cannot
# take in the `:=` form -- #1744), so a grep for either spelling ALONE undercounts.
# Undercounting fails OPEN (a rogue write simply is not seen), so both arms are
# required.  The `:=` arm needs no `join_setref`: the operator sits immediately
# after the target, so a split `target :=` then `(value)` still matches on its FIRST
# line.  Both arms use `grep -oE`, so EVERY occurrence on a line is extracted
# independently: a line carrying two writes yields two tokens, and an allowed
# token cannot mask a rogue one beside it (control D).  The `setRef` path may open
# with one parenthesised group, nested one level (`setRef (envFor mctx).teDyn.dcModule.<field> v`, `setRef (identity (b)).<field> v`), and the `:=` arm accepts no blank before the operator (`b.<field>:= v`).
assigned_fields() {
  for f in "$@"; do
    join_setref "$f" \
      | strip_comments \
      | grep -oE "setRef[ ]+(\(([^()]|\([^()]*\))*\))?[A-Za-z0-9_.']*\.[A-Za-z_][A-Za-z0-9_]*([^.A-Za-z0-9_]|$)" \
      | sed -E 's/^setRef[ ]+//; s/[^.A-Za-z0-9_]$//; s/.*\.//'
    strip_comments < "$f" \
      | grep -oE "\.[A-Za-z_][A-Za-z0-9_]*[ ]*:=" \
      | sed -E 's/[ ]*:=$//; s/^\.//'
  done | LC_ALL=C sort -u
}

# record_field_names_except NAMES FILE...: the field names of every record declared
# in the files except the records NAMES (an ERE alternation of record names), in the
# one-line form (`data X = X { a : T, b : T }`) and in the multi-line forms (`{`
# ending the header line, or ending a constructor line below a bare `data X =`).
record_field_names_except() {
  ex="$1"
  shift
  for f in "$@"; do
    awk -v ex="$ex" '
      /^(public export |export )?data / {
        indata = 1; r = 0
        skip = ($0 ~ ("^(public export |export )?data (" ex ") = "))
        if (!skip && $0 ~ /\{.*\}/) { print }
        else if (!skip && $0 ~ /\{[[:space:]]*$/) { r = 1 }
        next
      }
      /^[^[:space:]]/ { indata = 0; r = 0; next }
      indata && !skip {
        if (r && $0 ~ /^[[:space:]]*\}/) { r = 0; next }
        if (r && $0 ~ /^[[:space:]]+[a-z_][A-Za-z0-9_]*[[:space:]]*:/) { print; next }
        if (!r && $0 ~ /\{[[:space:]]*$/) { r = 1; next }
        if (!r && $0 ~ /\{.*\}/) { print }
      }
    ' "$f"
  done | grep -oE '(^|[{,])[[:space:]]*[a-z_][A-Za-z0-9_]*[[:space:]]*:' \
    | sed -E 's/^[{,]?[[:space:]]*//; s/[[:space:]]*:$//' | LC_ALL=C sort -u
}

# Every compiler source file a writer or a record can live in.
compiler_files=$(find "$ROOT/compiler" -name '*.mdk' ! -name '*_test.mdk' | LC_ALL=C sort)

# body_of FILE START_REGEX: a function's own equation line (the line START_REGEX
# matches) through, but NOT including, the next top-level (column-0) decl --
# every body line in this codebase is indented, so the next column-0 line is
# always the boundary. Never drops interior comment lines (they start with
# `-`, not a letter, so they don't trip the boundary test).
body_of() {
  awk -v start="$2" '
    $0 ~ start { found=1; print; next }
    found && /^[A-Za-z_]/ { exit }
    found { print }
  ' "$1"
}

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 1 — CrossRun / GraphCtx FIELD allowlist
# ═══════════════════════════════════════════════════════════════════════════
# Seeded with TODAY's full field set (derived below, not assumed) -- this
# check asserts nothing about the existing 44 fields' correctness, only that
# no NEW field is added to either bundle without a reviewer adding a row here
# with its own one-line reason. As each later A-2 unit re-keys a table, its
# row here is the place that PR touches (a rename, or two bare/qualified
# mirror fields consolidating into one qualified field), so the allowlist
# shrinking over the arc is the mechanically visible progress signal.
#
# ⚠️ DERIVED, NOT TRUSTED. This block used to carry field COUNTS for both
# records, alongside a note that the records' own prose comments were stale by
# three or four fields apiece. Those numbers went stale in turn the next time a
# field landed (A-2.11 added two to CrossRun and one to the graph record), which is
# the same failure one level up. The counts are gone rather than bumped: the
# script PRINTS the actual field counts on every run, and the allowlists below
# are the reviewable artefact. Trust the extraction; treat any count written in
# prose -- here, in typecheck.mdk, or in a PR body -- as unverified.
echo "checking #1111 CrossRun / GraphCtx field allowlist ..."

# NOTE: each allowlist below is built from a QUOTED heredoc (`<<'EOF'`), not a
# single-quoted `var='...'` literal. A row body is long free-form prose and
# WILL eventually contain a real apostrophe; inside a single-quoted string an
# apostrophe closes the string right there and everything after it is parsed
# as shell commands -- a `#1900`-shaped footgun that fails loud-but-misleading
# (it reads as script corruption, not a quoting bug) rather than failing on
# the row itself. A quoted heredoc delimiter disables ALL expansion inside it
# (`$`, backtick, backslash included), so an apostrophe, a backtick, or a `$`
# anywhere in a row body is just a literal character -- nothing to remember,
# nothing to avoid. (Existing rows below spell a possessive with a backtick,
# e.g. "module`s ordinal" -- a workaround for this exact hazard, kept as-is
# since it is already safe under either quoting form; new rows may use a
# plain apostrophe.)
cross_allowed=$(cat <<'ALLOWLIST_EOF'
universeMethodDispatchIdxByIdRef -- the accumulated interface dispatch-index universe. MODULE-QUALIFIED, not bare-name: keyed ((IfaceRef, String), Int) -- the IfaceRef half carries irOrigin, the module-identity component, so a bare method name shared by two interfaces in different modules gets distinct rows instead of colliding. #1351 L5 CONTRACT DELETED its bare-name predecessor universeMethodDispatchIdxRef ("accumulated interface dispatch-index list") and this row with it: the only reader of that list was the dispatchIdxScoped fall-back arm, now gone. Read via the per-module copy methodDispatchIdxByIdRef
universeCtorPop -- every PUBLIC constructor's elaborated Scheme, one SpellingPop (compiler/types/registry.mdk): rows keyed by declaration Ident (Ident NsCtor minted from the declaration TyConOrigin) and indexed by the bare ctor spelling, plus the bare last-write floor and the collided-spelling list, all three written by the ONE writer spInsert. NOT a bare-name-keyed cross-module table in the sense this ratchet pins: the spelling is an INDEX into a candidate list and selection is by identity; the floor IS bare and last-write-wins (the #674/#1259 table), and it is the base env of every Module-arm dataEnv (withCtors), overlaid per module by applyCtorScopeOverrides for the collided spellings. Grown only in appendDataUniverse from publicDataDecls, reading each Scheme back out of the env that registration produced, so a row and its floor hold the same object. Module-path-only rows: a flat/unstamped declaration mints no Ident and reaches only the floor. Replaces universeDataEnv/universeCtorIdentsRef/universeCtorCollidedRef; #1288 still owns the consolidation with resolve
universeRecordPop -- every PUBLIC record and named-field variant's RecordInfo, one SpellingPop indexed by the registry key (the constructor name), shaped and written exactly as universeCtorPop one row up. Its floor seeds recordByNameRef in loadDataUniverse (bare, last-write-wins, the #1256 table), overlaid per module by applyRecordScopeOverrides; its rows are the identity index resolveFieldRecord arm a selects from by the RECEIVER head identity (recordForReceiverIdent, ownerDeclMatches, ctorRecordFromCompanion). Replaces universeRecordByName/universeRecordIdentsRef/universeRecordCollidedRef
universeDataCtors -- the data half's whole-diff review (2026-09-25): every registered head's visibility, parameters and constructors, from every module the universe has registered (the prelude's included), keyed by the head's IDENTITY (TabKey, so two same-spelled heads in two modules are two rows), read only by tyCarries -- the export check's "does this field carry the parameter" predicate (EFFECTS-SEMANTICS section 4.1) -- which must see List/Option/a provider's heads from an importer. NOT a bare-name-keyed cross-module table in the sense this ratchet pins: lookupTab compares TabKeys with tabKeyEq. Grown by recordCtors from recordDeclKinds, one prepend per registration; a head absent here is a builtin container and carries nothing
builtinClassesRef -- #1446 P1 / DICT-SEMANTICS 8 I7: the four operator-and-literal classes` (Num/Eq/Ord/Semigroup) TyConOrigin, read off the PRELUDE`s own DInterface decls. NOT a bare-name-keyed cross-module table in the sense this ratchet pins: the key is a CLOSED four-constructor enum (BuiltinClass) that no declaration can extend, and the population path (seedBuiltinClasses) reads a prelude decl list only -- which is what makes I7`s `no user declaration can capture an operator`s class` a representation fact rather than a rule. On CrossRun rather than GraphCtx deliberately: it IS re-seeded after every reset by the core pass (checkBodyImpl runs seedBuiltinClasses on the Module arm for mid ""/"core", and unconditionally on the Flat arm), which is the same lifecycle every universe* row above has and the exact conjunct declEnvsRef lacks
crossModuleFunPredicateSlotsRef -- #1318 B-4 producer authority: bare-name cross-module function-slot snapshot, one PredicateSlot per current dictionary slot. Still bare-name-keyed and first-match by design; combines each slot`s bound ids and interface identity in one row. Its argument vectors are deliberately PSArgsUnknown because a vector from a different same-named definer is worse than absence
crossModuleFunPredicateSlotsQualRef -- #1318 B-4 producer authority: module-qualified mirror keyed (definer module, fn name), carrying the complete PredicateSlot including the known argument-vector prefix. Written by attributeModuleEntries and read through the one qualConstraintKey decision, so same-spelled functions in different modules retain distinct predicate identity
crossModuleFunConstraintDeclaredRef -- cross-module DECLARED-PREFIX sidecar to crossModuleFunPredicateSlotsRef; per-entry scalar pre-super-expansion metadata, not a second slot authority -- B-2.2-f (#1113)
crossModuleFunConstraintDeclaredQualRef -- module-qualified mirror of the line above, keyed (definer module, fn name), resolved through the same qualConstraintKey decision as the predicate-slot qual table
crossModuleMethodPredicateSlotsRef -- cross-module method predicate carrier, bare-name compatibility snapshot; each payload retains full interface/argument identity plus stable quantifier positions
crossModuleMethodPredicateSlotsQualRef -- cross-module method predicate carrier, source-exact module-qualified authority used by scoped readers
coreSchemeObligationsRef -- #673: core pass own scheme-obligations snapshot, taken after the core pass
crossModuleSchemeOblsQualRef -- #1114 (#845): every USER module own scheme-obligations snapshot, the per-module generalization of coreSchemeObligationsRef one row up. MODULE-QUALIFIED, not bare name: keyed (defining module id, exported top-level name) by attributeModuleSchemeObls, the same key attributeModuleArities uses two rows up and for the same #739 reason -- a bare-name cross-module obligation table hands one module constrained f context to another module unconstrained f. NEITHER READ SITE IS BARE-NAME EITHER, which is the half a keying claim usually omits: the only reader is qualSchemeOblsFor, which reads importedSchemeOblsRef -- a PER-MODULE projection (the module record, re-derived per module by importedSchemeOblEntries from THAT module own DUse decls), so an entry is reachable only from a module whose own import names the module that defines it. Covers all four import spellings deliberately (selective, member-alias, wildcard, module-alias); see importedSchemeOblEntries for why the wildcard arm is NOT added to aliasConstraintEntries instead
initOrdersRef -- #4945 (S-init-carry-a): each module's initialisation-order row (tc_init.initOrder), newest first. MODULE-QUALIFIED, not bare-name: one row per module id, the prelude's under `core`. An output of the drive, read only by driveOutputsNow (DriveOutputs.doInitOrders), freezeInterface (piInitOrder) and freezeModuleTrees (mtInitOrder), never by inference; written by checkModuleFullDiags, withPreludeOrder, thawInterface and applyModuleTrees
initReachRef -- #4945 (S-init-orphan): each module's bindings that may run an impl outside that module's import closure (tc_init.initReachSummary), newest first. MODULE-QUALIFIED, not bare-name: one row per module id, each binding keyed by its name in that module. Read by an importing module's check (tc_init.importedReachOf, keyed by the import's definer) and by freezeModuleInterface (miInitReach); written by checkModuleFullDiags and applyModuleInterface
accOracleRef -- the exhaustiveness oracle's tables over the drive's accumulated data decls (accData), with the count of decls they cover; grown by the decls each later module appends. NOT a bare-name-keyed cross-module table in the sense this ratchet pins: it is a derived cache of accData, valid for one drive's append-only list and keyed by that list's length, and a ctor-name collision across modules resolves first-wins in append order exactly as buildOracle of the concatenation does (pinned by exhaust_test and tc_state_test). Fresh per drive (mintGraphCtx, thawInterface).
ALLOWLIST_EOF
)

driver_allowed=$(cat <<'ALLOWLIST_EOF'
effectDomains -- effect-label -> domain-param registry; driver-set-once preamble state, single writer
config -- the drive's `TcConfig`, an immutable record built once per drive by `graphPreamble` (`tcConfigOf`) after `populateEffectDomainsGraph`, because its IO join (`ioJoinAtoms`) reads the effect domains. Holds the IO join atoms, the profile name that keys the prelude memos, the digest (profile, flat flag, ownership) that keys the chain memo, and the stdlib ownership and flat-entry flag, all copied from the drive's `DriveInputs` argument. A field holding a whole record, replaced by that one writer; not keyed by name at all
declEnvsRef -- #1112 A-3.1: the whole-graph declaration ENVELOPE (stage K) -- the loader graph tagged with a module ordinal (prelude 0, then dependency-first), its module-id -> ordinal index, and the flattened decl list. Placed on GraphCtx beside the three graph*Ref peers above and under the IDENTICAL two-part conjunction they argue: (a) unconditional whole-value overwrite at BOTH Module-mode driver entries (checkModulesPreambleK, elaborateModules), AND (b) no reset point in between (mintGraphCtx mints it fresh at the drive's head, before both writes, and nothing resets it within the drive). Both halves are necessary here for the same F1 reason -- it is derived once from the whole graph and has no per-module re-seed path, so a CrossRun placement would silently empty it at mintGraphCtx. NOT a bare-name-keyed cross-module table in the sense this ratchet pins: the key is the loader module id, i.e. a SCOPE, and the value is that module own decls. A-3.2b (#1512) IS THE FIRST RETIREMENT: universeDataDecls -- #674`s positional overlay pool -- has LEFT cross_allowed above, and both its consumers (the dataEnv ctor overlay and checkModuleFullDiags` exhaust-oracle seed) now read deModules at the reader`s own ordinal through declEnvRowVisible/declEnvVisibleTo. HISTORY, kept because the rows below are still true of their own units -- A-3.1 carried no CE/IE/DataEnv contents; A-3.2a (#1112) added the DataEnv slice (deTypes/deCtorIdents/deRecordIdents/deFieldOwnerIdents/deAliases) but populates it SYNTACTICALLY (raw decls, no elaborated Scheme/RecordInfo/Mono) and retires or re-keys NO universe*/obUniv* row -- no load/store call, no overlay removed. CE/IE remain owed to A-3.3/A-3.4. Only deAllDecls was read AT A-3.2a (deData had no reader, and deImpls none either outside the temporary ieShadowCompare instrument) -- ⚠️ BOTH CLAUSES ARE HISTORY NOW AND ARE MARKED AS SUCH RATHER THAN DELETED, because the units below still argue against them: ieShadowCompare is GONE from the tree (comment mentions only; grep it) and deImpls has FOUR production readers -- ieUniverseAt (A-3.4 PR2, candidacy), ieRowsVisibleAt (A-3.5b, super-existence), and ieRowsAll/ieRowsOwnedBy (A-3.7, coherence); the ordinal filter declEnvVisibleAt had NO reader at all after A-3.2a -- that unit`s DataEnv construction reads deAllDecls directly, unfiltered, and calls neither declEnvsVisible nor declEnvVisibleAt. ⚠️ A-3.2b CHANGES THAT: declEnvVisibleAt now has a PRODUCTION reader, through declEnvVisibleTo (the SECOND, ratified visibility predicate -- ordinal AND publicity, deliberately two SEPARABLE conjuncts because A-3.6 deletes only the first while the second migrates to R per §3 L7) and declEnvRowVisible, on the overlay-pool walk. ⚠️ A-3.6 (#1558) did NOT delete the declEnvVisibleAt body -- it split the predicate and left this reader on the ordinal one. The publicity conjunct is likewise untouched and still migrates to R per §3 L7. ⚠️ A-3.4 PR2 GIVES IE ITS PRODUCTION READER TOO, so declEnvVisibleAt has a SECOND: ieSnapAt (the ordinal filter on IE, reached through the single read accessor ieUniverseAt) is called from checkBodyImpl`s Module arm, whose obligation universe and #1549 residual universe are both that projection, bound once as moduleImplUniv. ANCHOR ON THAT NAME, not on a line number and not on a predecessor: A-3.4 PR2 itself deleted ieTriplesUpTo, the fold this row named in its first draft, when ieUniverseAt stopped rebuilding the prefix per read and started SELECTING from the per-ordinal ieUnivSnaps -- so A-3.6`s deletion target is declEnvVisibleAt`s body as applied by ieSnapAt. ⚠️ A-3.6 (#1558) HAS LANDED AND IT WAS NOT A DELETION: the predicate SPLIT by owner ruling. ieSnapAt now reads ieCandidacyVisibleAt (unconditionally True -- graph-global instance candidacy, which is where A-3`s C4/I2 claim is cashed), while declEnvVisibleAt KEPT its ordinal body for every name-scoping reader. Anchor on both names. THE PROGRESS SIGNAL for the rest of A-3 is this row GROWING while cross_allowed above SHRINKS -- A-3.2a did NOT move that signal: it grew this row (DataEnv) but shrank nothing in cross_allowed, because it retired no universe* row. A-3.2b (#1512, absorbing #1319 unit 4) MOVED IT for the first time -- one row out of cross_allowed (universeDataDecls). It is a FIRST shrink, not a finished one. ⚠️ A-3.2b`s RESIDUAL, slice 1 of 3 (#1512, the 2026-08-12 adjudication comment), IS THE ARC`S THIRD SHRINK AND THE FIRST TO MAKE deAliases LIVE: universeAliasTable -- the per-module-grown cross-run copy of the type-ALIAS table, one of the five tables the loadDataUniverse/storeDataUniverse ladder marshalled -- has LEFT cross_allowed above and is DELETED from CrossRun, not merely unread. Its seed is now aliasUniverseAt cur declEnvsRef.deData.deAliases, a projection of stage K taken at the reader`s own ordinal, and the alias rows carry adOrd/adPub -- the two INPUTS declEnvVisibleTo takes, carried on the row rather than re-derived per read, because the alternative is a second whole-graph decl walk per module beside importedCtorTypeDecls. adPub is a CALL to publicDataDecl on the alias`s own decl, not a stored tyAliasPub -- the same predicate demPubDecls routes through, so the two publicity decisions in DeclEnvs cannot drift. ⚠️ THIS GIVES declEnvVisibleAt A THIRD PRODUCTION READER, aliasVisibleTo, AND A-3.6 MUST COUNT IT. aliasVisibleTo is THREE separately named conditions, deliberately not one fused test: (1) declEnvVisibleTo cur adOrd adPub -- both ratified conjuncts through the ONE predicate, nothing open-coded (this file prohibits that in four places); (2) adOrd != cur, the OWN-ROW EXCLUSION, which is STRUCTURAL not transitional and MUST SURVIVE A-3.6 -- appendDataUniverse is the LAST statement of a module`s arm, so the retired accumulator held ordinals 0..k-1 and never the reader`s own row, whose aliases (public AND private) arrive by the unchanged registerAllData ... prog0 route that conses them onto the working ref`s front; (3) not adAttrib, the attributed-alias drop, applied at the READ so deAliases stays a superset like its four sibling tables (the read-side shape #1512`s precondition comment requires of slice 3). Conditions 1 and 2 are today exactly the `<` the accumulator had (`<=` and `!=`). ⚠️ This used to add `under A-3.6 they reduce to adPub && adOrd != cur, the intended end state`, and the very next sentence retracts it -- A-3.6 split the predicate and edited none of the three conditions. The prediction is DELETED rather than left standing beside its own retraction. ⚠️ A-3.6 (#1558) deleted NO body and edited NONE of aliasVisibleTo`s three conditions -- the alias table is name-scoping and the split ruling left the whole name axis alone. All three stand. storeDataUniverse HAS NO ALIAS LINE ANY MORE -- deliberately not a dual write: keeping the store `for symmetry` would leave two answers to `which aliases can this module see`, and the copy would be the one silently carrying rejectCyclicAliases` per-module DELETIONS, which never reached the accumulator because appendDataUniverse reloads before it stores. That loud->silent hazard is pinned by the 1512-A32b/alias-cycle-importer leg of test/diff_compiler_check_cli_modules.sh, which requires the T-RECURSIVE-ALIAS diagnostic to name BOTH the declaring module and the importer. buildDataEnv now folds the per-module ROWS rather than the flattened deAllDecls, for the one reason IE always did -- the flat list carries no ordinal. Still remaining after this slice: the three load/store tables (universeRecordByName, universeFieldOwners, universeDataParamKinds -- the latter two are the residual`s slices 2 and 3) and universeDataEnv/universeCtorIdentsRef, the elaborated trio, which stay because their payload is ELABORATED (RecordInfo/Scheme) and the Step 0 ruling keeps K syntactic #1112 A-3.4 ADDS deImpls -- IE, the whole-graph impl registry: every impl in the graph with its full head, context and method table, plus an InstRef instance identity and the declaring module ordinal its visibility filters on. THE INTERFACE HALF IS IDENTITY-KEYED and mints no parallel scheme: ieInsertRow calls the SAME oblIfaceKeys the obligation-channel writer calls, which is TWO keys -- the identity key AND the bare-spelling compatibility leg -- so IE inherits the same-spelled-interface collapse #1438 pins, deliberately, and that drain is #1482`s not this unit`s (asserted, not merely admitted: a doctest at the IE builder shows both same-spelled rows in ONE bare bucket). The head half stays BARE by the #1317 T1 rule that re-keying it re-introduces the closed S0 #1277. NO IE KEY COMPONENT IS A METHOD NAME -- check 4 below enforces that mechanically, because a (method, tag)-keyed default registry here would rebuild #1265 in the new substrate; a method name is PAYLOAD (ieMethods) only. A-3.4 PR1 did NOT move the progress signal (zero readers); A-3.4 PR2 DID -- it flipped BOTH Module-arm consumers of the obligation impl universe onto ieUniverseAt and DELETED obUnivConcreteRef/obUnivHeadlessRef/obUnivIfaceTagsRef from CrossRun, which is why they are gone from cross_allowed above rather than merely unread. That is the arc`s SECOND shrink, immediately after A-3.2b`s first, and it is three rows to A-3.2b`s one. Its precondition #1508 (cmCheckWorker discarded its module id, so every user module on the checkModules driver arrived at ordinal 0) is CLOSED; a name-triggered control confirmed medaka check on a two-module project reaches the flipped read site carrying a real mid at a real ordinal, and the projection was measured EQUAL to the retired accumulator at whole-prefix granularity, on both Module drivers, before the flip #1557 A-3.5c GIVES CE ITS FIRST PRODUCTION READER and shrinks cross_allowed by one more row (universeIfaceParamKinds), landing immediately after A-3.2b residual 1 took universeAliasTable. DERIVE the count rather than reading one here -- sh test/registry_keying_ratchet.sh prints it, and it moved twice in one day: checkGradedImplTys reads ceSlotKindsAt -- the CE row at the reading module`s ordinal, indexed by slot -- instead of lookupReg (ifaceSlotKey o iface i) ModuleCtx.ifaceParamKindsRef, and BOTH the CrossRun cell and the ModuleCtx ref it marshalled are DELETED along with their writer (registerIfaceParamKinds/insertIfaceParamKinds/ifaceSlotKey), so loadDataUniverse/storeDataUniverse now marshal FOUR tables, not five -- if those two lists ever disagree in set or order that is a silent divergence, check them against each other. The same unit relocates TWO decl-time SCANS onto CE, through the SAME one ordinal predicate (declEnvVisibleAt -- ⚠️ the clause `so A-3.6 still has one body to delete` is retracted; A-3.6 split it and CE kept the ordinal side): checkPhantomMethods reads ceRowsOwnedBy (the reading module ALONE -- the set it was handed as a decl list) and checkInterfaceCycles reads ceRowsVisibleAt (the whole ordinal PREFIX -- the set accAll ++ accData ++ prog gave it). THE CYCLE WALK IS ALSO RE-KEYED and that is this unit`s deliberate acceptance delta, accepted by owner ruling on #1557: super edges are followed by IDENTITY (ceLookupAt over regKeyOfTab (ifaceTabKey superOrigin superHead)) and the done/path sets are keyed on regKeyRender, where both were bare-name scans of a decl list before, so two same-spelled interfaces in unrelated modules no longer collapse into one graph node. It rides a second, smaller widening: accAll/accData carry only publicDataDecls, so a PRIVATE interface of an earlier module was never a cycle ROOT and every CE row is -- at worst a duplicate report, never a new error class. ⚠️ THE FLAT ARM DOES NOT READ THIS FIELD: buildDeclEnvs runs only at the two Module-mode driver entries, so declEnvsRef is emptyDeclEnvs on every flat path and all FOUR relocated checks build single-module envs from their own decl list at ordinal 0 -- TWO env kinds, not one: flatClassEnvOf for the three CE readers and flatImplEnvOf for the two IE readers (checkSuperImpls since A-3.5b, checkCoherence since A-3.7), the latter built twice per seeded flat check, over userDecls and over prog, whose cost is deferred and unmeasured (classEnvHere`s Flat arm -- that binding was named gradedClassEnv until A-3.5a gave it a second consumer) -- reading the empty envelope there would have turned three live rejections into silent accepts on medaka check <one file>, which is a severity INCREASE, not a simplification. ⚠️ A-3.5a (#1557) HAS NOW LANDED and this row`s previous sentence was wrong in BOTH halves, so it is corrected rather than deleted: it said `A-3.5a and A-3.5b remain owed; both read IE`. A-3.5a does NOT read IE -- ruled 2026-08-12 (sprint DECISIONS RUN-018) on the derivation that iterating IE.ieRows would lose every T-INCOMPLETE-IMPL source location, because ImplRow deliberately carries no Loc, for zero gain. It is a CE-only unit: it retires universeIfaceRequiredRef (the arc`s next shrink, one row) by giving CeRow an 8th positional field, ceRowRequired -- requiredMethodNames methods, minted by classEnvRowsOf under the SAME regKeyOfTab (ifaceTabKey ifaceOrigin name) key insertIfaceRequired used -- read through ceRequiredAt, which routes through ceLookupAt and therefore through the ONE ordinal predicate. It ALSO unifies the two impl-completeness checkers into one: the Flat arm`s bare-name first-match scan (ifaceRequiredMethods) is DELETED, and that deletion -- not the Module arm, whose key does not move -- is the unit`s only genuine re-key. A-3.5b HAS SINCE LANDED (5efc8525) -- the sentence `A-3.5b remains owed` was FALSE from that commit and was carried here for a day; DERIVE its state, do not read it. It DOES read IE: checkSuperImpls binds ieRowsVisibleAt ONCE per whole-module check (O(rows) per call, and its consumer superRowExists runs per impl x super -- so binding it per super would be the A-3.4 PR2 quadratic again), and existence is decided by implRowMatchesSuper against the row`s own IfaceRef identity, never a bare spelling. ⚠️ THIS ROW`S POST-A-3.6 ENUMERATION OF WHO KEPT THE ORDINAL FILTER OMITTED IT, AND THE OMISSION WAS LOAD-BEARING: ieRowsVisibleAt was the ONE IE reader still on declEnvVisibleAt, so the enumeration read as if only NAME-scoping tables kept the filter -- i.e. as if the instance axis were entirely graph-global. It was not, and the gap was a MEASURED defect (repair-round finding SA-3): with impl Sub W in an earlier module and impl Sup W in a later one, a Sup W goal RESOLVED through ieCandidacyVisibleAt beside this check calling that same impl missing, and two import lines in a THIRD module decided which. ⚖️ RESOLVED by owner ruling (Val, 2026-08-12, sprint DECISIONS RUN-055): WIDEN the existence check. ieRowsVisibleAt now filters on ieCandidacyVisibleAt, the same predicate ieSnapAt takes, so BOTH IE reads are back on one predicate -- by widening this one, not by narrowing that one -- and declEnvVisibleAt has NO IE reader left at all, which is exactly the shape A-3.6`s split was taken to produce. Only the SCOPE moved: the supers still come from CE at the reading ordinal (ceLookupAt), the head test is superHeadCovers over ImplRow`s AST Tys (head variables rigid, a repeated row variable bound to one type, type constructors by spelling), and the table is still ieRows and never the buckets. Its honest cost, recorded rather than hidden: neither axis consults privacy or reachability, so a private or unreachable-subtree impl can now satisfy a super -- consistent with candidacy, which is the ruling, but not independently justified; both reads must narrow together if I5 ever does. Fixtures: the four SA-3 legs of test/diff_compiler_check_cli_modules.sh, of which (a) is the could-not-pass-before program every acceptance widening in this arc owes. ⚠️ A-3.2b SLICES 2+3 (#1512) ARE THE THIRD SHRINK, and the first to retire a table whose reader is not an accumulator consumer but the DATA-UNIVERSE SEED itself: universeFieldOwners and universeDataParamKinds are DELETED from CrossRun, loadDataUniverse/storeDataUniverse lose two of their cells here (DERIVE the survivors from those two function bodies -- a count in this sentence rots on contact: slice 1 and A-3.5c each remove another), and the per-module seed of fieldOwnersRef/dataParamKindsRef now comes from declEnvSeedDataUniverse -- ONE call site, ONE omLookup by loader module id, against two new DeclEnvs fields (deKindsBefore/deOwnersBefore) built by declEnvSeedChain. ANCHOR ON THOSE NAMES. 🚨 A-3.6 IMPLEMENTER, READ THE NEXT TWO SENTENCES -- an earlier draft of this row named declEnvSeedRows and told you the own-row exclusion `is m.demOrd == cur`, and BOTH were fabrications by the time it shipped: that function and that test do not exist anywhere in the tree. They described a FIRST CUT that folded the visible rows at every read and was replaced before merge, after CI measured it O(universe)-per-module (perf_scaling`s modules shape, typecheck TIME 0.299/0.675/1.872s over N=100/200/400, failing that shape`s climbing rule r2 > r1*1.15 && r2 > 2.45 while the ALLOC arm read a clean 2.24/2.42 -- compiler/AGENTS.md`s second rule verbatim). WHAT SHIPPED is a PREFIX CHAIN: declEnvSeedChain walks the ordinal-ascending rows once, stamping each row`s id with the accumulator as it stood BEFORE that row was folded in. So the own-row exclusion is STRUCTURAL (the omInsert precedes the fold), not a comparison -- there is no ordinal test to find, and A-3.6 does not disturb it. ⚠️ THE NEXT SENTENCE OF THIS ROW USED TO READ `What A-3.6 DOES edit here is the chain`s prefix sharing, which is where declEnvVisibleAt`s prefix shape is encoded: hand every row the FINAL accumulator.` THAT INSTRUCTION WAS A LIVE REGRESSION AND IS RETRACTED -- it contradicts the sentence immediately before it, which calls the own-row exclusion structural. A-3.6 (#1558) landed WITHOUT touching this chain: by owner ruling it SPLIT declEnvVisibleAt rather than deleting its body, introducing ieCandidacyVisibleAt for the INSTANCE-candidacy axis (ieSnapAt, and only ieSnapAt) while every NAME-scoping reader -- this seed, the alias table, the ctor overlay pool, the field-owner multimap, the data param-kind table, and both CE lookups -- kept the ordinal filter. The reason is DICT-SEMANTICS.md`s I5 boundary clause (I5`s price does not extend to NAMES) plus the MEASURED narrowing recorded at declEnvVisibleTo. The own-row exclusion is now asserted by four deSeedChainProbe doctests, verified to be the only assertions in typecheck.mdk that fire on the retracted edit. Each chain step still routes its PROJECTION through declEnvRowKindEntries/declEnvRowVisible read at the next reader`s ordinal (the publicity conjunct is constant over every cur > m.demOrd), so the projection stays defined once. ⚠️ THAT A FABRICATED SYMBOL SHIPPED IN THIS ROW IS ITSELF THE FINDING: check_agent_doc_symbols.sh scans AGENTS.md, .claude/**, docs/spec/*.md, and test/*.sh only for a backticked symbol on a line that also cites a compiler/stdlib/runtime source path -- a symbol with no path on its line, an unbackticked symbol, a glob, or a path on a neighbouring line is NOT caught, and this row is mostly such prose. Open as #1574; do not re-file. Because the cover is partial, grep the tree for every symbol you name in this row before committing it. The own-row rationale is unchanged and still load-bearing: a module registers its own decls directly via registerAllData prog0 immediately after the seed (and the retired accumulator never held the reader own row either, since appendDataUniverse runs at the END of a module arm), and seeding it twice would DOUBLE an owner key, which sits raw in the multimap (fieldOwnerNames dedupes on read, so it is a shape invariant, not an answer change). ⚠️ THE SAME DOUBLING NOW HAPPENS INSIDE appendDataUniverse and is documented at that function: loadDataUniverse no longer resets fieldOwnersRef, so registerAllData pubDecls re-registers this module`s public records over its own inference-time rows. Inert only because nothing reads the multimap between there and the next module mint. registerOpaqueParamKinds is GONE with the kind universe: its arms live on kindPublicDataDecl and it would otherwise be writing a ref nothing reads, which is the dual-write shape design law L1 removes. ⚠️ NEUTRAL, NOT A DRAIN, on the two residuals the deleted universeFieldOwners row recorded: the owner list is still bare-keyed and its candidate set is still every PUBLIC record in the visible prefix, so a record the importer has no import path to still votes -- #1216 (S0) and #1383 (S1) reproduce unchanged, and the type-REACHABILITY predicate that would fix them is still owed to a later unit. The seed is built from declEnvRowVisible over the per-module ROWS and deliberately NOT from deFieldOwnerIdents: that table is ordinal-free, so it cannot answer a visibility question, and it unwraps DAttrib where publicDataDecls does not -- reading it would have given an attributed record a field-owner vote it does not have today (T-AMBIGUOUS-FIELD on a program that compiles, an acceptance NARROWING). deFieldOwnerIdents therefore still has NO reader; what it uniquely states (two SAME-NAMED owners kept apart by identity) is owed to the unit that re-keys the owner list. Fixtures: check_module_fixtures/public_newtype_row_kind_import (the DNewtype arm, sibling of opaque_export_row_kind_import for the VisAbstract arm), check_module_fixtures/attributed_record_no_field_vote (the population guard), and private_record_no_field_vote -- which its own header called a FORWARD guard for `the next unit to point the field-owner table at DataEnv` and which this unit makes a live discriminator #1559 A-3.7 GIVES COHERENCE ITS FIRST STAGE-K SOURCE and is the FOURTH relocated decl-time check on this envelope -- the row it never had. checkCoherence`s input was a DECL LIST (the driver-staged USER decls); it is now a projection of IE`s rows through cohImplOfRow, taken as cohRowsOwnedBy cur (this module`s OWN rows, ieRowsOwnedBy; the prelude module owns none) and paired with cohPreludeRows (the prelude`s rows at ordinal 0), while the cross-module sweep globalCoherenceConflict takes cohRowsOf (ieRowsAll minus the prelude`s rows, whose pairs the per-module sweep owns and reports with a span) and takes NO ordinal at all. A program impl alpha-equal to a prelude impl is T-CONFLICTING-IMPL at the program impl (cohPreludeOverlapMsg), a strictly more specific one is coherent and wins, and an incomparable one is W-INCOMPARABLE-IMPLS naming the prelude`s impl as such (cohIncomparableMsg). The rows are read through ieRows and NEVER through the buckets -- ieInsertRow indexes every row under oblIfaceKeys, which is TWO keys, so a bucket walk sees each row twice AND pairs impls of two DIFFERENT interfaces that merely share a spelling, rebuilding #1438 in this substrate; only a keyless population can be scanned pairwise, and the IE block`s own doctests assert the collapse deliberately. cohSameIface is the interface-identity test that fix rests on (#1438`s false positive was a bare-spelling comparison), and cohScan`s two modes CohSweepOwn/CohSweepGlobal keep the per-module and whole-graph populations from being conflated. ⚠️ ITS SENTINEL ARM WAS SILENT AND IS NOW LOUD (repair-round finding SA-6): cohRowsOwnedBy at declEnvsOrdOf`s miss value (0 - 1) returns NO rows, so coherence checked NOTHING, silently, where the pre-A-3.7 decl-list walk was unconditional -- and the three CE-side members degrade the same way, making the whole runFinalChecks tail a silent accept. Unreachable from the three current drivers (two pass a literal 0; the Module entry passes declEnvsOrdOf over the very list buildDeclEnvs indexed), so this is a fail-direction fix and not a live bug -- ordinalSentinelGuard now pushes T-INTERNAL-ORDINAL there, which is the remedy declEnvsOrdOf`s own header prescribes (abstain loudly at the READER, never a sentinel meaning `everything`), asserted by ordinalIsSentinel`s doctests and by the SA-6 no-false-positive leg of test/diff_compiler_check_cli_modules.sh
abstractRecordTypesRef -- abstract (opaque) record TYPE names, seeded once over the whole module graph
argDispatchIdxByIdRef -- arg-position dispatch index table, seeded once over allDecls. MODULE-QUALIFIED, not bare-name: keyed ((IfaceRef, String), Int) -- the IfaceRef half carries irOrigin, the module-identity component. #1351 L5 CONTRACT DELETED its bare-name predecessor argDispatchIdxRef ("arg-position dispatch index list, seeded once over allDecls") and this row with it; the one use of that list that was a NAME SET rather than an index lookup (the prePassDictArg argNames) is now a pure local map fst (argDispatchIndices ...), no table. Read by argDispatchOf via dispatchIdxScoped
dictEligibleRef -- dict-eligible fn NAME list, module-path scratch set fresh per elaboration
dictEligibleSetRef -- dict-eligible fn NAME set, OrdMap mirror of dictEligibleRef for O(log) membership

promotionHarvestRef -- accumulated directly-promoted fn names across modules (#194 harvest)
mainSchemeRef -- the entry module inferred `main` scheme; last writer (dependency-order last) wins
markSetsRef -- ARCH E (marking on the schedule): the graph's mark sets (`markSetsOf` -- return-position / method-constrained / shadow / arg-dispatch name sets, the bare dict-name set, the unit list, and `msCoreShadowMap`, the definer-shadow map filtered to what core can name -- one fixed module, never a cross-module lookup), written once per Module-arm driver entry beside the three graph*Ref peers and under the SAME two-part conjunction (unconditional whole-value overwrite at both entries; no reset point on GraphCtx), read by `checkBodyImpl` to mark each module's binding groups as the schedule reaches them. NOT a bare-name-keyed cross-module table: it is name SETS derived from the whole graph's declaration heads, consumed as membership tests by the marker, never keyed by module and never looked up by a bare name across modules.
builtinExternNamesRef -- #2074 (FFI crossable-set guard, S-crossable-guard): the set of stdlib/runtime.mdk extern NAMES, recorded once by externSchemes (the catalog builder, whose eight call sites all pass runtimeDecls) and read by ffiIsBuiltinExternName. Not a bare-name-keyed CROSS-MODULE table in the sense this ratchet pins: it is a flat name SET over one fixed file's catalog, never a per-module map, and its only question is "does the extern catalog already own this exact name?" -- which is itself keyed on the bare name by construction (the extern catalog has one row per exact name, with no notion of which module declared it), so keying the mirror any other way would answer a DIFFERENT question than the one the emitter asks. Union-not-replace on write, so a driver that seeds the catalog more than once per process (medaka test runs several engines) cannot shrink the set a guard is reading. Process-lived: the mint takes this Ref from the interners (`Interners.externCatalog`, the catalog of the record installed last), so the union spans drives. NOTE: this entry was owed by S-crossable-guard and is added here by S-ffi-lowering, which found the ratchet red on the sprint branch.
typeErrorsSticky -- the sticky type-error flag: armed by every recorded type error (`recordTypeError`, the one funnel), read by `hadTypeErrors` to abort `build`/`run`, and by `requiresRouteWalkCut`. A Bool, not keyed by name at all. Per drive: `mintGraphCtx` starts it False, so an earlier drive's errors never arm a later drive. `checkGraphFinish` and `captureTypeErrors` roll it back around a drain
typeErrorsStickyDiags -- the diagnostics behind `typeErrorsSticky`, newest first, each tagged with the module it was recorded in (the module is payload, not a key; readers dedup per goal by module, code, location and text, `tcDiagGoalKey`). Same single writer, same per-drive lifetime and the same rollback pairing as the flag one row up; `driveGraphK` returns the drive's own list, in push order and deduplicated per goal, as the tree arm`s residual
ALLOWLIST_EOF
)

# `GraphCtx`'s two sub-record containers, its trace sink and its admitted map.  Each
# is set only by the installs (`mintGraphCtx`, the memo hits, the probes), never
# written through a `:=` on the field, so check 2's writer set leaves them out.
# `CrossRun`'s own fields are pinned by `cross_allowed` above; `GraphRun` is
# graph-lifetime solver state (counters, goal channels, cell arrays), not a table.
graphctx_container_allowed=$(cat <<'ALLOWLIST_EOF'
crossRun -- the `CrossRun` sub-record: the cross-module accumulators, fresh at every mint (`freshCrossRun`), pinned field by field by cross_allowed above
graphRun -- the `GraphRun` sub-record: the graph lineage and solver channels, started at every mint by `graphLineageRun` from the interners' lineage; keyed by nothing
trace -- the drive's `Option TraceSink`, the `diTrace` of its inputs, set at every mint by `mintGraphCtx`; `None` on every production drive, a test's sink otherwise; keyed by nothing
graphAdmittedMethodsRef -- module id -> the (dependency id, method name) pairs that `deAliasMethodImports` ADMITS for dispatch in that module without the program binding the bare name (every method of an alias-imported module; a member-aliased method whose alias the pass drops). Outer key is the loader module id, so it is a scope, not a bare-name table; inner pairs carry the supplying module. Built by `renameAliasedMethods`, the pass that synthesizes the admissions, and installed whole by the drive's mint (`mintGraphCtx`'s `admitted` argument; the two projection drives pass the empty map) before any module is seeded. Read by `importSeed` so the typechecker's import-ambiguity set (a name two BINDING imports supply, the resolver's `ambiguousSet` key) never counts an admission the resolver never saw; shadow cell I22 is the fixture that caught the version without it
ALLOWLIST_EOF
)

# #1112 A-3.4: THE THIRD AND FOURTH ALLOWLISTS -- the `DeclEnvs` BUNDLE ITSELF.
# Until A-3.4 this check pinned `CrossRun` and `DriverState` only, so `DeclEnvs`
# -- the bundle `declEnvsRef` merely POINTS AT -- had its field set pinned by
# NOTHING. That is the wrong side of the pointer: A-3's whole shape is universe*
# rows LEAVING CrossRun and their contents arriving inside `DeclEnvs`, so without
# these two lists each remaining A-3 unit would add a program-global table
# OUTSIDE the very field ratchet that exists for that shape, and the gap would
# widen per unit rather than being a one-off. A-3.2/A-3.3 add `CE`/`DataEnv`
# fields here; A-3.5/3.6/3.7 edit the reasons.
declenvs_allowed=$(cat <<'ALLOWLIST_EOF'
deModules -- the loader graph as ordinal-tagged module rows (prelude 0, then dependency-first). Not bare-name-keyed: the row key is the loader module id, i.e. a SCOPE
deOrdIndex -- module id -> ordinal index; the lookup `declEnvsOrdOf` uses, fail-CLOSED at -1
deDefiners -- RUN-XMOD-066: module id -> that module`s value exports, each mapped to (defining module, name at the definer). The WHOLE answer of `graphPubDefiners`, derived once per graph in `declEnvDefinerIndex` instead of re-walked per importer. KEY SCOPE, which is the thing this ratchet asks to be PROVEN: the key is the loader module id -- the SAME `demId` the deModules/deOrdIndex rows above are keyed by, and the same id `useModId` produces at the reader -- so it is a SCOPE, not a bare name, and two same-spelled bindings in unrelated modules land in DIFFERENT rows rather than colliding last-write-wins. Two graph positions cannot collide on it because `declEnvModulesFrom` mints exactly one row per loader module, and it cannot collide ACROSS graphs because this is a FIELD of the envelope, not a `GraphCtx` field: it is rebuilt whole by `buildDeclEnvs` at every write of declEnvsRef and is `omEmpty` in emptyDeclEnvs, so it has no reset point to forget -- deliberately NOT `mangledShadowMapRef`s pattern (RUN-XMOD-040), which is written once on the emit path with nothing invalidating it. LIVE: `graphPubDefiners` is a plain omLookup into it. WHY IT IS A TABLE AND NOT A WALK is the deKindsBefore rows story one gate over: the per-read recursion put `modules` typecheck TIME at 0.34/0.79/2.49s over N=100/200/400 and CI failed the climbing rule twice; the ALLOC arm SAW it here (net alloc +26/+97/+356 MB over base, growing 3.7x per doubling), and the table drops that to +1.9/+3.8/+7.5 MB, growing 2.0x -- linear. Row values are collapsed to one entry per local spelling (`firstRowPerName`), matching the first-match read every consumer already does and keeping a branching wildcard re-export DAG from making the ROW ITSELF Fibonacci-sized
deAmbigValues -- #1675: `deDefiners`s SIBLING, out of the SAME `declEnvDefinerIndex` fold (`buildDeclEnvs` computes `definers = declEnvDefinerIndex omEmpty omEmpty mods` once and takes `fst`/`snd` for the two fields, so they cannot disagree). KEY SCOPE is IDENTICAL to `deDefiners` above, proven the same way: the outer key is the loader module id (the same `demId` `deModules`/`deOrdIndex`/`deDefiners` are keyed by, and the same id `useModId` produces at the reader), so two same-spelled ambiguous-export sets in unrelated modules land in DIFFERENT rows. Row VALUE is `List (String, List String)` -- local name -> the (≥2) definer module ids that name resolves to when NOT collapsed to the first-match `deDefiners` keeps -- payload describing an ambiguity, not itself a second bare-name table. LIVE: `graphAmbigValues` is a plain omLookup into it, read by `reportAmbiguousImport`/`reportAmbiguousImports` (`checkBodyImpl`, right after its module mint) to reject an import of a name a dependency exports under two distinct definitions, before any of `deDefiners`'s first-match collapse can silently pick one
deAllDecls -- the flattened whole-graph decl list; the same list value each driver used to build inline as `coreDecls ++ flatMap snd modules`
deData -- #1112 A-3.2a: the `DataEnv` half of stage K -- an identity-keyed index over the RAW declarations (no elaborated Scheme/RecordInfo/Mono), built once from `deAllDecls`. CONSTRUCTION ONLY and NOT LIVE: nothing outside its own block populates or reads it. Allowlisted HERE, by A-3.4, rather than by the unit that added it -- A-3.2a landed `deData` while `DeclEnvs` was still pinned by NOTHING (check 1 covered only CrossRun and DriverState), and A-3.4 is the unit that extends the extraction to this record. That is the gap this extension exists to close, and its first act is to retro-pin a field that was already in the tree. ⚠️ Scope-of-key question deliberately left OPEN by A-3.2a and not settled here: `buildDataEnv` folds EVERY decl including private ones, making it a SUPERSET of what the live `universeDataEnv` (public-only) ever held -- harmless while nothing reads it, a real decision the moment something does. #2563 (S-ctor-ladder-rehome): deData.deCtorExports is the CONSTRUCTOR export index (module id -> the (ctor name, owning type name, declaring Ident) rows a module row CARRIES, re-exports folded dependency-first), re-homed here from the retired DriverState field graphCtorExportsRef beside its method peer deMethods.meExports. Outer key is the loader module id, a SCOPE; values are identity rows. Read by depExportsCtorIdent (the ctor and record scope ladders) and reexportedCtorDecls (the exhaust oracle)
deImpls -- #1112 A-3.4: the `IE` registry. Every impl in the graph with its full head, context and method table, plus an `InstRef` instance identity and the declaring module ordinal its visibility is filtered on. THE INTERFACE HALF IS IDENTITY-KEYED and mints no parallel scheme: `ieInsertRow` calls the SAME `oblIfaceKeys` the obligation-channel writer calls (identity key + the bare compatibility leg #1438 still rides on), and the head half stays BARE by the #1317 T1 rule that re-keying it re-introduces the closed S0 #1277. NO KEY COMPONENT IS A METHOD NAME -- check 4 below enforces that mechanically, because a (method, tag)-keyed default registry here would rebuild #1265 in the new substrate; a method name is PAYLOAD (`ieMethods`) only. LIVE SINCE A-3.4 PR2 -- this is now the SINGLE answer to "what impls exist" on the Module path: checkBodyImpl`s Module arm binds `ieUniverseAt (declEnvsOrdOf mid envs) envs.deImpls` ONCE as moduleImplUniv and both its consumers read it -- the end-of-body obligation universe and #1549`s residualUnivRef -- and the three obUniv* accumulators that used to answer BOTH are DELETED from CrossRun (not left unread -- two written copies of one table is exactly the divergence design law L1 removes). That is this unit`s cross_allowed shrink, the progress signal this row was waiting to produce. `ieInst`/`InstRef` ACQUIRED ITS FIRST JUDGMENT READER IN A-3.7 (#1559): coherence`s input is now a projection of these rows (`cohImplOfRow`), and it takes the owning module id from `instRefMid (ieRowInst r)` -- the id both sweeps report a cross-module conflict with. `ieMethods` is STILL payload-only and its named consumer is A-3.5, not A-3.7/B-2: coherence compares (interface, head) and has no use for a method-name list. See `implDeclFacts` own note -- if A-3.5a is descoped, the field has no consumer at all and should be dropped rather than carried
deIfaces -- #1519 (ARCH A-3.3): the `CE` registry. Interfaces with declared parameter kinds, method schemes (raw Ty, unelaborated -- same Step 0 ruling deData rests on), superclass predicates. Keyed by interface IDENTITY (RegKey via ifaceTabKey/regKeyOfTab), one row per declaration, so two same-spelled interfaces in unrelated modules get DISTINCT rows rather than a last-write-wins collapse -- the doctests at the CE block assert this directly on a two-module same-spelled-interface corpus mirroring ieProbeEnv. EXCLUDES universeMethodDispatchIdxByIdRef -- lifted bare and unchanged, never keyed here (#1354s method-namespace unit, OPEN, owns it). ZERO READERS: construction only, same bar as deData/deImpls
deMethods -- #2563: the METHOD namespace, keyed by declaration IDENTITY. meByName maps a method spelling to EVERY declaration of it (one row per `mkIdent NsMethod ifaceOrigin mname` Ident, with the declaring ordinal), so two same-spelled methods in unrelated modules stay two rows; which one a module means is decided per (reading module, spelling) at the READ, through declEnvVisibleAt and the own/import ladder (`methodScopeAt`), never by a bare-name last-write-wins map. meExports / meIfaceExports are keyed by the loader MODULE ID (a scope): what that module`s row carries, re-exports folded dependency-first. Replaces CrossRun`s universeMethodIfaceParamsRef/universeMethodIdentsRef/universeMethodCollidedRef and DriverState`s graphMethodExportsRef/graphIfaceMethodsRef
deKindsBefore -- #1512 A-3.2b slices 2+3: module id -> the KIND-public entries of every STRICTLY EARLIER row, highest ordinal FIRST. This is the seed `loadDataUniverse` used to copy out of the retired crossRun.universeDataParamKinds. NOT a new bare-name-keyed cross-module table in the sense this ratchet pins: the OUTER key is the loader module id (a SCOPE) and the VALUES are `tyTabKey`-keyed, identity-bearing since A-2.3. It is a PREFIX CHAIN, not a per-read fold, and that is MEASURED not stylistic: the per-read version put the `modules` shape typecheck TIME at 0.299s/0.675s/1.872s over N=100/200/400 (perf_scaling`s climbing rule, r2 > r1*1.15 && r2 > 2.45) while the ALLOC arm read a clean 2.24/2.42 -- the exact blind spot compiler/AGENTS.md`s second rule names. A-3.6 (#1558) DID NOT EDIT THE CHAIN, and this row used to instruct it to `hand every row the FINAL accumulator in declEnvSeedChain`. DO NOT DO THAT -- it destroys the own-row exclusion the declEnvsRef row above calls structural and mandatory, doubling an owner key in the raw multimap. It is also moot: A-3.6 SPLIT the visibility predicate rather than deleting it (owner ruling, 2026-08-12) and flipped the INSTANCE axis only, via a new ieCandidacyVisibleAt; this seed is a name/data-scoping table and keeps its prefix rule. The exclusion is now PINNED by the deSeedChainProbe doctests in typecheck.mdk
deNameIndexBefore -- #2158: module id -> the per-parameter BARE-NAME entries of every STRICTLY EARLIER row, highest ordinal FIRST. The FOURTH structural twin of deKindsBefore, built by declEnvSeedChain`s third accumulator (`nacc`/`nm`) from the SAME declEnvVisibleTo/kindPublicDataDecl projection over the SAME per-module rows, and read by the SAME declEnvSeedDataUniverse in one omLookup. KEY SCOPE, the thing this ratchet asks to be PROVEN, is deKindsBefore`s verbatim: the OUTER key is the loader module id (a SCOPE -- the same demId deModules/deOrdIndex are keyed by), so two same-spelled data types in unrelated modules land in DIFFERENT rows rather than colliding last-write-wins. UNLIKE deKindsBefore/dePolaritiesBefore/deAtomsBefore, whose VALUES are `tyTabKey`-keyed and identity-bearing, this row`s VALUE is `OrdMap Unit` -- a plain bare-NAME membership set (`tabKeyName`s of the same entries, not the entries themselves), because its one reader asks a bare-name question and nothing finer. It cannot collide across graphs because it is a FIELD of the envelope rebuilt whole by buildDeclEnvs and omEmpty in emptyDeclEnvs. It is a PREFIX CHAIN for deKindsBefore`s measured reason: the per-module REBUILD this shipped as first put the `modules` shape typecheck r2 at 2.499-2.500 against the 2.45 ceiling (fixed by e4ac41c0, this sprint`s own review round), where the chain read costs one omLookup instead. It does NOT read its own accumulator while building -- it shares `kents` with the kind half and folds it via `omFromNames`, matching deKindsBefore`s/deOwnersBefore`s WRITE-ONLY framing (insert and forget), not dePolaritiesBefore`s "reads its own accumulator" shape -- see declEnvSeedChain`s own header comment for the argument in full. LIVE: read by declEnvSeedDataUniverse into ModuleCells.dataParamNameIndexRef, consumed by noImplHintFor`s omHasKey to withhold a no-impl hint when the type is merely out of scope rather than truly impl-less
dePolaritiesBefore -- #1119 D-2 (#1098, #1121): module id -> the per-parameter VARIANCE entries of every STRICTLY EARLIER row, highest ordinal FIRST. The exact structural twin of deKindsBefore two rows up, built by declEnvPolarityChain from the SAME declEnvVisibleTo/kindPublicDataDecl projection over the SAME per-module rows, and read by the SAME declEnvSeedDataUniverse in one omLookup. KEY SCOPE, the thing this ratchet asks to be PROVEN, is deKindsBefore`s verbatim: the OUTER key is the loader module id (a SCOPE -- the same demId deModules/deOrdIndex are keyed by), and the VALUES are `tyTabKey`-keyed, identity-bearing since A-2.3, so two same-spelled data types in unrelated modules get DISTINCT keys rather than a last-write-wins collapse. It cannot collide across graphs because it is a FIELD of the envelope rebuilt whole by buildDeclEnvs and omEmpty in emptyDeclEnvs. It is a PREFIX CHAIN for deKindsBefore`s measured reason (a per-read fold over the graph is the O(modules x universe) term that gate caught), and it keeps the own-row exclusion for the same structural reason. ⚠️ ONE DELIBERATE DIFFERENCE FROM deKindsBefore, and it is why this is a separate walk rather than a third accumulator threaded through declEnvSeedChain: this chain READS ITS OWN ACCUMULATOR while building it (`data Cell a = MkCell (Ref a)` composes with `Ref`s recorded polarity; a cross-module `data W a = MkW (Cell a)` composes with a row an earlier module contributed), whereas declEnvSeedChain`s two accumulators are write-only. A head not yet in the accumulator reads the lenient PCo default, which can only fail to tighten -- never reject a program the base accepted. LIVE: read by declEnvSeedDataUniverse into ModuleCells.dataParamPolarityRef, consumed by unifyN`s TApp arm through paramPolaritiesOf
deOwnersBefore -- #1512 A-3.2b slice 3: the field-owner peer of the row above, same chain, same one-omLookup read -- module id -> field name -> owning registry keys, for every strictly earlier row. Replaces crossRun.universeFieldOwners. STILL BARE-KEYED IN THE VALUE and deliberately so: the retirement is NEUTRAL, same population (the demPubDecls projection of the visible prefix) and same keys, so #1216 (S0) and #1383 (S1) reproduce unchanged and the type-REACHABILITY predicate that would fix them is owed to a later unit. Built from declEnvRowVisible over the per-module ROWS and NOT from deData.deFieldOwnerIdents: that table is ordinal-free so it cannot answer a visibility question, and it unwraps DAttrib where publicDataDecls does not -- reading it would give an attributed record a field-owner vote it does not have today, an acceptance NARROWING (#1586 is inherited here, not drained)
deAtomsBefore -- #2110 fix-round S2-1: module id -> the per-parameter ATOM-GUARANTEE entries of every STRICTLY EARLIER row, highest ordinal FIRST. The THIRD structural twin of deKindsBefore, built by declEnvRowAtomsChain from the SAME declEnvVisibleTo/kindPublicDataDecl projection over the SAME per-module rows, and read by the SAME declEnvSeedDataUniverse in one omLookup. KEY SCOPE, the thing this ratchet asks to be PROVEN, is deKindsBefore`s verbatim: the OUTER key is the loader module id (a SCOPE -- the same demId deModules/deOrdIndex are keyed by), and the VALUES are `tyTabKey`-keyed, identity-bearing since A-2.3, so two same-spelled data types in unrelated modules get DISTINCT keys rather than a last-write-wins collapse. It cannot collide across graphs because it is a FIELD of the envelope rebuilt whole by buildDeclEnvs and omEmpty in emptyDeclEnvs. It is a PREFIX CHAIN for deKindsBefore`s measured reason, and it keeps the own-row exclusion for the same structural reason. ⚠️ TWO DELIBERATE DIFFERENCES FROM dePolaritiesBefore two rows up. (1) It does NOT read its own accumulator: inferParamRowAtoms composes with nothing -- an occurrence of the parameter reached through another type`s application spine contributes the EMPTY atom list by construction -- so there is no fixpoint and no threaded table, and each entry is a function of its own declaration alone. (2) Because of (1) it may PRE-filter for publicity (the shape declEnvRowKindEntries uses) rather than post-filtering the way #2112 forced the variance chain to: filtering the input and filtering the output are the same set here. If this table ever grows a composing arm, that filter must move to the output. WHY IT EXISTS AT ALL: #2110 shipped this table with NO chain, on a comment claiming it accumulated across the modules of one run. It does not -- an entry written while checking one module is not visible to an importer -- so an ABSTRACTLY exported wrapper (`export data Slot e = Slot (Unit -> <Stdout | e> Unit)`) had no row at the importer, paramRowAtomsOf missed, and a relay the defining module accepts verbatim was REJECTED across the boundary. A miss is fail-LOUD (an absent row reads as `no guarantee`, the pre-#2110 over-rejection), never a launder. LIVE: read by declEnvSeedDataUniverse into ModuleCells.dataParamRowAtomsRef, consumed through paramRowAtomsOf; pinned by test/check_module_fixtures/xmod_abstract_wrapper_row_atoms
deOwnerModules -- #1597: field-owner KEY -> the module ids that declare it. GRAPH-GLOBAL (the same value for every reader), NOT keyed by reading module -- safety does not come from the key here. The VALUE is a union: every module id that declares a given field-owner key, across the whole graph. Visibility is decided at the READ instead, existentially, via deReach's per-reading-module transitive closure (fieldOwnerReachFilter) -- a miss there falls back to "filter nothing," never to an unsafe accept, and the owner check overall is documented fail-CLOSED (`declEnvSeedDataUniverse`'s own comment, typecheck.mdk: "OWNERS -- fail-CLOSED, loud. Zero owners... REJECTS; it cannot silently accept")
deReach -- #1597: module id -> its transitive `DUse` closure (itself + the prelude included). Keyed by the READING module id -- a genuine scope, unlike deOwnerModules above -- so declEnvSeedDataUniverse's per-reader fieldOwnerReachRef lookup answers "what can THIS module see" rather than a graph-global union
deOverlayIdx -- a type or constructor NAME -> every pool decl declaring it under that name, as OverlayHit rows (the decl, its DeclEnvModule row, its publicity) in pool order. KEY SCOPE: the key is a bare spelling, but the value is a LIST, never a last-write-wins slot -- two same-spelled declarations in unrelated modules are two hits in one bucket, each carrying its own row (demId, demOrd) and its decl`s dataOrigin, so nothing collides. Its one reader, findOverlayDecl (tc_module.mdk), filters each hit by the reader`s ordinal visibility (overlayHitVisible, the per-decl form of declEnvRowVisible) and picks owned candidates by declaration identity (declOwnedBy), exactly as the whole-pool walk it replaces did; tc_module_test pins the two equal. It cannot collide across graphs because it is a FIELD of the envelope rebuilt whole by buildDeclEnvs (from the same rows as deModules) and omEmpty in emptyDeclEnvs. It exists because the walk ran once per named import member of every module over the whole pool, the O(modules x universe) term (archive/perf/2026-11-11-duplicate-work-overlay-provenance.3HjjoU)
ALLOWLIST_EOF
)

declenvmodule_allowed=$(cat <<'ALLOWLIST_EOF'
demOrd -- this module`s ordinal; 0 = the prelude
demId -- the loader module id (the SCOPE the two rows above are keyed by)
demDecls -- this module`s own decls, UNFILTERED (K is the whole graph; visibility is a predicate at the READ -- see declEnvVisibleTo)
demPubDecls -- #1512 A-3.2b: `publicDataDecls demDecls`, a MEMO of the publicity conjunct of declEnvVisibleTo, not a filtered population -- demDecls above still holds the row whole. Evaluated once per module in `declEnvModule` (the single constructor, so the two cannot drift) because the alternative is a per-decl publicity test inside a walk that runs once per ctor-naming import member of every module, i.e. an O(modules x universe) term
demKindEntries -- #1512 A-3.2b slices 2+3: the KIND-public projection`s ENTRIES ((TabKey, List Kind) pairs), the SAME memo discipline as demPubDecls one row up and for the same reason -- demDecls still holds the row whole. It is a THIRD projection, not a widening of demPubDecls: what a module published to the RETIRED universeDataParamKinds was publicDataDecls (whose only kind-bearing arm is DData VisPublic) PLUS a kinds-only pass over DData VisAbstract and DNewtype newtypePub -- decls publicDataDecl REJECTS -- so reusing demPubDecls here would have LOST an opaque type param kinds cross-module, which is #804/#1028 exactly. The predicate is kindPublicDataDecl, a PEER of publicDataDecl sitting beside it; the read is declEnvRowKindEntries, composed from the SAME declEnvVisibleTo as declEnvRowVisible. ⚠️ This used to end `so A-3.6 stays a one-body deletion`; A-3.6 split the predicate instead and this reader kept the ordinal one. ENTRIES rather than decls because inferParamKinds is pure and this runs it ONCE PER DECL for the whole run instead of once per (decl, reading module). NO DAttrib arm, deliberately: registerData has none either (#1586, S0) and a retirement whose bar is neutrality inherits that gap rather than draining it
demSiblingOrd -- the ordinal of this row`s test sibling (`None` when it has none). KEY SCOPE: one Int on the row of the module that IS the subject (the same demId scope as the fields above), set by withSiblingOrd from the graph`s `SiblingPair`s, so two same-spelled modules in unrelated directories carry their own ordinals and nothing is graph-global. It widens visibility for exactly one reader (declEnvSiblingSees: demSiblingOrd == Some cur) and is bounded by the ordinal conjunct, so the sibling sees its subject`s row whole and no other module does
ALLOWLIST_EOF
)

cross_expected=$(printf '%s\n' "$cross_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)
# Fields minted by thawInterface (types.prelude_interface) as a record-literal field and never
# assigned afterwards: check 2 requires an assignment for every other CrossRun field.
cross_mint_only='coreSchemeObligationsRef'
cross_write_expected=$(printf '%s\n' "$cross_expected" | LC_ALL=C grep -vxF "$cross_mint_only")
driver_expected=$(printf '%s\n' "$driver_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)
graphctx_expected=$(printf '%s\n%s\n' "$driver_allowed" "$graphctx_container_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)
declenvs_expected=$(printf '%s\n' "$declenvs_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)
declenvmodule_expected=$(printf '%s\n' "$declenvmodule_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)

cross_actual=$(sed -n '/^public export data CrossRun = CrossRun {$/,/^}$/p' "$TCT" \
  | strip_comments \
  | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*:.*/\1/' \
  | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' \
  | LC_ALL=C sort)
driver_actual=$(sed -n '/^public export data GraphCtx = GraphCtx {$/,/^}$/p' "$TCT" \
  | strip_comments \
  | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*:.*/\1/' \
  | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' \
  | LC_ALL=C sort)

declenvs_actual=$(sed -n '/^public export data DeclEnvs = DeclEnvs {$/,/^}$/p' "$TCT" \
  | strip_comments \
  | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*:.*/\1/' \
  | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' \
  | LC_ALL=C sort)
declenvmodule_actual=$(sed -n '/^public export data DeclEnvModule = DeclEnvModule {$/,/^}$/p' "$TCT" \
  | strip_comments \
  | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*:.*/\1/' \
  | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' \
  | LC_ALL=C sort)

cross_n=$(printf '%s\n' "$cross_actual" | grep -c .)
driver_n=$(printf '%s\n' "$driver_actual" | grep -c .)
declenvs_n=$(printf '%s\n' "$declenvs_actual" | grep -c .)
declenvmodule_n=$(printf '%s\n' "$declenvmodule_actual" | grep -c .)
if [ "$cross_n" -eq 0 ] || [ "$driver_n" -eq 0 ]; then
  echo "FAIL: check 1 extracted ZERO fields from CrossRun ($cross_n) or GraphCtx"
  echo "  ($driver_n). Either record was renamed/reshaped and the sed range markers"
  echo "  ('data CrossRun = CrossRun {' / 'data GraphCtx = GraphCtx {') no longer match, or"
  echo "  this check just validated nothing. Update the range markers -- do NOT"
  echo "  treat a zero extraction as a pass."
  exit 1
fi
# Same fail-closed rule for the two A-3 bundle records. A zero extraction here is
# a BROKEN DELIMITER, never an empty answer -- and it is the likelier failure of
# the two, because #829 can flip a record's header between the one-line
# `data X = X {` form these ranges match and the two-line `data X =` / `| X {`
# form they do not.
if [ "$declenvs_n" -eq 0 ] || [ "$declenvmodule_n" -eq 0 ]; then
  echo "FAIL: check 1 extracted ZERO fields from DeclEnvs ($declenvs_n) or"
  echo "  DeclEnvModule ($declenvmodule_n). Either record was renamed/reshaped and"
  echo "  the sed range markers ('data DeclEnvs = DeclEnvs {' /"
  echo "  'data DeclEnvModule = DeclEnvModule {') no longer match -- note that"
  echo "  losing a record's last interior comment flips its header to the two-line"
  echo "  form, which these ranges do NOT match -- or this check just validated"
  echo "  nothing. Update the range markers -- do NOT treat a zero extraction as a"
  echo "  pass."
  exit 1
fi

if [ "$cross_actual" != "$cross_expected" ]; then
  echo "FAIL: CrossRun's field set changed."
  echo "  allowed:"
  printf '%s\n' "$cross_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$cross_actual" | sed 's/^/    /'
  echo "  A field added to CrossRun without review is a new program-global"
  echo "  cross-module accumulator nobody graded for bare-name-keying risk."
  echo "  REMEDY: add the field to cross_allowed above with a one-line reason,"
  echo "  and say in the PR whether it is bare-name-keyed (the thing #1111"
  echo "  re-keys) or already module-qualified -- never widen this check."
  exit 1
fi
if [ "$driver_actual" != "$graphctx_expected" ]; then
  echo "FAIL: GraphCtx's field set changed."
  echo "  allowed:"
  printf '%s\n' "$graphctx_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$driver_actual" | sed 's/^/    /'
  echo "  REMEDY: add the field to driver_allowed (or, for a sub-record container,"
  echo "  graphctx_container_allowed) above with a one-line reason --"
  echo "  never widen this check."
  exit 1
fi
if [ "$declenvs_actual" != "$declenvs_expected" ]; then
  echo "FAIL: DeclEnvs' field set changed."
  echo "  allowed:"
  printf '%s\n' "$declenvs_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$declenvs_actual" | sed 's/^/    /'
  echo "  DeclEnvs is stage K's whole-graph environment bundle: a field added here"
  echo "  is a new PROGRAM-GLOBAL table, the shape AGENTS.md names as the most"
  echo "  expensive in this tree. REMEDY: add it to declenvs_allowed above with a"
  echo "  reason that PROVES its key's scope (what stops two same-spelled"
  echo "  declarations in unrelated modules from colliding) -- never widen this"
  echo "  check."
  exit 1
fi
if [ "$declenvmodule_actual" != "$declenvmodule_expected" ]; then
  echo "FAIL: DeclEnvModule's field set changed."
  echo "  allowed:"
  printf '%s\n' "$declenvmodule_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$declenvmodule_actual" | sed 's/^/    /'
  echo "  REMEDY: add the field to declenvmodule_allowed above with a one-line"
  echo "  reason -- never widen this check."
  exit 1
fi
echo "  ok: $cross_n CrossRun field(s), $driver_n GraphCtx field(s), $declenvs_n DeclEnvs field(s), $declenvmodule_n DeclEnvModule field(s), no new bundle field"

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 2 — the cross-module WRITER ratchet (load-bearing)
# ═══════════════════════════════════════════════════════════════════════════
# Pins the exact SET of `CrossRun` and `GraphCtx` fields assigned anywhere in the
# compiler, under BOTH spellings -- `setRef <path>.<field>` and `<path>.<field> :=`
# (`assigned_fields` above) -- whatever the receiver.  The graph record is a value
# since the shim cell was deleted: a writer reaches it as `gctx`, `mctx.mcGraph`,
# `dyn.dcModule.mcGraph`, `prev.mcGraph`, `(envFor mctx).teDyn.dcModule.mcGraph`, ...,
# and no receiver pattern names them all, so the extraction keys on the FIELD.
# Every `CrossRun` field and every `GraphCtx` field of `driver_allowed` IS written
# somewhere; the `GraphCtx` fields of `graphctx_container_allowed` are set only at
# the mint (or are not `Ref`s) and must stay unwritten.  A first write to one of
# those, or the loss of the last write to a pinned field, turns this red.
#
# The extraction cannot tell `gctx.items :=` from `w.items :=` (`Windowed`), so it
# is sound only while no other record of the compiler declares a field named like a
# `CrossRun` or `GraphCtx` field: the collision half below fails on one.
#
# What it does NOT guard: a new write site to a field that is already pinned (the
# pin is per field, not per site), a write through an alias (`let r = gctx.<field>`
# then `r := v`), and a write spelled any other way than the two forms above.
echo "checking #1111 CrossRun / GraphCtx writer ratchet (setRef + :=, receiver-independent) ..."

crossrun_tmp="${TMPDIR:-/tmp}/crossrun_fields.$$"
graphctx_tmp="${TMPDIR:-/tmp}/graphctx_fields.$$"
printf '%s\n' "$cross_actual" > "$crossrun_tmp"
printf '%s\n' "$driver_actual" > "$graphctx_tmp"
# shellcheck disable=SC2086
graph_assigned=$(assigned_fields $compiler_files)
cross_write_actual=$(printf '%s\n' "$graph_assigned" | LC_ALL=C comm -12 - "$crossrun_tmp")
driver_write_actual=$(printf '%s\n' "$graph_assigned" | LC_ALL=C comm -12 - "$graphctx_tmp")

cross_write_n=$(printf '%s\n' "$cross_write_actual" | grep -c .)
driver_write_n=$(printf '%s\n' "$driver_write_actual" | grep -c .)
if [ "$cross_write_n" -eq 0 ] || [ "$driver_write_n" -eq 0 ]; then
  rm -f "$crossrun_tmp" "$graphctx_tmp"
  echo "FAIL: check 2 found ZERO assigned CrossRun fields ($cross_write_n) or GraphCtx"
  echo "  fields ($driver_write_n). The assignment spelling changed (\`.<field> :=\` /"
  echo "  \`setRef <path>.<field>\`) or this check validated nothing. Do not treat a"
  echo "  zero extraction as a pass."
  exit 1
fi

if [ "$cross_write_actual" != "$cross_write_expected" ]; then
  rm -f "$crossrun_tmp" "$graphctx_tmp"
  echo "FAIL: the set of assigned CrossRun fields changed."
  echo "  allowed:"
  printf '%s\n' "$cross_write_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$cross_write_actual" | sed 's/^/    /'
  echo "  REMEDY WHEN THIS FIRES: a CrossRun field lost its last writer, or a new"
  echo "  field (check 1 owes it a row) has none yet. Say in the PR who writes it --"
  echo "  never widen the extraction patterns."
  exit 1
fi
if [ "$driver_write_actual" != "$driver_expected" ]; then
  rm -f "$crossrun_tmp" "$graphctx_tmp"
  echo "FAIL: the set of assigned GraphCtx fields changed."
  echo "  allowed (driver_allowed):"
  printf '%s\n' "$driver_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$driver_write_actual" | sed 's/^/    /'
  echo "  REMEDY WHEN THIS FIRES: a field of graphctx_container_allowed (set only at the"
  echo "  mint) gained a writer, or a driver_allowed field lost its last one. Move the"
  echo "  field's row between the two allowlists and justify it in the PR -- never"
  echo "  widen the extraction patterns."
  exit 1
fi

# shellcheck disable=SC2086
graph_other_names=$(record_field_names_except 'CrossRun|GraphCtx' $compiler_files)
graph_other_n=$(printf '%s\n' "$graph_other_names" | grep -c .)
if [ "$graph_other_n" -eq 0 ]; then
  rm -f "$crossrun_tmp" "$graphctx_tmp"
  echo "FAIL: check 2 extracted ZERO field names from the other records of the compiler"
  echo "  (the collision test would be vacuous). The record declaration forms changed."
  exit 1
fi
graph_other_tmp="${TMPDIR:-/tmp}/graph_other_names.$$"
printf '%s\n' "$graph_other_names" > "$graph_other_tmp"
graph_collisions=$(LC_ALL=C sort -u "$crossrun_tmp" "$graphctx_tmp" \
  | LC_ALL=C comm -12 - "$graph_other_tmp")
rm -f "$crossrun_tmp" "$graphctx_tmp" "$graph_other_tmp"
if [ -n "$graph_collisions" ]; then
  echo "FAIL: CrossRun / GraphCtx field name(s) also declared as a field of another record:"
  printf '%s\n' "$graph_collisions" | sed 's/^/    /'
  echo "  The writer extraction above is receiver-independent, so a write to the other"
  echo "  record's field (\`w.items :=\`) would count as a graph-record write. REMEDY:"
  echo "  rename one of the fields -- the extraction cannot tell the receivers apart."
  exit 1
fi
echo "  ok: $cross_write_n CrossRun field(s) and $driver_write_n GraphCtx field(s) assigned (of $(printf '%s\n' "$graph_assigned" | grep -c .) assigned field name(s) in the compiler), no rogue writer, no field name shared with another record ($graph_other_n checked)"

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 3 — the engine frame ratchet (TWO parallel module-state builders)
# ═══════════════════════════════════════════════════════════════════════════
# There are two state builders: buildRootModuleStateWith
# (compiler/eval/eval.mdk) and cevalModules (compiler/ir/core_ir_eval.mdk).
# evalModulesWith and the two root-environment APIs are intentionally wrappers
# over the shared builder, so they must forward their original inputs once and must not grow a
# second frame initialization. This check turns both requirements into a gate:
# each builder seeds the SAME four operations (the ctorToTypeRef seed,
# installDispatchTables dispositions allDecls, collectCtors allDecls -> globalNames, and the
# globalCells construction). A fix absent from any builder is the recurring
# P0-9 shape; copied initialization in a wrapper recreates the parallel-driver
# drift the shared builder was introduced to prevent.
echo "checking #1111 two-way engine module-state builder parity ..."

ceval_body=$(body_of "$CIE" '^cevalModules facts preludeDecls0 modules0 =')
withA_body=$(body_of "$EV" '^evalModulesWith facts extraExterns preludeDecls modules =')
root_builder_body=$(body_of "$EV" '^buildRootModuleStateWith facts extraExterns preludeDecls0 modules0 =')
root_env_body=$(body_of "$EV" '^evalModulesRootEnvFacts facts extraExterns preludeDecls modules =')
root_eval_env_body=$(body_of "$EV" '^evalModulesRootEvalEnvFacts facts extraExterns preludeDecls modules =')

frame_check() {
  # $1 = driver label, $2 = body text
  label="$1"
  body="$2"
  n=0
  for marker in \
    'ctorToTypeRef := buildCtorToType allDecls' \
    'installDispatchTables dispositions allDecls' \
    'collectCtors allDecls' \
    'let globalCells = map (n => (n, Ref VUnit)) globalNames'
  do
    c=$(printf '%s\n' "$body" | grep -Fc "$marker")
    if [ "$c" -ne 1 ]; then
      echo "FAIL: $label does not seed its frame with exactly one occurrence of:"
      echo "    $marker"
      echo "  (found $c). This is the P0-9 shape: a frame-seeding fix landed in"
      echo "  one module driver and not this one. Add the missing operation to"
      echo "  $label in LOCKSTEP with the other two drivers -- do NOT relax this"
      echo "  check's marker list instead."
      exit 1
    fi
    n=$((n + c))
  done
  echo "  ok: $label seeds all 4 frame operations"
  return 0
}

frame_check "cevalModules (core_ir_eval.mdk)" "$ceval_body"
frame_check "buildRootModuleStateWith (eval.mdk)" "$root_builder_body"

root_wrapper_check() {
  # $1 = wrapper label, $2 = body text, $3 = final root-env constructor
  label="$1"
  body="$2"
  final="$3"
  code=$(printf '%s\n' "$body" | strip_comments)
  delegates=$(printf '%s\n' "$code" | grep -Fc 'buildRootModuleStateWith')
  original_args=$(printf '%s\n' "$code" | grep -Fc 'buildRootModuleStateWith facts extraExterns preludeDecls modules')
  final_calls=$(printf '%s\n' "$code" | grep -Fc "$final")
  if [ "$delegates" -ne 1 ] || [ "$original_args" -ne 1 ] || [ "$final_calls" -ne 1 ]; then
    echo "FAIL: $label must delegate exactly once to buildRootModuleStateWith"
    echo "  with its original extraExterns/preludeDecls/modules arguments, then"
    echo "  construct its declared root environment once (found delegate=$delegates,"
    echo "  original-args=$original_args, final=$final_calls)."
    echo "  Keep this wrapper thin; frame initialization belongs only in"
    echo "  buildRootModuleStateWith."
    exit 1
  fi
  for marker in \
    'ctorToTypeRef := buildCtorToType allDecls' \
    'installDispatchTables dispositions allDecls' \
    'collectCtors allDecls' \
    'let globalCells = map (n => (n, Ref VUnit)) globalNames'
  do
    c=$(printf '%s\n' "$code" | grep -Fc "$marker")
    if [ "$c" -ne 0 ]; then
      echo "FAIL: $label duplicates frame initialization ($marker, found $c)."
      echo "  Frame seeding belongs in buildRootModuleStateWith; do not restore a"
      echo "  parallel copy in this wrapper."
      exit 1
    fi
  done
  echo "  ok: $label delegates once with original arguments and has no frame seed"
  return 0
}

root_wrapper_check "evalModulesWith (eval.mdk)" "$withA_body" "rootLocals mods"
root_wrapper_check "evalModulesRootEnvFacts (eval.mdk)" "$root_env_body" "rootFullEnv facts mods globalCells"
root_wrapper_check "evalModulesRootEvalEnvFacts (eval.mdk)" "$root_eval_env_body" "rootFullEvalEnv facts mods globalCells"

# "exactly these three" -- a whole-file total (not body-scoped) catches a
# phantom fourth state builder anywhere else in either file. Uses the SAME binder
# names (`disp`, `ctors`) the three real drivers use for installDispatchTables
# / collectCtors, which also dodges the false collision with those two
# functions' OWN one-line definitions elsewhere in eval.mdk (installDispatchTables
# allDecls = ...) that a bare-substring whole-file count would hit.
total_ctortotype=$(grep -F -c 'ctorToTypeRef := buildCtorToType allDecls' "$EV" "$CIE" | awk -F: '{s+=$2} END{print s+0}')
total_disp=$(grep -F -c 'let disp = installDispatchTables dispositions allDecls' "$EV" "$CIE" | awk -F: '{s+=$2} END{print s+0}')
total_ctors=$(grep -F -c 'let ctors = collectCtors allDecls' "$EV" "$CIE" | awk -F: '{s+=$2} END{print s+0}')
total_globalcells=$(grep -F -c 'let globalCells = map (n => (n, Ref VUnit)) globalNames' "$EV" "$CIE" | awk -F: '{s+=$2} END{print s+0}')

for pair in "ctorToTypeRef seed:$total_ctortotype" "installDispatchTables call:$total_disp" "collectCtors call:$total_ctors" "globalCells construction:$total_globalcells"; do
  what="${pair%%:*}"
  cnt="${pair##*:}"
  if [ "$cnt" -ne 2 ]; then
    echo "FAIL: expected the $what to appear in EXACTLY 2 places across"
    echo "  eval.mdk + core_ir_eval.mdk (the two known module-state builders), found $cnt."
    echo "  Either a state builder is missing it (see the per-builder check above"
    echo "  for which one) or a FOURTH place now has it -- a phantom parallel"
    echo "  builder this ratchet was not told about. Add it to the frame_check"
    echo "  calls above and this total list, and justify the new builder in the PR."
    exit 1
  fi
done
echo "  ok: all 4 frame operations appear in exactly 2 places total (no phantom builder)"

# ⚠️ ONE KNOWN, DELIBERATE ASYMMETRY: ctorFieldOrdersRef is seeded ONLY by the
# INTERPRETER drivers, never by either eval.mdk tree-walk driver. Since #1954
# there are THREE such writers, all in core_ir_eval.mdk: cevalModules (the
# multi-module path) and the single-program seam cevalMainOf / cevalOutputOf.
# The single-program seeding used to happen in core_ir_lower.mdk's lowerProgram
# -- lowering seeding interpreter state, dead on every emit path -- and moving
# it here is what took the total from 1 to 3. What the asymmetry actually
# protects is UNCHANGED and is the tree-walk state builders plus their root
# wrappers below: evalModulesWith, buildRootModuleStateWith,
# evalModulesRootEnvFacts and evalModulesRootEvalEnvFacts must stay at 0.
# eval.mdk:1823-1835's own
# comment: the tree-walk `run` path's ERecordCreate arm (eval.mdk:1518-1522)
# looks up ctorFieldOrdersRef and falls back to `VRecord` when the table has
# no entry for that constructor -- and since evalModulesWith /
# buildRootModuleStateWith never populate it, ctorFieldOrdersRef.value stays its
# initial `[]` for the whole tree-walk run, so evalVariantUpdate's VRecord arm
# is the one that always fires there; it never reaches the VCon arm that
# needs the field-order table. Re-verified at this HEAD (not just cited):
#   - eval.mdk:330 `ctorFieldOrdersRef = Ref []` (the only initializer)
#   - `ctorFieldOrdersRef :=` occurs EXACTLY THREE TIMES in the whole
#     compiler, all of them in core_ir_eval.mdk: once inside cevalModules and
#     once inside each of cevalMainOf / cevalOutputOf (no line numbers here on
#     purpose -- the previous pin drifted by 37 lines before anyone noticed)
#   - eval.mdk:1518-1522 (ERecordCreate) and eval.mdk:1823-1835
#     (evalVariantUpdate) still branch on `lookupAssoc name
#     ctorFieldOrdersRef.value` / pattern-match VRecord-vs-VCon exactly as
#     the comment describes
# So the asymmetry is a genuine "this driver never needs it," not a silent
# gap -- but it is EXACTLY the P0-9 shape (an operation present in one module
# driver and absent from the others) with a real justification behind it, so
# it is allowlisted HERE, with its reasoning inline, rather than left to rot
# 1400 lines away from the three drivers it concerns.
#
# 🚨 AND ctorFieldOrdersRef IS ITSELF A BARE-`String`-KEYED, GRAPH-GLOBAL
# POSITIONAL-LAYOUT TABLE (an assoc List, ctor name -> field-order List), so it
# is a member of the #1070 class even though the row above is only about WHO
# SEEDS it. Recorded here because PR #1381's round-2 review found the negative
# asserted more broadly than any command supported: that PR's body claimed
# "grep -n 'recordByName|RecordInfo|fieldOwners' over eval.mdk and
# core_ir_eval.mdk returns nothing, so neither module driver carries a parallel
# record table". The grep is literally true and none of its three terms can
# match `ctorFieldOrdersRef`, so the conclusion does not follow from it. The
# NARROW true claim, which is all the evidence supports:
#   - the TREE-WALK path is structurally immune -- it never populates the
#     table (checked above), so ERecordCreate yields `VRecord name assigns`
#     and evalField resolves by field NAME at run time; that immunity is
#     exactly why `medaka run` stayed correct throughout #1382.
#     🚨 THAT IMMUNITY IS ABOUT FIELD SLOTS AND NOTHING ELSE -- do not read it
#     as "the interpreter is safe from record-name collisions". It is not, and
#     the counterexample is one line away. Measured 2026-08-08: two modules each
#     declaring `public export data Cfg` with the same two Int fields in
#     OPPOSITE order and `deriving (Debug)`, an entry importing a value of each
#     and printing `debug` of both -- `check` exits 0 and `medaka run` prints
#     `Cfg { a = 11, b = 22 }` then `Cfg { a = 44, b = 33 }`, where the second
#     is the OTHER module's derived impl rendering zrmod's value: the field
#     values are name-correct but the render ORDER is armod's. Wrong impl,
#     wrong output, exit 0, from the interpreter. (The built binary is louder
#     for the same program -- `runtime error [E-NONEXHAUSTIVE-MATCH]`, exit 1,
#     which is the second face #1216's own body documents.) So state the narrow
#     claim: the tree-walk path resolves FIELD ACCESS by name, so no slot can be
#     mis-indexed there; IMPL SELECTION over a collided record name is a
#     different question and the interpreter gets it wrong;
#   - on the cevalModules path the table IS populated and IS bare-keyed. On
#     the emit path its keys are the MANGLED ctor names, which distinguishes
#     them. #1395's author probed three shapes against it and could not
#     reproduce a defect. That is NOT FOUND, not SAFE, and nobody should cite
#     it as a proof of absence.
ceval_cfo=$(printf '%s\n' "$ceval_body" | grep -Fc 'ctorFieldOrdersRef := buildCtorFieldOrders allDecls')
withA_cfo=$(printf '%s\n' "$withA_body" | grep -Fc 'ctorFieldOrdersRef :=')
root_builder_cfo=$(printf '%s\n' "$root_builder_body" | grep -Fc 'ctorFieldOrdersRef :=')
root_env_cfo=$(printf '%s\n' "$root_env_body" | grep -Fc 'ctorFieldOrdersRef :=')
root_eval_env_cfo=$(printf '%s\n' "$root_eval_env_body" | grep -Fc 'ctorFieldOrdersRef :=')
cevalMainOf_body=$(body_of "$CIE" '^cevalMainOf facts decls prog =')
cevalOutputOf_body=$(body_of "$CIE" '^cevalOutputOf facts decls prog =')
cevalMainOf_cfo=$(printf '%s\n' "$cevalMainOf_body" | grep -Fc 'ctorFieldOrdersRef := buildCtorFieldOrders decls')
cevalOutputOf_cfo=$(printf '%s\n' "$cevalOutputOf_body" | grep -Fc 'ctorFieldOrdersRef := buildCtorFieldOrders decls')
total_cfo=$(grep -F -c 'ctorFieldOrdersRef :=' "$EV" "$CIE" | awk -F: '{s+=$2} END{print s+0}')
if [ "$ceval_cfo" -ne 1 ] || [ "$withA_cfo" -ne 0 ] || [ "$root_builder_cfo" -ne 0 ] || \
   [ "$root_env_cfo" -ne 0 ] || [ "$root_eval_env_cfo" -ne 0 ] || \
   [ "$cevalMainOf_cfo" -ne 1 ] || [ "$cevalOutputOf_cfo" -ne 1 ] || [ "$total_cfo" -ne 3 ]; then
  echo "FAIL: the ctorFieldOrdersRef asymmetry changed shape (cevalModules=$ceval_cfo,"
  echo "  evalModulesWith=$withA_cfo, buildRootModuleStateWith=$root_builder_cfo,"
  echo "  evalModulesRootEnvFacts=$root_env_cfo, evalModulesRootEvalEnvFacts=$root_eval_env_cfo,"
  echo "  cevalMainOf=$cevalMainOf_cfo, cevalOutputOf=$cevalOutputOf_cfo, total=$total_cfo;"
  echo "  expected 1/0/0/0/0/1/1/3 -- the three writers are cevalModules, cevalMainOf and"
  echo "  cevalOutputOf, all in core_ir_eval.mdk). This table's seeding just moved"
  echo "  between drivers, or"
  echo "  a NEW driver writes it. If the tree-walk path (evalModulesWith /"
  echo "  buildRootModuleStateWith) now genuinely needs it -- i.e. its ERecordCreate"
  echo "  arm can now produce a VCon for a named-field constructor -- update this"
  echo "  block's expected counts AND re-verify eval.mdk:1184-1493's VRecord/VCon"
  echo "  split still matches your new reasoning; do not just bump the numbers."
  exit 1
fi
echo "  ok: ctorFieldOrdersRef asymmetry unchanged (interpreter-drivers-only, justified above)"

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 4 — #1112 A-3.4: the `IE` NAMESPACE ratchet
# ═══════════════════════════════════════════════════════════════════════════
# THE PROPOSITION. `IE` is keyed by IMPL IDENTITY. An interface's default-method
# arm is a property of the INTERFACE declaration (CE's content, A-3a) and the
# emit-side method/default WORD namespace belongs to B-2 (#1113). No `IE` key
# component may be a method name.
#
# WHY MECHANICALLY. A future `IE` that folded the default-body registry in and
# keyed it (method, tag) would rebuild the OPEN S0 #1265 in the new substrate --
# that pair is exactly the key #1265 is the first-match over. Prose in the
# source would not hold anyone to this; a grep over a delimited block does.
# TYPECHECK-TARGET-ARCHITECTURE.md §9.3 records that this design decision is
# held OPEN to dissent; if it is ever overturned, this check is the artefact
# that must be edited, which is the point.
#
# ⚠️ WHAT THIS ENFORCES IS A PROXY FOR THE PROPOSITION, NOT THE PROPOSITION.
# Stated so nobody prices it higher than it is. The proposition is "no IE key
# component is a method name". What is actually checked is "no NsMethod/NsField/
# NsValue tag, and no reach into the named default-arm machinery, appears inside
# the IE block". Those coincide for every mint shape in the tree today -- a
# method name enters a TabKey through `tabKeyOf NsMethod` or an equivalent
# NsMethod-tagged mint -- but they are not the same statement, and the gap is
# constructible: a key built directly from the `ieMethods` payload strings, e.g.
# `regKeyNTab` over TabKeys minted with an NsType/NsIface tag from a method name,
# would satisfy this check and violate the proposition. Closing that needs a
# taint-style check on what flows INTO a key mint, which is well beyond a grep.
# The residual is accepted deliberately: this check's job is to make the design
# decision expensive to reverse by accident, and it does that.
#
# Occurrence-level (`grep -oE`), never a per-line containment test -- the hole
# this script's own header documents as "THE A-1 HOLE".
#
# 🔬 POSITIVE CONTROLS -- mutate compiler/types/typecheck.mdk, rerun, restore:
#   G  add `tabKeyOf NsMethod o n` INSIDE the IE block          -> FAIL
#   H  the same text in a COMMENT inside the block              -> pass
#      (a mention is not a mint; comments are stripped first)
#   I  the same text OUTSIDE the block                          -> pass
#      (the delimiting works)
#   J  delete/rename the IE-BLOCK-BEGIN banner so the block
#      extracts EMPTY                                           -> FAIL
#      <- THE LOAD-BEARING ONE. Without J this check carries this tree's
#         signature failure mode built in: a later refactor moves or rewords a
#         banner, the block extracts empty, and check 4 passes having examined
#         nothing -- a green that tested less than it appears to. Check 1
#         already solves exactly this; the fail-closed `-eq 0` guard below is
#         that pattern copied.
echo "checking #1112 A-3.4 IE namespace ratchet ..."

ie_block=$(cat "$TCENV" "$TCSTATE" | sed -n '/IE-BLOCK-BEGIN/,/IE-BLOCK-END/p' | strip_comments)
ie_n=$(printf '%s\n' "$ie_block" | grep -c . || true)
if [ "$ie_n" -eq 0 ]; then
  echo "FAIL: check 4 extracted ZERO lines for the IE block. Either the"
  echo "  'IE-BLOCK-BEGIN' / 'IE-BLOCK-END' banner comments in"
  echo "  compiler/types/tc_env.mdk were moved, reworded or deleted, or this"
  echo "  check just validated nothing. A zero-length IE block is a BROKEN"
  echo "  DELIMITER, never an empty answer. Restore the banners (or update this"
  echo "  range) -- do NOT treat a zero extraction as a pass."
  exit 1
fi

# The two families, kept separate so the failure message can say WHICH rule fired.
#   (a) a key MINT naming a namespace that is not IE's. NsType/NsIface are IE's
#       two; NsMethod/NsField/NsValue are not.
#   (b) the default-arm registry and its selector, plus the emit-side method
#       word table -- the specific machinery #1265 lives in and that B-2 owns.
ie_ns_hits=$(printf '%s\n' "$ie_block" \
  | grep -oE '\bNs(Method|Field|Value)\b' | LC_ALL=C sort -u || true)
ie_default_hits=$(printf '%s\n' "$ie_block" \
  | grep -oE '\b(defaultFnName|defaultFnNameW|defaultCellName|ifaceIdsAtTag|defaultOwnedBy|narrowDefaults|CImplDefault|methodIfaceTableRef|methodIfaceIndexRef)\b' \
  | LC_ALL=C sort -u || true)

if [ -n "$ie_ns_hits" ]; then
  echo "FAIL: the IE block mints a key in a namespace that is not IE's:"
  printf '%s\n' "$ie_ns_hits" | sed 's/^/    /'
  echo "  IE's key components are NsIface (identity, via oblIfaceKey) and NsType"
  echo "  (the head, bare by the #1317 T1 rule). A method/field/value component"
  echo "  in an IE key is the (method, tag) shape that rebuilds #1265 here."
  echo "  REMEDY: a method name belongs in an IE row as PAYLOAD (ieMethods), not"
  echo "  in a key. If you believe IE genuinely needs a method-name key"
  echo "  component, that is an owner-level re-adjudication of"
  echo "  TYPECHECK-TARGET-ARCHITECTURE.md §9.3 -- not a widening of this check."
  exit 1
fi
if [ -n "$ie_default_hits" ]; then
  echo "FAIL: the IE block reaches into the default-arm / emit-word machinery:"
  printf '%s\n' "$ie_default_hits" | sed 's/^/    /'
  echo "  That registry and its selector are #1265's and B-2's (#1113), not IE's."
  echo "  REMEDY: see the message above -- re-adjudicate §9.3 or move the code."
  exit 1
fi
echo "  ok: IE block is $ie_n line(s), no non-IE namespace mint, no default-arm reach"

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 5 — #1519 A-3.3: the `CE` construction ratchet
# ═══════════════════════════════════════════════════════════════════════════
# THE PROPOSITION, two-part, mirroring check 4's shape for the constraint this
# unit actually has (CE's defining rule is not a shared key namespace with a
# sibling table -- it is SYNTACTIC CONSTRUCTION plus a NAMED EXCLUSION):
#   (a) CE is built SYNTACTICALLY -- no call into the elaboration machinery
#       (fromAstTypeE / registerRecordInfoKeyed / freshVars / freshEffvar) may
#       appear inside the block. Those mint fresh tyvar ids from the global
#       counter and mutate ModuleCtx refs from the driver PREAMBLE, before the
#       per-module walk that owns that counter -- see the Step 0 derivation
#       in the block's own header.
#   (b) CE never reaches `universeMethodDispatchIdxByIdRef` -- lifted bare
#       and unchanged, deliberately excluded (#1354's method-namespace unit,
#       OPEN, owns it; keying it here would build a second, differently-shaped
#       answer to a question the dispatch-index readers already decide).
#
# 🔬 POSITIVE CONTROLS -- mutate compiler/types/typecheck.mdk, rerun, restore:
#   K  add a call to `fromAstTypeE` INSIDE the CE block               -> FAIL
#   L  the same text in a COMMENT inside the block                    -> pass
#   M  the same text OUTSIDE the block                                -> pass
#   N  reference `universeMethodDispatchIdxByIdRef` INSIDE the CE block -> FAIL
#   O  delete/rename the CE-BLOCK-BEGIN banner so the block extracts
#      EMPTY                                                          -> FAIL
echo "checking #1519 A-3.3 CE construction ratchet ..."

ce_block=$(cat "$TCENV" "$TCSTATE" | sed -n '/CE-BLOCK-BEGIN/,/CE-BLOCK-END/p' | strip_comments)
ce_n=$(printf '%s\n' "$ce_block" | grep -c . || true)
if [ "$ce_n" -eq 0 ]; then
  echo "FAIL: check 5 extracted ZERO lines for the CE block. Either the"
  echo "  'CE-BLOCK-BEGIN' / 'CE-BLOCK-END' banner comments in"
  echo "  compiler/types/tc_env.mdk and tc_state.mdk were moved, reworded or deleted, or this"
  echo "  check just validated nothing. A zero-length CE block is a BROKEN"
  echo "  DELIMITER, never an empty answer. Restore the banners (or update this"
  echo "  range) -- do NOT treat a zero extraction as a pass."
  exit 1
fi

ce_elab_hits=$(printf '%s\n' "$ce_block" \
  | grep -oE '\b(fromAstTypeE|registerRecordInfoKeyed|freshVars|freshEffvar)\b' \
  | LC_ALL=C sort -u || true)
ce_excluded_hits=$(printf '%s\n' "$ce_block" \
  | grep -oE '\buniverseMethodDispatchIdxByIdRef\b' \
  | LC_ALL=C sort -u || true)

if [ -n "$ce_elab_hits" ]; then
  echo "FAIL: the CE block calls elaboration machinery:"
  printf '%s\n' "$ce_elab_hits" | sed 's/^/    /'
  echo "  CE is built SYNTACTICALLY (raw Ty/Super/Kind, no Scheme/Mono/RecordInfo)"
  echo "  -- the Step 0 ruling this unit's header derives and re-confirms. These"
  echo "  calls mint fresh tyvar ids and mutate ModuleCtx refs from the driver"
  echo "  PREAMBLE, before the per-module walk that owns that state."
  echo "  REMEDY: elaborate on demand at the READ site, not at construction --"
  echo "  or this is an owner-level re-adjudication of the Step 0 ruling, not a"
  echo "  widening of this check."
  exit 1
fi
if [ -n "$ce_excluded_hits" ]; then
  echo "FAIL: the CE block reaches a table #1519 excludes:"
  printf '%s\n' "$ce_excluded_hits" | sed 's/^/    /'
  echo "  universeMethodDispatchIdxByIdRef is lifted bare and unchanged, never"
  echo "  keyed here -- it belongs to #1354's method-namespace unit (OPEN)."
  echo "  REMEDY: see the message above -- re-adjudicate the exclusion with"
  echo "  #1354's owner or move the code there, not a widening of this check."
  exit 1
fi
echo "  ok: CE block is $ce_n line(s), no elaboration-machinery call, no excluded-table reach"

# ═══════════════════════════════════════════════════════════════════════════
# CHECK 6 — #2796: Module-mode ENTRY PARITY (the #2791 class)
# ═══════════════════════════════════════════════════════════════════════════
# THE PROPOSITION, STRENGTHENED (SA-10a item 16). There is now exactly ONE
# Module-mode driver entry -- `graphPreamble` -- and it builds the whole-graph
# state the typechecker reads for BOTH output selections (`GOutDiags`: check, LSP,
# analyzeProject, `medaka test`'s gate; `GOutTrees`: run, build, the other phases
# of `medaka test`). Before the consolidation there were two entries and this check
# proved they AGREED; it now proves the stronger property that makes agreement
# unnecessary -- that the set lives in one body and that no consumer carries a
# second copy of it.
#
# The weaker property is what #2791 cost: `elaborateModules` never called
# `seedAbstractRecordTypes`, no gate noticed, and `run` executed a dot-access on an
# abstractly exported record that `check` rejects. Both halves below fail closed.
#
# REASON ROW for the shape change: the two-entry parity rows are retired because
# the second entry is GONE, not because a row stopped applying. The rows themselves
# are all kept, re-pointed at `graphPreamble`, and two NEW rows are added: the
# SOLE-SITE row (every mention of a writer's NAME in this file, outside the writer's
# own column-0 definition lines, must fall inside `graphPreamble`'s body) and the
# single-entry row (`graphPreamble` must have exactly the call sites listed at that
# row below -- two drivers and two projections).
#
# The sole-site row is file-wide on purpose. A row keyed on one consumer's body can
# only fire for a writer copied into THAT body, and it can only fire at all if the
# pattern it greps for is a spelling that compiles there -- neither is a property
# worth resting #2791 on. Scanning the file for the callee's NAME costs the same and
# fires wherever a second copy grows: a consumer, the driver itself, the keyed chain
# fold, or a brand-new top-level body that never calls `graphPreamble` at all.
#
# THE SET, derived from the body (not from prose), one row per call, with
# a one-line reason -- the same discipline `driver_allowed` above uses:
#   mintGraphCtx                 -- opens both entries; it mints the drive's record
#                                    fresh (the interners' lineage and catalog aside),
#                                    so this is the only place a prior drive's state is
#                                    left behind
#   populateEffectDomainsGraph   -- effect-label -> domain-param registry, over
#                                    the WHOLE import graph, before anything reads it
#   declEnvsRef :=               -- the whole-graph declaration ENVELOPE, stage K (#1112 A-3.1)
#   seedAbstractRecordTypes      -- abstract-record TYPE names; #2791's own missing row
#   mark sets                    -- markSetsOf -- ONE fact (ARCH §E marking-on-the-
#                                    schedule), and after the consolidation ONE spelling
#   promotionHarvestRef := []    -- the harvest is cleared at the entry (#194)
#
# REMEDY WHEN ANY ROW FIRES: add the missing writer/seed call to `graphPreamble`
# (compiler/types/typecheck.mdk) -- or, if a row genuinely no longer applies, add a
# one-line justified EXEMPTION row here rather than deleting the check. Never widen
# a pattern to make a row stop firing, and never satisfy the sole-site row by
# moving a writer OUT of graphPreamble into a consumer: that re-creates #2791.
#
# MUTATIONS THIS CHECK HAS BEEN SEEN TO FAIL ON (run in a scratch copy of
# `compiler/` + `test/`; the control tree passes):
#   1  delete `seedAbstractRecordTypes` from `graphPreamble`
#   2  add `seedAbstractRecordTypes coreDecls0 modulesIn` to `elaborateModules`
#   2b add `seedAbstractRecordTypes coreDecls modules` to `elaborateModules`
#      (graphPreamble's own spelling, which would not compile there)
#   2c add `populateEffectDomainsGraph coreDecls0 modulesIn` to `elaborateModules`
#   2d add a duplicate `seedAbstractRecordTypes coreDecls modules` inside
#      `driveGraphK`, where those two names ARE locals
#   3  add a third `graphPreamble` call site
#   M4 add a new top-level body that inlines `mintGraphCtx inputs`,
#      `populateEffectDomainsGraph`, the three `graph*ExportsRef :=` writes and
#      `declEnvsRef :=`, and never calls `graphPreamble`
# 2, 2c, 2d and M4 all passed the earlier one-consumer form of the sole-site row.
echo "checking #2796 Module-mode driver entry: one preamble carries the whole-graph set ..."

preamble_body=$(body_of "$TC" '^graphPreamble inputs admitted sel preludeKey runtimeDecls coreDecls modules =')

preamble_n=$(printf '%s\n' "$preamble_body" | grep -c . || true)
if [ "$preamble_n" -eq 0 ]; then
  echo "FAIL: check 6 extracted ZERO lines for graphPreamble ($preamble_n). Its"
  echo "  equation line changed shape (the start marker this check greps for) or"
  echo "  this check just validated nothing. Update the start marker -- do NOT"
  echo "  treat a zero extraction as a pass."
  exit 1
fi

# graphPreamble's LINE RANGE in $TC: its equation line through the last line before
# the next column-0 binding. The sole-site half below asks whether each mention of a
# writer falls inside it, so the range must be derived, not assumed.
preamble_range=$(awk '
  /^graphPreamble inputs admitted sel preludeKey runtimeDecls coreDecls modules =/ { found=1; lo=NR; next }
  found && /^[A-Za-z_]/ { print lo, NR-1; found=0; exit }
  END { if (found) print lo, NR }
' "$TC")
preamble_lo=${preamble_range% *}
preamble_hi=${preamble_range#* }
if [ -z "$preamble_lo" ] || [ -z "$preamble_hi" ] || [ "$preamble_hi" -le "$preamble_lo" ]; then
  echo "FAIL: check 6 could not derive graphPreamble's line range (got"
  echo "  '$preamble_range'). Do NOT treat an underived range as a pass."
  exit 1
fi

# check_parity_row LABEL PATTERN NAME: fail-closed, naming the ROW. Two halves:
#   (a) `graphPreamble` CARRIES the call, spelled exactly as PATTERN (matched on the
#       body with line breaks and runs of blanks folded to one space);
#   (b) SOLE SITE -- every non-comment line of this file that mentions NAME (the
#       callee/ref alone, so the check does not depend on any one caller's parameter
#       names) is inside graphPreamble's body, apart from NAME's own column-0
#       definition lines or its bare import-member line (the definition may live
#       in a layer module). A mention anywhere else is a second copy of the whole-graph
#       writer set, which is exactly what #2791 exploited.
check_parity_row() {
  label="$1"
  pattern="$2"
  name="$3"
  cc=$(printf '%s\n' "$preamble_body" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g' | grep -Fc "$pattern")
  if [ "$cc" -lt 1 ]; then
    echo "FAIL: graphPreamble is missing the '$label' writer/seed call"
    echo "  (looked for: $pattern)."
    echo "  REMEDY: add it to graphPreamble (compiler/types/typecheck.mdk).  This is"
    echo "  the #2791 shape: a whole-graph seed the typechecker reads, absent at the"
    echo "  driver entry, so run/check disagree with no diagnostic.  Or, if this row"
    echo "  no longer applies, add a one-line justified exemption row to this script"
    echo "  instead of deleting the check."
    exit 1
  fi
  stray=$(awk -v name="$name" -v lo="$preamble_lo" -v hi="$preamble_hi" '
    {
      if (index($0, name) == 0) next
      line = $0
      sub(/^[ \t]+/, "", line)
      if (line ~ /^--/) next
      if (index($0, name) == 1) next
      if (line == name || line == name ",") next
      if (NR >= lo && NR <= hi) next
      printf "    %d: %s\n", NR, line
    }
  ' "$TC")
  if [ -n "$stray" ]; then
    echo "FAIL: the '$label' writer/seed appears OUTSIDE graphPreamble"
    echo "  (looked for: $name), at:"
    printf '%s\n' "$stray"
    echo "  graphPreamble is the one Module-mode driver entry; every other whole-graph"
    echo "  body -- elaborateModules, driveGraphK, a new top-level driver --"
    echo "  must PROJECT it, never carry its own copy.  A second copy is what #2791"
    echo "  exploited: a fix landing in one entry and not the other, silently, with"
    echo "  run and check disagreeing."
    echo "  REMEDY: put the call in graphPreamble, behind the output selection if it"
    echo "  only applies to one, and let the other bodies keep projecting."
    exit 1
  fi
}

check_parity_row "mintGraphCtx" "mintGraphCtx inputs admitted" "mintGraphCtx"
check_parity_row "populateEffectDomainsGraph" "populateEffectDomainsGraph gctx coreDecls modules" "populateEffectDomainsGraph"
check_parity_row "declEnvsRef :=" "declEnvsRef :=" "declEnvsRef :="
check_parity_row "seedAbstractRecordTypes" "seedAbstractRecordTypes gctx coreDecls modules" "seedAbstractRecordTypes"
# The harvest CLEAR is the entry-only fact; `graphModuleWorker`'s per-module
# accumulation writes the same ref and is not a second copy of it, so this row's
# sole-site half keys on the cleared spelling rather than on the bare ref name.
check_parity_row "promotionHarvestRef :=" "promotionHarvestRef := []" "promotionHarvestRef := []"

check_parity_row "mark sets" "markSetsOf gctx prelude.ppMarkFacts coreDecls modules declEnvs.deAllDecls" "markSetsOf"
echo "  ok: graphPreamble carries the whole-graph writer/seed set, and no other body"
echo "      in the file carries a copy of any row"

# THE SINGLE-ENTRY ROW. The rows above prove each writer has exactly one site and
# that the site is graphPreamble. This one proves the CALL COUNT: graphPreamble
# is called from exactly these three sites, one row each with its reason:
#   driveGraphK                  -- the one graph driver; a keyed diagnostics drive
#                                    serves modules from their interfaces inside it
#   checkModulesPreambleK        -- the two-component projection for the
#                                    schemes-only `checkModulesK`
#   checkModulesPartialK         -- the schemes-only drive that also returns its
#                                    PartialAnalysis, so it projects the core
#                                    closure and contexts as well
# A fourth call site is a new Module-mode entry and must be adjudicated here, not
# merged silently.
# every non-comment mention of the name that is not one of its own two definition
# lines (signature + equation, both at column 0) is a call site.
gp_calls=$(grep -n 'graphPreamble' "$TC" | grep -v ':[[:space:]]*--' | grep -vc '^[0-9]*:graphPreamble ' || true)
if [ "$gp_calls" -ne 3 ]; then
  echo "FAIL: graphPreamble has $gp_calls call site(s) in compiler/types/typecheck.mdk,"
  echo "  expected exactly 3 (driveGraphK, and the checkModulesPreambleK and"
  echo "  checkModulesPartialK projections)."
  echo "  A fourth caller is a new Module-mode driver entry.  REMEDY: route it through"
  echo "  driveGraphK's output selection instead, or -- if a genuinely new entry is"
  echo "  intended -- raise this count HERE, in the same commit, with a reason."
  exit 1
fi
echo "  ok: graphPreamble has exactly 3 call sites (one driver + two projections)"

# ORDER: populateEffectDomainsGraph must precede the declEnvsRef := write, at BOTH
# entries -- the #2789 class. An envelope built before effect domains are
# populated degrades every parameterized label to top (the atom-guarantee seed,
# `declEnvRowAtomsEntries` -> `dtopFor`, reads the effect-domain table).
check_order() {
  label="$1"
  body="$2"
  before_line=$(printf '%s\n' "$body" | grep -n 'populateEffectDomainsGraph gctx coreDecls modules' | head -1 | cut -d: -f1)
  after_line=$(printf '%s\n' "$body" | grep -n 'declEnvsRef :=' | head -1 | cut -d: -f1)
  if [ -z "$before_line" ] || [ -z "$after_line" ]; then
    echo "FAIL: $label -- could not locate both populateEffectDomainsGraph and"
    echo "  declEnvsRef := to check their order (the parity check above should have"
    echo "  failed first if either call is genuinely absent)."
    exit 1
  fi
  if [ "$before_line" -ge "$after_line" ]; then
    echo "FAIL: $label -- populateEffectDomainsGraph does not precede the declEnvsRef :="
    echo "  write (the #2789 class: an envelope built before effect domains are"
    echo "  populated degrades every parameterized label to top)."
    echo "  REMEDY: move populateEffectDomainsGraph above the declEnvsRef := write."
    exit 1
  fi
}
check_order "graphPreamble" "$preamble_body"
echo "  ok: populateEffectDomainsGraph precedes declEnvsRef := at the driver entry"

# ── check 7: the parent and the emitter child hand the drive the SAME inputs ──
#
# Since ruling 3 shape (a) the `medaka_emitter` child owns `medaka build`'s TYPE
# verdict, so any driver fact the CLI hands typecheck for its own pass must be
# handed over in the child too -- otherwise the two verdicts differ on exactly
# that fact's class, silently, and only for programs that exercise it.  That is
# not hypothetical: #2072's stdlib ownership was missed, and because
# `ffiStampModeOwned` DEFAULTS to "apply the `extern` declaration rules", a
# stdlib-root-owned module carrying a bare `extern` was accepted by `check` and
# rejected by `build`.
#
# The ownership now travels in the drive's `DriveInputs`, which both sides build
# with `driveInputsFor` from the loader's `stdlibOwnership`; those two calls are
# required on both sides.  The other candidates are DERIVED, never listed here:
# the `set*`/`reset*` publishers defined at column 0 in types/typecheck.mdk. The
# assertion is a SUBSET one -- the child may call more, never less.
CLI="$ROOT/compiler/driver/medaka_cli.mdk"
ES="$ROOT/compiler/entries/entry_support.mdk"
pubs=$(grep -ho '^\(set\|reset\)[A-Za-z]* :' "$TC" "$ROOT"/compiler/types/tc_*.mdk | sed 's/ :$//' | sort -u)
inputs_calls="driveInputsFor stdlibOwnership"
if [ -z "$pubs" ]; then
  echo "FAIL: check 7 derived ZERO driver-state publishers from $TC. The grep"
  echo "  ('^set...' / '^reset...' at column 0) no longer matches how they are"
  echo "  declared. REMEDY: fix the derivation -- an empty candidate set makes"
  echo "  this check vacuous, which is the failure mode it exists to avoid."
  exit 1
fi
# A CALL SITE is a mention that is neither a comment nor a bare import-member
# line (`  driveInputsFor,` inside an `import m.{...}` block).  Excluding the
# import form is load-bearing and was MEASURED, not reasoned: with only the
# comment filter, deleting the child's CALL while leaving its import in place
# still read as present, so the check passed on the very mutant it exists to
# catch.  The per-file predicate is shared so the two sides cannot drift.
calls_in() {
  grep -n "$2" "$1" \
    | grep -v ':[[:space:]]*--' \
    | grep -qv "^[0-9]*:[[:space:]]*$2,\{0,1\}$"
}
missing=""
for p in $inputs_calls; do
  if ! calls_in "$CLI" "$p"; then
    echo "FAIL: check 7 found no '$p' call in $CLI: the CLI no longer builds its"
    echo "  drive inputs from the loader's ownership, so this check compares nothing."
    exit 1
  fi
done
for p in $inputs_calls $pubs; do
  if calls_in "$CLI" "$p"; then
    if ! calls_in "$ES" "$p"; then
      missing="$missing $p"
    fi
  fi
done
if [ -n "$missing" ]; then
  echo "FAIL: driver state the CLI hands its typecheck is NOT handed over by the"
  echo "  emitter child (compiler/entries/entry_support.mdk):$missing"
  echo "  Since ruling 3 the child owns 'medaka build''s type verdict, so a fact"
  echo "  only the parent hands over makes 'check' and 'build' disagree on exactly"
  echo "  the programs that fact is about (#2072 was this, via the stdlib ownership)."
  echo "  REMEDY: build it in entry_support (emitLoaded / emitDriveInputs), derived"
  echo "  from the same inputs the CLI derives it from -- not copied, DERIVED."
  exit 1
fi
echo "  ok: the child builds its drive inputs as the CLI does (driveInputsFor from stdlibOwnership), and calls every driver-state publisher the CLI calls"

# ── check 8: #4332 the ModuleCtx keying ratchet ──────────────────────────────
#
# `ModuleCtx` is one module's state: `freshModuleCtx` mints it per module, so a
# key in any of its tables is scoped by that module.  This check pins three
# things about it:
#   a. its FIELD set (tc_types.mdk), with a reason per field that says what its
#      key is and why that key cannot collide across modules;
#   b. its WRITER set: which fields are assigned (`.<field> :=` or
#      `setRef <path>.<field>`) anywhere in the compiler outside the mint.  The
#      extraction is receiver-independent, because the receiver of a write is
#      `mctx`, `env.teDyn.dcModule`, `stamp`, ... and no pattern names them all;
#   c. that no other record in the compiler declares a field of the same name,
#      which is what makes (b) sound: a receiver-independent `.<field> :=` cannot
#      tell `mctx.items :=` from `w.items :=` (`Windowed`, written in
#      `captureTypeErrors`), so a ModuleCtx field named like another record's
#      field would count that record's writes as ModuleCtx writes.
# Each row of the allowlist is `<field> <W|-> -- <reason>`: `W` means some code
# assigns the field after the mint, `-` means none does.  A `-` field holding a
# `Windowed` value (`typeErrors`, `obls`, ...) is still mutated after the mint, but
# through the Windowed record's own fields (`w.items :=`, `w.n :=` in the helpers
# and in `captureTypeErrors`), which name no ModuleCtx field and so are not seen.
#
# What this check guards: the SET of ModuleCtx fields assigned anywhere outside the
# mint, as `.<field> :=` or `setRef <path>.<field>` (the path may open with one
# parenthesised group, `setRef (envFor mctx).teDyn.dcModule.<field> v`).  A new
# first write to a `-` field, or the loss of the last write to a `W` field, turns it
# red.  What it does NOT guard: a new write site to a field that is already `W`
# (the pin is per field, not per site), a write through an alias
# (`let o = mctx.<field>` then `o := v`), a write through a receiver spelled any other
# way than the two forms above, and the mutation of a Windowed value's own fields.
echo "checking #4332 ModuleCtx field allowlist, writer set and field-name collisions ..."

modulectx_allowed=$(cat <<'ALLOWLIST_EOF'
absorptions - -- windowed trail of row-unifier events; not keyed
admittedOccObls W -- list of this module`s admitted-occurrence goals; not keyed
aliasMethodOriginsRef W -- OrdMap keyed by the alias-qualified spelling of this module`s own imports
aliasTableRef W -- assoc list keyed by TabKey, identity-bearing; seeded from the alias universe projected at the reader`s ordinal
ambiguitySitesRef W -- OrdMap keyed by source span of this module`s own diagnostics
ambiguityVarsRef - -- Map keyed by variable id; ids are run-unique
bodyImplEnvRef W -- one graph-global IE value, not a keyed table of this record
curEffect - -- stack of effect rows of the walk; not keyed
currentFn W -- one String; not a table
currentImplBody W -- one Bool; not a table
currentImportDefinersRef W -- OrdMap keyed by the local spelling of this module`s own imports to the defining module
currentImportOriginsRef W -- OrdMap keyed by the local spelling of this module`s own imports to the origin name
currentLevel W -- one Int; not a table
currentModuleRef - -- one String, the module id; not a table
currentScope W -- cursor into the scope store; not a table
dataParamKindsRef W -- assoc list keyed by TabKey, identity-bearing since A-2.3; two same-spelled heads in unrelated modules get distinct keys
dataParamNameIndexRef W -- OrdMap Unit keyed by bare type name by design: its one reader asks a bare-name question, and the row is this module`s (seeded from deNameIndexBefore at the reader`s own ordinal)
dataParamPolarityIdxRef W -- OrdMap keyed by bare type name, but only to narrow the scan: each bucket holds the (TabKey, polarities) entries of dataParamPolarityRef spelled that way, and a read still matches them with lookupTab/tabKeyEq, so two same-spelled heads in unrelated modules stay distinct; written beside the list by one set of writers
dataParamPolarityRef W -- assoc list keyed by TabKey, identity-bearing; seeded from dePolaritiesBefore
dataParamRowAtomsRef W -- assoc list keyed by TabKey, identity-bearing; seeded from deAtomsBefore
declaredSigVarIds W -- OrdMap Unit keyed by variable id; ids are run-unique
deferrableVarIds W -- Map keyed by variable id; ids are run-unique
determinedRowsRef W -- Map keyed by variable id; ids are run-unique
dictAppFns W -- OrdMap keyed by function name inside this module`s own record
displayHiddenBindersRef - -- Map keyed by authority-variable id; ids are run-unique
effectSitesRef W -- OrdMap keyed `fn\tlabelKey`: a binding name inside this module`s own record, never across modules
effectSummaries - -- binding-scope summary solver; keyed by scope ids of this run, which are run-unique
errorsDetected W -- one counter; not a table
escapedExistentialsRef W -- Map keyed by cell id; ids are run-unique
extendedBindersRef - -- Map keyed by authority-variable id; ids are run-unique
fieldOwnerModulesRef W -- OrdMap keyed by field-owner registry key to declaring module ids; a copy of the graph-global deOwnerModules, which check 1 argues
fieldOwnerReachRef W -- OrdMap Unit keyed by module id: the modules this module reaches through DUse
fieldOwnersRef W -- OrdMap keyed by field name to owning registry keys; this module`s own scope, seeded per module (deOwnersBefore)
fileValueFlows - -- windowed list of value flows; not keyed
fileValueScopes W -- list of open flow windows; not keyed
funConstraintDeclaredRef W -- assoc list keyed by bare function name, same scope as funPredicateSlotsRef
funPredicateSlotsIdxRef W -- OrdMap index over funPredicateSlotsRef, same key and scope
funPredicateSlotsRef W -- assoc list keyed by bare function name: this module`s own constrained functions; the cross-module snapshots are the CrossRun rows pinned in check 1, module-qualified
heldLiveGoalsRef W -- list of goals; not keyed
implObls - -- windowed list of impl obligations; not keyed
importedSchemeOblsRef W -- OrdMap keyed by the LOCAL spelling of this module`s own imports (a per-module projection)
indexSubstitutedRef W -- Map keyed by index-variable id; ids are run-unique
invocationViewRef W -- one InvocationView value; not a table
liveMemberMonosRef W -- list of monos; not keyed
localBindRefs W -- assoc list of this module`s local binders (name, location, mono); read back by position, per module
localSchemesOut W -- assoc list of this module`s local binders, frozen at the module`s close; per module
markingRef W -- one Option of the module`s marking; not a table
matchChecksDeferred W -- list; not keyed
matchOracle - -- one exhaustiveness oracle value; not a table of this record
matchWarnings W -- list of warnings; not keyed
mcCells - -- one ModuleCells value, the record that holds every other row of this list except mcGraph and mcLoc; not a table. Every copy of the module record shares it, so it is never assigned
mcGraph - -- one GraphCtx value, the drive's graph record the module is checked in; not a table. A ModuleCtx field, not a GraphCtx one: the module record names its graph, set by the mint and by moduleCtxFrom's run class, never assigned
mcLoc - -- one Option Loc value, the span of the innermost construct around the check; not a table. A construct hands its sub-walk an updated copy of the record, so it is never assigned
methodAliasEntriesRef W -- OrdMap keyed by the alias method spelling (`A.mth`) of this module`s own imports
methodDispatchIdxByIdRef W -- assoc list keyed ((IfaceRef, String), Int): interface identity carries the origin, so same-spelled interfaces do not collide
methodPredicateSlotsRef W -- assoc list keyed by the method slot key (interface identity and method name)
methodScopeCtxRef W -- one Option of (decls, ordinal); not keyed
methodScopeMemoRef W -- OrdMap keyed by the spellings this module has read; per module
methodSiteFns W -- OrdMap keyed by function name inside this module`s own record
numLitFromIntAnchorRef W -- one Option row, not a table
numlitCtxTags W -- list; not keyed
numlitOpLocs W -- list; not keyed
numlitRanges W -- list; not keyed
numlitUntainted W -- list; not keyed
numlitVarLocs W -- list; not keyed
obls - -- windowed list of call obligations; not keyed
occursCheckFailed W -- one Bool; not a table
openedAuthvarsRef W -- Map keyed by authority-variable id; ids are run-unique
openedExistentialsRef W -- list of cells; not keyed
openedExistentialsStackRef W -- stack of lists of cells; not keyed
ownPopsRef W -- this module`s own constructor and record population rows, written once at its end; keyed by declaration identity, the key of the universe populations they replay into
patLitDeferred W -- list; not keyed
patLitPending W -- list; not keyed
pendingJoinsRef W -- list of undecided joins; not keyed
poisonedVars W -- list of variable ids; not keyed
promotedRef W -- list of this module`s promoted function names; the cross-module harvest is GraphCtx.promotionHarvestRef (check 2)
quiescentGoalsRef W -- list of goals; not keyed
recordByNameRef W -- OrdMap keyed by registry key (the constructor name) of the records this module sees, seeded per module from the identity-keyed universeRecordPop; a record of an unrelated module is a row of its own universe, not of this table
residualUnivRef W -- one impl-universe value; not a table
rigidAuthvarsRef W -- Map keyed by authority-variable id; ids are run-unique
rigidEffvarsRef W -- Map keyed by effect-variable id; ids are run-unique
rowFailureReportedRef W -- OrdMap keyed by binding name inside this module`s own record
schemeDefIdsRef W -- OrdMap keyed by top-level binder name to its binding id; this module`s binders only
schemeObligationsRef W -- assoc list keyed by (binding name, binding id): the id keeps a where-helper from landing on an unrelated top-level of the same name
seedSchemesOut W -- assoc list of the import seed this module was checked against; per module
sigNameSetRef W -- OrdMap Unit keyed by bare name of this module`s own signatures
sigTyMapRef W -- OrdMap keyed by bare name of this module`s own signatures
standaloneValuesRef W -- OrdMap Unit keyed by bare value name: this module`s standalone values, read by the stampers through the drain class of moduleCtxFrom
superDeclsRef W -- list of interface decls of this module`s universe; not keyed
tupleCallCandidates W -- list; not keyed
typeErrorKeySetRef W -- OrdMap keyed by the (code, location, message) triple of this module`s own diagnostics
typeErrorMsgSetRef W -- OrdMap Unit keyed by rendered message and by message-at-site: a membership index over typeErrors of this record
typeErrors - -- windowed diagnostic channel; not keyed
wideLitRanges W -- list; not keyed
ALLOWLIST_EOF
)

modulectx_expected=$(printf '%s\n' "$modulectx_allowed" | awk 'NF{print $1}' | LC_ALL=C sort)
modulectx_written_expected=$(printf '%s\n' "$modulectx_allowed" | awk 'NF && $2=="W"{print $1}' | LC_ALL=C sort)

# modulectx_fields_of FILE: the field names of `ModuleCtx` and of its `ModuleCells`.
modulectx_fields_of() {
  sed -n \
    -e '/^public export data ModuleCtx = ModuleCtx {$/,/^}$/p' \
    -e '/^public export data ModuleCells = ModuleCells {$/,/^}$/p' "$1" \
    | strip_comments \
    | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*:.*/\1/' \
    | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' \
    | LC_ALL=C sort
}


modulectx_actual=$(modulectx_fields_of "$TCT")
modulectx_n=$(printf '%s\n' "$modulectx_actual" | grep -c .)
if [ "$modulectx_n" -eq 0 ]; then
  echo "FAIL: check 8 extracted ZERO fields from ModuleCtx. The record was renamed or"
  echo "  reshaped (the sed range markers 'data ModuleCtx = ModuleCtx {' / '}' no"
  echo "  longer match, or a header flipped to the two-line form), or this check just"
  echo "  validated nothing. Update the markers -- do NOT treat a zero extraction as a pass."
  exit 1
fi
if [ "$modulectx_actual" != "$modulectx_expected" ]; then
  echo "FAIL: ModuleCtx's field set changed."
  echo "  allowed:"
  printf '%s\n' "$modulectx_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$modulectx_actual" | sed 's/^/    /'
  echo "  A field added to ModuleCtx is new per-module state nobody graded for keying."
  echo "  REMEDY: add a row to modulectx_allowed above, with a reason that says what"
  echo "  the field is keyed by and why that cannot collide across modules -- never"
  echo "  widen this check."
  exit 1
fi

# shellcheck disable=SC2086
all_assigned=$(assigned_fields $compiler_files)
all_assigned_n=$(printf '%s\n' "$all_assigned" | grep -c .)
mctx_tmp="${TMPDIR:-/tmp}/mctx_fields.$$"
printf '%s\n' "$modulectx_actual" > "$mctx_tmp"
modulectx_written=$(printf '%s\n' "$all_assigned" | LC_ALL=C comm -12 - "$mctx_tmp")
modulectx_written_n=$(printf '%s\n' "$modulectx_written" | grep -c .)
if [ "$all_assigned_n" -eq 0 ] || [ "$modulectx_written_n" -eq 0 ]; then
  echo "FAIL: check 8 found ZERO write targets ($all_assigned_n in the compiler,"
  echo "  $modulectx_written_n of them ModuleCtx fields). The assignment spelling"
  echo "  changed (\`.<field> :=\` / \`setRef <path>.<field>\`) or this check validated"
  echo "  nothing. Do not treat a zero extraction as a pass."
  exit 1
fi
if [ "$modulectx_written" != "$modulectx_written_expected" ]; then
  echo "FAIL: the set of ModuleCtx fields assigned outside the mint changed."
  echo "  allowed (rows marked W):"
  printf '%s\n' "$modulectx_written_expected" | sed 's/^/    /'
  echo "  actual:"
  printf '%s\n' "$modulectx_written" | sed 's/^/    /'
  echo "  REMEDY WHEN THIS FIRES: flip the field's W/- flag in modulectx_allowed and say"
  echo "  in the PR who writes it now -- never widen the extraction patterns."
  exit 1
fi

# shellcheck disable=SC2086
other_names=$(record_field_names_except 'ModuleCtx|ModuleCells' $compiler_files)
other_names_n=$(printf '%s\n' "$other_names" | grep -c .)
if [ "$other_names_n" -eq 0 ]; then
  echo "FAIL: check 8 extracted ZERO field names from the other records of the compiler"
  echo "  (the collision test would be vacuous). The record declaration forms changed."
  exit 1
fi
other_tmp="${TMPDIR:-/tmp}/other_names.$$"
printf '%s\n' "$other_names" > "$other_tmp"
collisions=$(LC_ALL=C comm -12 "$mctx_tmp" "$other_tmp")
rm -f "$mctx_tmp" "$other_tmp"
if [ -n "$collisions" ]; then
  echo "FAIL: ModuleCtx field name(s) also declared as a field of another record:"
  printf '%s\n' "$collisions" | sed 's/^/    /'
  echo "  The writer extraction above is receiver-independent, so a write to the other"
  echo "  record's field (\`w.items :=\`) would count as a ModuleCtx write. REMEDY: rename"
  echo "  one of the fields -- the extraction cannot tell the receivers apart."
  exit 1
fi
echo "  ok: $modulectx_n ModuleCtx field(s), $modulectx_written_n assigned outside the mint (of $all_assigned_n assigned field name(s) in the compiler), no field name shared with another record ($other_names_n checked)"

echo "PASS: #1111 registry keying ratchet (CrossRun/GraphCtx/DeclEnvs fields, writer sites, #4332 ModuleCtx fields/writers/collisions, two-builder frame parity plus wrapper delegation, #1112 A-3.4 IE namespace, #1519 A-3.3 CE construction, #2796 single Module-mode entry, parent/child driver-state parity)."
