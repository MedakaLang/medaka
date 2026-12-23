# Name identity: a name is resolved once

**Status:** PROPOSED 2026-11-12; steps a and b of §5.2 landed through names-nm15 (2026-12-04),
and step c, step d, constructor row (i) of N13, NM4, NM5 and M-IDENTITY are open (§5.5 records
the slices, the Seventh paragraph is names-nm15). The design note for epic #5253 (a name is resolved once),
deliverable 1 of #5260 (the resolved-name contract). It fixes what a name looks like
after resolve, who produces that answer, who reads it, and how an identity becomes a
string. The remaining issues of milestone `Names: NM3` (resolve answers every
occurrence), and all of `Names: NM4` and `Names: NM5`, cite its sections. The
decisions in §9 were run through the `decision-triage` skill; none is brought to Val, and
she can overturn any of them on the epic.

Every `file:line` below was read at `8d1488718`, except in the last paragraph of §5.3,
§5.4, §5.5 and decisions N8 to N13, which were read at `c1d78cb4d` (2026-11-27).

## 1. What exists

The epic counted thirteen places that answer "what does this name refer to". This census
re-derived the count by reading each stage. It is larger than thirteen, and one shape
explains all of it: **a variable is a string from the parser to the symbol table**, so
every stage that needs to know what the string means keeps a scope of its own.

| stage | how it decides what a spelling means | sites |
|---|---|---|
| resolve, the check | a `Scope` of local names plus an `Env` of bare-name sets; returns errors, no tree | `checkExpr`, `frontend/resolve.mdk` |
| resolve, the stamps | a second scope walk, `stampExpr`, called from the typechecker per binding group; a local gets the sentinel `0` | `resolve.mdk:4790`, `checkBodyImpl` in `types/tc_module.mdk` |
| `name_scope` | the ladder for values and methods, rungs 2 to 5, and each other namespace's rule (constructors, types, interfaces, effect labels: `namespaceBinding`); told its module's key, so its answers are `Ident`s | `frontend/name_scope.mdk` |
| the typechecker | re-reads the import declarations: about fifty functions in `tc_scope`, `tc_env`, `tc_module`, `tc_decls`, `tc_init`, `tc_unify` and `typecheck` take a `DUse` list | `importFormRows` (`tc_scope.mdk:240`), `importDefinersOf` (`tc_module.mdk`) |
| the mark pass | its own `bound` map; renames local `let` binders; asks the drive's scope answers, which are built from resolve's `NameScope` of each module, not a scope of its own | `rewriteArgScoped`, `scopeClassFrom` and `scopeAnswersOf` (`tc_mark.mdk`) |
| the dependency graph | its own `bound` set | `freeEVars` (`tc_groups.mdk:1054`) |
| inference | `teVars` keyed by name, with a separate `teIsLocal` flag | `tc_env.mdk:1796` |
| the mangler | a `bound` set of local names; rewrites every other `EVar` to `m<hex>__name`; appends `$pm` to a local that spells a mangled target | `renameScoped` (`types/private_mangle.mdk:1713`) |
| DCE | reads mangled strings; `collectVars` ignores scope | `ir/dce.mdk`, `frontend/marker.mdk:307` |
| lowering | writes `CVar x AGlobal` for every variable, local or not | `ir/core_ir_lower.mdk:203` |
| the Core optimiser | five passes with their own scope sets; avoid capture by suffix (`$rn`, `$inl<n>`) | `core_opt_unfold`, `core_opt_inline`, `core_opt_simplify`, `core_opt_lift`, `core_opt_static` |
| both evaluators | frames of `(String, Ref v)`; an import builds a frame; method or function is decided by the shape of the value found | `lookupEnv` (`eval/eval.mdk:555`), `importFrameOf` (`eval.mdk:4868`) |
| the VM | its own `Scope`; a miss in it is a global, by spelling | `resolveRead` (`backend/bc_frames.mdk:161`) |
| the LLVM backend | a ladder of spelling tests: `True`, `False`, `otherwise`, then the local env, then five tables | `emitVar` (`backend/llvm_emit.mdk:1769`) |
| the Wasm backend | the same ladder in a different order, twice | `emitVarRefPlain` (`backend/wasm_emit.mdk:4752`) |
| `refindex` | its own scope walk and its own key | `tools/refindex.mdk` |

Thirty-seven modules outside `compiler/frontend/` match on an import declaration. Some
read it as syntax and always will (`fmt`, the printer, the unused-import lint); the
guards issue #5258 (three pinned censuses) pins the list so that the rest can only leave it.

Five facts change how the epic's issues should be read.

1. **The tree is resolve's, but the typechecker still stamps.** `resolveProgram` and
   `resolveModuleG` return `List ResError`; `resolveGraph` returns a `ResolvedProgram`, the
   value every drive takes (§3.8). The top-scope stamp (`stampTopScope`) is still called
   from `compiler/types/tc_module.mdk`. What remains of "resolve stamps every occurrence"
   is step c: the walk moves in front of the typechecker, and its two scope walks become
   one (§5).
2. **Core IR cannot tell a local from a global.** `CVar String Addr` carries an address
   that lowering writes as `AGlobal` on every production verb and that no engine reads. Every consumer of
   Core IR rebuilds scope from spellings, which is why #5254 (a local named `otherwise`
   is `True` in native code), #3529 and #2926 exist: the ladder in `emitVar` tests the
   spelling before it tests the local environment.
3. **The build child does run resolve's check** when the parent gates it
   (`driver/front_gate.mdk:175`). What it does not do is run a resolve pass whose
   output the typechecker reads; nothing does. #5263 (resolve runs on every path)
   describes the first; the second is the real gap.
4. **A second answer to "which local" exists.** `annotateProgram` (`types/annotate.mdk`)
   rewrites `EVar` to `EVarAt name (ALocal frame slot)` on the Core IR probe entries;
   lowering copies the address into `CVar`, and the evaluator's reader for it is dormant
   (`eval/eval.mdk:684`). A frame-relative address is what the VM derives for itself
   (`backend/bc_frames.mdk`); the identity it should derive it from is the `BinderId`.
5. **One binder form carries no `BinderId`:** a property's parameter (`PropParam`). A
   local identity needs it to have one. `DoAssign`, which the stamp walk also treats as
   a binder, is not one: resolve rejects every bare reassignment (`ReassignImmutable`,
   `resolve.mdk:1896`).

## 2. The rule

The epic's five clauses, unchanged: a name is resolved once, in resolve; an identity is
a value; identities are compared and never re-derived; a generated name is born
resolved; an identity is rendered to a string once, in the backend.

## 3. The contract

### 3.1 Identities

| identity | type | names | minted by |
|---|---|---|---|
| a module | `ModuleId` (#5259) | one file | the loader |
| a declaration | `Ident Ns origin name` (`frontend/ast.mdk:358`) | a top-level value, a method, a constructor, a type, an interface, an effect label | the declaring module's resolve pass |
| a local | `BinderId module ordinal` (`ast.mdk:1562`) | a parameter, a `let`, a pattern variable | `stampBinderIds`, at the end of desugar |

`Ns` gains a seventh inhabitant, `NsEffect`. Effect labels are already a namespace with
their own ambiguity check (`checkEffect`, `resolve.mdk:849`, which asks the scope's
`NsEffect` importers through `ambiguousSpaceImporters`, `name_scope.mdk:428`) and their own namespace
in the module's scope, so they are a collision surface the six-namespace
count missed.

A method is `Ident NsMethod module name`. #5260 sketched a separate `Method Ident
String` arm carrying the interface. It is not needed: two interfaces of one module
cannot declare one method (`R-DUPLICATE-IFACE-METHOD`, SHADOW-SEMANTICS L3), so the
module and the name identify the method, and the interface that owns it is a fact of the
declaration that one table answers. Carrying it on the reference would be a second
producer of that fact (law A4).

### 3.2 A resolved occurrence

```medaka-nocheck: a proposed type, not yet declared in frontend/ast.mdk
data NameRef =
  | Local BinderId
  | Global Ident
```

| what the source wrote | before resolve | after resolve |
|---|---|---|
| a bare lowercase name | `EVar n` | `ERef n (Local b)`, or `ERef n (Global i)` with `i` in `NsValue` or `NsMethod` |
| a bare constructor in an expression | `EVar C` | `ERef C (Global i)`, `i` in `NsCtor` |
| a qualified name `A.n` | `EVar "A.n"` | `ERef "A.n" (Global i)`; the alias is gone |
| a generated prelude reference | `EVar "$core.n"` | `ERef n (Global i)`, `i` declared in `core` |
| a constructor in a pattern, a record construction or a variant update | the name alone | the name and its origin, in the field §3.3 describes |
| a type head, an interface in a constraint, an effect label | the name and `OriginUnresolved` | the name and its origin (today's `TyConOrigin` stamp, unchanged) |

The spelling stays in the node for diagnostics. No stage after resolve compares it.

`ERef` replaces `EVarId`, which is already an arm of every exhaustive match over `Expr`,
so the change adds no arm. `EVarAt` leaves with `Addr` under `Names: NM4`, when Core IR
carries the identity (fact 4 of §1).

Which namespace an occurrence is looked up in follows from where it stands: a lowercase
name in an expression is looked up on the value ladder, and whether the answer is a
value or a method is the ladder's output (L5), not its input.

### 3.3 Constructors, types and interfaces keep an origin field

A term variable has two possible answers, a local or a declaration, so it needs
`NameRef`. A constructor, a type head or an interface name can only denote a declaration,
and the parser builds those nodes with the name inline. They carry a `TyConOrigin`
field, as `TCon` and `Constraint` already do, which the parser writes as
`OriginUnresolved` and resolve fills. `PCon`, `PRec`, `ERecordCreate` and
`EVariantUpdate` gain that field. `mkIdent` (`ast.mdk:383`) stays the one conversion from
the field to an `Ident`.

This keeps one carrier for "the parser wrote a name, resolve says whose it is" instead of
adding a second, and keeps `Ident` total: there is still no way to build an `Ident` for a
name nobody resolved.

### 3.4 An unresolved occurrence means an error was reported

Resolve does not stop at its first error, and `medaka doc` and `medaka lint` still
typecheck a module that had one; `check`, `run`, `build` and `test` report the
resolve error without a typechecked tree of it. So a tree that leaves resolve
can contain a name resolve could not answer.

That occurrence stays an `EVar`. The contract is: **an `EVar`, or an `OriginUnresolved`
head, in resolve's output corresponds to exactly one reported `ResError`.** Clause 1's origin half checks it: `compiler/frontend/resolved_check.mdk` reports an `OriginUnresolved` head that resolve left in a module it accepts. The
typechecker gives it a fresh type and reports nothing (law A5: the error already
exists). Lowering refuses it, and lowering is never reached, because every verb that
executes or emits refuses a program with a resolve error.

GHC does the same with `HsUnboundVar`. A dedicated `Unresolved` arm of `NameRef` was
considered and rejected: `TyConOrigin` has such an arm, and `ast.mdk:248-303` records what
it cost to keep it from being read as an identity.

### 3.5 Generated names

Desugar runs before resolve (decision D2 of the epic), so a reference it generates is
resolved like any other, through a spelling no user can write: `$core.n` for a prelude
declaration (`preludeAlias`, `ast.mdk:1950`). A binder it generates takes an unspellable
name under `Names: NM1`. Both are stopgaps that the identity makes harmless: after
resolve the binder has a `BinderId` and its reads say `Local` of that id.

A pass that runs after resolve may not write a spelling and hope. It mints a `BinderId`
with `freshBinderId` and builds `ERef name (Local b)`, or builds `ERef name (Global i)`
from an `Ident` it was handed. The census found about two dozen families of generated names after
resolve (`$dict_<fn>_<slot>`, `$eta_<i>`, `$or<i>`, `$grant_arg_<k>`, the optimiser's
`$rn` and `$inl<n>` suffixes, the mangler's `$pm`). Under `Names: NM4` each either
becomes a fresh binder or disappears with the scope set that needed it.

### 3.6 What resolve does not answer

- **A record field.** A field label is not a bare binding (L2). Two records of one module
  may share a label, so a field is identified by its owner's `Ident` and the label, and
  the owner is known only from the receiver's type. That is the typechecker's answer,
  published as it is today (`EvHead`). Resolve fills the owner where a constructor names
  it: record construction and record patterns.
- **A type variable.** It is local to one signature or declaration and never crosses a
  module or reaches a symbol. It stays a spelling.
- **An operator.** It denotes its prelude method (L7) and is already dispatched by
  evidence, not by name.
- **Dispatch.** Which impl a method occurrence selects is the solver's answer. Resolve
  says only that the occurrence is that method.

### 3.7 The validator

One function over resolve's output, run on every verb, and again after each pass that
rebuilds the tree before lowering:

1. On a module with no resolve error, no `EVar` and no `OriginUnresolved` remains.
2. Every `Local b` names a binder whose scope encloses the occurrence.
3. Every `Global i` names a declaration of the module graph, in the namespace `i` says.
4. No two binders in one scope share a `BinderId`, and the alternatives of an or-pattern
   share theirs (`sharedBinderId`, `frontend/desugar.mdk:1653`, already does this).

Clause 2 is what makes a pass that rebuilds a tree badly a refusal and not a wrong
value. It does not reach the two S0 issues #5261 adopted as scope faults, because
neither is one:

- #4677 (a record pun in a lambda parameter does not bind its field) is the parser.
  `exprToPat` has no arm for a record pattern, so `B2 { k }` in a lambda parameter falls
  to the catch-all at `frontend/parser.mdk:332` and becomes a wildcard.
- #4080 (a guard fall-through arm reads an earlier arm's binder) is desugar. `guardChain`
  (`frontend/desugar.mdk`) lowers `| p <- e, q = body` to a match whose `p` arm holds
  a copy of every later arm, so a later arm's free `y` sits inside the scope of `p`'s
  `y` before resolve sees the tree. Resolve answers that tree correctly. The fix is the
  match-arm shape the or-pattern branch already uses, `match e | p <later guards> => body
  | _ => els`: the fall-through `els` stays outside `p`'s scope, in tail position, and
  its clause sentinel stays in the clause. A join point (a lambda over unit) is unsound,
  because every engine reads a sentinel under a lambda as that lambda's own. It belongs to `Names: NM1` (a generated name cannot be captured) as a third kind of
  capture, by generated structure, beside generated binders and generated references.

`core_validate` gains clause 2 for Core IR under `Names: NM4`.

### 3.8 The type of the boundary

Resolve's output is a value of a type only resolve can construct. `ResolvedModule` is one module's declarations, resolve errors and exports; `ResolvedProgram` is the prelude key, the runtime and core it resolved against, and the modules in dependency order. Both are `export data` in `compiler/frontend/resolve.mdk` and their constructors are private to it. The producers are `resolveFile`, `resolveGraph`, `resolveModuleIn` (the pass cache's one module), `assembleResolved` and `restrictResolved`; the readers are `resolvedModules`, `resolvedErrorsByModule`, `resolvedModuleErrors`, `resolvedExports` and `resolvedRejectedModules`.

Every typecheck drive in `compiler/types/typecheck.mdk` takes a `ResolvedProgram`. A front door that skips resolve has no input to give a drive, so it does not compile. #4956 (the resolve-less driver panics on an unbound method) and #3934 (`test --engines eval` resolves a user's `empty` to the prelude's) were possible because the drives took raw trees. A method nothing binds in a module resolve rejected is a `T-UNBOUND` diagnostic; a miss in a module resolve accepted still panics (#1897).

## 4. Where the answer lives: the measurement

#5260 asked for one measurement: the identity as a field of the tree, or a side table
keyed by node.

A side table needs a key, and a variable occurrence has none. `EVar` carries a string
and nothing else; its `Loc`, where an `ELoc` wraps it, is shared by every node desugar
mints at one site. So the side table is the tree field plus a table: the node must gain
an occurrence id in either design, and the table is paid on top.

Both arms were built on the value namespace for locals, the case with no identity today,
by extending `stampExpr`:

- **tree:** a local occurrence carries its binder's ordinal in the node.
- **table:** a local occurrence carries a fresh occurrence ordinal, and a per-module map
  from that ordinal to the binder's ordinal is filled as the walk goes.

`medaka check compiler/driver/medaka_cli.mdk`, the compiler's own source:

| arm | allocation | against base | CPU-seconds, five runs | user instructions, two runs |
|---|---|---|---|---|
| base | 12,343 MB | | 28.9 to 33.3 | 90.8 G, 93.2 G |
| tree | 12,340 MB | -0.03% | 31.0 to 34.4 | 93.2 G, 93.5 G |
| table | 12,441 MB | +0.79% | 29.4 to 36.5 | 90.3 G, 90.5 G |

Allocation is deterministic to five digits and is the verdict. The tree arm allocates
slightly less than the base because it inserts a pattern's binders into the scope
directly, where the base first builds the list of their names. The table arm pays for
the map; it was measured with writes only, and a reader would add a lookup per
occurrence. CPU time and instruction counts were taken on the shared box with the
runs interleaved and do not separate the arms: the spread within one arm is wider than any gap between two. Against #4082 (the
binder-id minting walk costs +1.19% allocation), the tree arm adds nothing.

Each arm's binary then built the compiler from one common source. The three `.ll` files
(1,995,486 lines) are identical except for 25 string constants that hold the absolute
path of the arm's own `stdlib/` directory.

The type-constructor stamps record a second reason for the tree (`resolve.mdk:4992`): a
tree crosses module boundaries. An interface method's declared type is elaborated under
the implementing module, and a type alias's right-hand side is expanded in the module
that uses it. An identity that travels with the node is right
under any reader; a table is right only when the reader holds the writer's table. The
same holds for term variables.

**Chosen: the tree.**

What an interface file has to serialise follows: a `BinderId` and an `Ident` wherever
the tree has one. `frontend/ast_codec.mdk` already writes both (`:114`, and `identNode` in
`types/interface_sexp.mdk`), and already rebases binder ordinals when it loads a shipped
tree (`reserveBinderOrdinals`, `desugar.mdk:1540`); an occurrence is rebased by the same
function because it holds the same `BinderId`.

## 5. The producer

### 5.1 One walk

Resolve's check walk (`checkExpr`) and its stamp walk (`stampExpr`) each thread a scope
and each visit every expression. They become one walk that returns the rewritten
expression and its errors. The typechecker no longer calls `stampTopScope`,
`stampDeclWith` or `stampClauseWith`; it reads the tree.

The scope that walk threads is one map from a spelling to a `NameRef`. Rung 1 is
inserted by the walk as it passes each binder. Rungs 2 to 5 come from `name_scope`,
which is extended from values and methods to constructors, types, interfaces and effect
labels, and is told the `ModuleId` of the module it scopes. `Env`'s bare-name sets and
its four ambiguity lists are then projections of that scope and are deleted.

### 5.2 The order of the work

Each step leaves the emitted IR identical to its base, so each is checked by a two-arm
differential and by the selfhost fixpoint.

| step | change | issue | reads the answer |
|---|---|---|---|
| a | `ERef` replaces `EVarId`. The existing stamp walk, still called from the typechecker, gives every local occurrence its `BinderId`. `PropParam` gains one. The validator's clauses 2 and 4 run. The two dead stampers are deleted. | #5261 | nothing new; `ERef n _` is read as `EVar n` was |
| b | The stamp walk takes the module's `NameScope` and gives every top-level occurrence its `Ident`. `name_scope` covers the remaining namespaces. Constructors in patterns gain their origin field. Clauses 1 and 3 run. Cut into sub-steps b1 to b8 in §5.4. | #5262 | nothing new |
| c | The walk moves in front of the typechecker and merges with the check walk. `ResolvedModule` is the typecheck drivers' input. The mark pass reads `Global (Ident NsMethod …)` instead of asking `scopeClassIn`. | #5263 | the mark pass |
| d | `refindex`, the LSP and rename read the tree. | #5264 | tooling |

Step a is first because it is self-contained: binders already have ids, the walk already
exists, and the measurement in §4 is that step's cost. Step c is last among the three
because it is the one that changes which pass the typechecker's pre-inference analyses
see: they read `EVar` today and will read `ERef`.

### 5.3 Every front door

Every door that reaches the typechecker, with the producer that makes the `ResolvedProgram` its drive takes. `openWalk` (`frontend/resolve.mdk`) is the walk that guards no module and `keyedWalk` the same with a prelude key. `internalFrontWalk` (`driver/diagnostics.mdk`) is the keyed walk over the graph's test siblings, still guarding no module; `guardedFrontWalk` is that walk guarded, lifting the guard for every module under its `allowInternal` flag, else for the modules it is handed. A door that judges trust sets the walk's `rwAllowInternal` from `entryTrust`'s `etTrusted` or hands `guardedFrontWalk` the modules `projectTrust` names.

| door | driver | resolve |
|---|---|---|
| `check`, `run`, `check-policy`, the LSP and `check --json` faces | `frontEnd`, `driver/diagnostics.mdk` | `resolveFile` (one file) or `resolveGraph`; the `DriveUnblocked` policy resolves per module through the pass cache (`resolveModuleIn`, `assembleResolved`) and drives `restrictResolved` of the modules a rejection does not block |
| `build`'s gate, the VM package harness | `frontGate`, `driver/front_gate.mdk`; `runVmPackage` | `gateResolve` (`resolveFile` or `resolveGraph`); the value is `FrontGraph.fgResolved`, handed to the child as `ResolvedByGate` |
| the test engines' emitter child | `runEmitAsked`, `driveModulesGo`, `entries/entry_support.mdk` | gated: the gate's value (`ResolvedByGate`). Ungated: `resolveGraph` once, and `refuseResolved` refuses a program that resolve rejected before any drive, with the text and exit code `build`'s gate gives (`resolveRefusal`, `driver/front_gate.mdk`) |
| `test`, exempt modules | `singleFileGate`'s exempt arm, `tools/test_trees.mdk`, and `exemptResolveGate`, `tools/test_gate.mdk` | the single-file arm resolves with `resolveProgramG2` (no walk) under `internalGuardFor` over `entryTrust`'s verdict; `exemptResolveGate` reads the errors of the written graph, which `prepareMulti` resolved once with `resolveGraph` over `guardedFrontWalk`, the guard lifted for the modules `projectTrust` names; `exemptGateFail` refuses on resolve's errors |
| `test`, the single-file gate's drive | `singlePairDrive`, `tools/test_trees.mdk` | the gate's `FrontNamedFile` value, driven under the loader's module id; a target that is the prelude is resolved again against an empty prelude |
| `test`, the graph arm's gate | `gatedDrive`, `tools/test_trees.mdk` | `DriveUnblockedOf` over the written graph, the value `prepareMulti` resolved once; no pass cache |
| `test`, the doctest phase | `examplesResolved`, `singleExamplesResolved`, `tools/test_trees.mdk`; synth bindings by `buildSynthDecls`, `tools/doctest.mdk` | the graph arm resolves only the entry again, over the written graph's value (`injectedResolved`, `resolveLastAgain`: the entry's decls with the synth bindings appended, against the exports of the modules before it); the single-file arm resolves the injected tree once. The value serves the examples' verdict and the interpreter's drive of that tree (`forceInjected`, `runChosen`'s `DtSingle`). When an example is rejected the drive resolves the judged tree itself |
| LSP project hover miss | `projectEntryAnalysisOr`, `driver/diagnostics.mdk` | `servedResolve`, through the pass cache the publish filled |
| LSP single-document hover miss | `docEnv`, `tools/lsp.mdk` | `resolveFile` over `internalFrontWalk` |
| the playground | `queryResult` (hover), `analyzeSingle`, `analyzeMulti`, `doEmit`, `entries/playground_main.mdk` | `queryResult`: `resolveFile` over `internalFrontWalk`; the multi-module emit drives the value its analyze resolved (`analyzeProjectResolved`, `driver/diagnostics.mdk`) and resolves nothing again; the single-module emit resolves the loader's module itself, because its analyze drives the file as `__user__`, a name `originPhrase` and `qualifiedIfaceLabel` (`types/tc_diag_text.mdk`) read, and driving it under the loader's id changes the playground's wording |
| `interface write` | `elaborateCore`, `tools/interface_cmd.mdk` | a value with no module, over `openWalk` |
| the REPL | `runPipeline`, `tools/repl.mdk` | the guarded `sessionWalk` (`tools/repl.mdk`): `openWalk` with the guard on and the session module trusted as the session's `EntryTrust` says |
| `medaka snapshot` | `workerRender` → `workerStages`, `tools/snapshot.mdk` | each of the four sections resolves its own tree over `openWalk`; the sections render no resolve output |
| `check-policy`, `package_build`, `package_fixture`, `vm_probe.checkVm` | `analyzeLoaded`, `driver/medaka_cli.mdk`; `tools/package_build.mdk`; `tools/package_fixture.mdk`; `driver/vm_probe.mdk` | `check-policy` takes the front end's value (`analyzeProgram`, `tools/check_policy.mdk`); the others resolve their program with a producer over `openWalk` (`package_build` over the keyed walk) |
| the entries (`check_batch`, `profile_main`, the typed emit and probe drivers) | `compiler/entries/*` | a producer over `openWalk`, once per drive |
| `entries/native_doctest_probe_main.mdk` | `runProbe` → `runNativeDoctests`, from a raw `doctestBatch` | none: it is not a door of `medaka test` and exists so `test/typecheck_compiler_source.sh` typechecks `tools.native_doctest`; the doctest verdict is `examplesResolved` and `singleExamplesResolved` |

No door reaches a drive without a `ResolvedProgram`: the drives take one (§3.8), so a door with none calls a producer. Two doors still resolve one tree twice in one process: `medaka test --engines eval stdlib/core.mdk`, where `singlePairDrive` resolves the written prelude again against an empty prelude, and the playground's single-module emit (the analyze and the emit read the file under two module ids; MedakaLang/medaka#5432). It stays: the executing drives (`run`, `vm`, `build`; the snapshot evaluator and the typed entries were not probed) need the prelude for a core-shaped target, so the rule cannot move into `resolveFile` (MedakaLang/medaka#5430). The ungated emitter child resolves in its own process and refuses a program resolve rejects; its resolve costs about 3% of the instructions of a native `medaka test` over `stdlib/string.mdk`, because its drive reads its trees from the value.

The doors that resolve one file (`resolveFile`: `check` of one file, the LSP's `docEnv`, the playground's hover, `medaka snapshot`, the test command's single-file arm) build no `NameScope`: `buildEnv` sets `bareScope = None`, where the graph path keeps the scope `buildEnvMM` built. The mark pass does build one for such a file, so at `c1d78cb4d` a single file has a mark-pass scope and no resolve scope. Sub-step b3 (§5.4) gives these doors resolve's scope; until it lands, no reader may move from the mark pass's scope to resolve's.

### 5.4 Step b in sub-steps

**What step b starts from.** The typechecker marks before it stamps. `checkBodyImpl` mints the stamp's top-level table and begins marking (`checkBodyImpl`, `types/tc_module.mdk`); each binding group is marked, then its marked clauses are stamped into a twin that inference reads (`markGroupClauses`, then `stampGroupClauses`, in `processSCC`); the tail declarations are stamped after they are marked (`stampTailDecls`, in `checkBodyImpl`). The tree the typechecker returns is the marked, unstamped one; the stamped twin is read by inference and dropped. The mark pass turns a method or dictionary name `EVar n` into `EMethodAt n` or `EDictAt n` (`rewriteArgScoped`, `types/tc_mark.mdk`) and has no `ERef` arm, because no stamped occurrence reaches it (the comment in `rewriteArgScoped`); the stamp passes the marked nodes through (`stampExpr`, `frontend/resolve.mdk`). The mark pass is per group because the dictionary-name set grows as groups generalize, and it marks a group a second time after inference for the recursive calls the group promoted (`markRecursiveOccurrences`, `tc_mark.mdk`). Two scopes answer rungs 2 to 5: resolve's, built in `buildEnvMM` on the graph path only, and the mark pass's, built per unit from the mangler's surfaces (`unitScopesOf`, `tc_mark.mdk`).

**The measurement that decides N8.** Two arms were built on scratch trees from `c1d78cb4d`, each with its own `make medaka`:

- **stamp first:** `checkBodyImpl` stamps the whole module once, before any group is marked (`map (stampDeclWith top) prog`); `rewriteArgScoped` gains an `ERef n _` arm that marks a stamped occurrence exactly as it marks `EVar n`; `stampGroupClauses` and `stampTailDecls` are no longer called, so inference reads the one marked, stamped tree and the typechecker returns it. The tree that leaves the typechecker now carries `ERef` occurrences, which every later stage already reads as `EVar` (`eval/eval.mdk:1526`, `ir/core_ir_lower.mdk:206`, `types/private_mangle.mdk:1731`). One reader did not: the interface writer's binder census counts every `BinderId` the relocation walk visits (`binderSpan`, `binderRunIs`, `types/prelude_elab.mdk:568-619`), and that walk visits an occurrence's `Local b` as well as its binder (`relocExpr`, `prelude_elab.mdk:525`), so `medaka interface write stdlib/core.mdk` refused the arm's prelude ("the trees' binder ordinals are not one contiguous run", `tools/interface_cmd.mdk:258`). The arm counts each ordinal once; the sub-step counts binder sites only.
- **the marked node carries an identity found by the mark pass:** marking stays first, and each `EMethodAt` or `EDictAt` the mark pass mints looks up the `Ident` it would carry in the mark pass's own scope. The arm adds the lookup and counts its answers; it adds no field, so it costs less than the real arm.

`medaka check compiler/driver/medaka_cli.mdk` on each arm's binary, allocation read from the collector at exit (`GC_get_total_bytes`, two runs each, the compiler's source identical in every tree, base `c1d78cb4d`):

| arm | allocation | against base | IR of the compiler, same source |
|---|---|---|---|
| base | 11,477.9 MB | | |
| stamp first | 11,467.5 MB | -0.09% | byte-identical to base |
| marked node carries an identity | 11,483.2 MB | +0.05% | byte-identical to base (no tree changes) |

Each arm's binary built the compiler's entry from one source tree and one `stdlib/` (`MEDAKA_ROOT` set to it), so the three IR files are comparable byte for byte. The stamp-first arm builds no per-group stamped twin. The same arm's binary gives the base's output on `check`, `run`, `run --engine vm` and `build` for the sprint's probe programs: one program per rung of the value, constructor and type ladders, and the reproductions of #4313 and #2640.

The second arm found an identity for only some of the markings on that check. Of the misses, some are the module's own declarations, which the mark pass's scope names under module `""` and `mkIdent` refuses (`frontend/ast.mdk:399-402`), and the others are spellings its `bareBinding` (`frontend/name_scope.mdk`, rungs 2 to 5) binds to nothing. An identity found that way is a second answer to the question the stamp answers, from a second scope (law A4), and it needs that scope to stay; the stamp already holds the own module's top level (`stampTopScope`, `frontend/resolve.mdk`) and reads resolve's scope from b5 on.

Steps b and c need not merge: the stamp-first arm reaches identity with the walk still called from the typechecker, and the pre-inference analyses still read the unstamped `prog` (`checkBodyImpl`, before it mints the stamp's top-level table). Moving the walk into resolve is what changes their input, and it stays step c.

**The sub-steps.** Each leaves the emitted IR identical to its base. "Census" is `check --json` over every tracked `.mdk` outside `compiler/` and `medaka test --engines eval` over every file with an example, a property or a `test` block, base against head, each arm in its own tree; it covers the four file classes the typechecker's module driver reaches (doctest, property, `test` block, no example).

| sub-step | change | issue | validator clause | proved by | reads |
|---|---|---|---|---|---|
| b1 | Stamp first (N8): the module is stamped once before it is marked; the mark pass reads `ERef n _` where it reads `EVar n`; one tree is inferred and returned; the binder census counts binder sites | #5262 | none new: clauses 2 and 4 run over the one tree (`groupRefFaults`, `tailRefFaults`) | same-source IR identity of the compiler build; `medaka interface write stdlib/core.mdk`; the census; allocation of `check` on the compiler at or below base | the mark pass reads a stamped occurrence by its spelling |
| b2 | The scope travels in `ResolvedModule` (N9): resolve keeps the `NameScope` `buildEnvMM` built; the drive's arguments hold the `ResolvedProgram` in place of its three projections (`driveArgs`, `types/typecheck.mdk:2342-2351`) | #5262 | none | IR identity; `lsp_warm_session` (the pass cache serves a `ResolvedModule`, `driver/diagnostics.mdk:2349-2369`) | nothing new |
| b3 | The single-file path builds a scope (`buildEnv`), reporting no error the graph path's `importOwnNameErrors` would not | #5262 | none | the census, single-file programs included; verdict parity | nothing new |
| b4 | The mark pass reads resolve's scopes (N11): `unitScopesOf`, `scopeOfUnit` and `unitScope` are deleted and `msScopeClass` and `msAliasKey` are built from the drive's scopes; a test sibling's view of its subject is built from the subject's written declarations | #5262 (law A4) | none | IR identity; the census; `diff_compiler_dict_semantics`, `_ir`, `_permute` | the mark pass reads resolve's scope |
| b5 | The stamp reads the scope: the stamp's top table answers rungs 2 to 5 and the qualified spellings from the module's `NameScope`, so an imported, prelude, generated (`$core.n`) or qualified value or method occurrence, and a bare constructor in an expression, becomes `ERef n (Global i)` | #5262 | 3 | IR identity; the census; no clause-3 fault on the compiler's own graph | nothing new; landed in NM10 (§5.5) |
| b6 | The marked nodes keep the reference they consumed: the field is `EMethodAt String NameRef EvId` and `EDictAt String NameRef EvId`, the `NameRef` of the `ERef` the mark pass read, never one looked up in a scope. The field is total (no `Option`): the mark pass leaves an `EVar` unmarked, so a module resolve rejected keeps its `EVar` and `doc` and `lint` reach it. The interface file's elab format version moves from 10 to 11 | #5262; #5266 reads it | 3, over the marked nodes | IR identity | nothing new |
| b7 | The origin field of §3.3 on `PCon`, `PRec`, `ERecordCreate` and `EVariantUpdate`, written `OriginUnresolved` by the parser and filled by resolve, in one merge (N10): the alias strip fills an alias-bearing module's heads from the spelling written (`unqualPatHead`, `unqualRecordHead`), and the term stamp fills the rest (`stampPat`, `fillRecordNode` through `headOrigin`). Landed in names-nm12 (§5.5, Fourth) | #5262 (N5) | 1 | IR identity; clause 1 over the census | nothing new |
| b8 | The type, interface and label namespaces: the prelude rung, the stamp reading the scope, the old producer deleted | #5262 (step b's last item), #5547 | 1 | IR identity; the origin dump over the census equal to the cut's | nothing new; landed in names-nm13 (§5.5, Fifth) |

b5 needs `name_scope` to answer an `Ident` for the module's own declarations and to answer constructors (the names-nm8 sprint's changes to `name_scope`, merged before step b). b4 needs b2 and b3. b1 needs nothing and can be cut first.

**b1 at slice depth.** Files: `compiler/types/tc_module.mdk` (`checkBodyImpl`'s stamp; `processSCC`'s stamp of each group; the stamp of the tail; `stampGroupClauses` and `stampTailDecls` deleted), `compiler/types/tc_mark.mdk` (`rewriteArgScoped`'s `ERef` arm; the comment on that arm and the `ERef` leaf go), `compiler/types/prelude_elab.mdk` (`binderSpan`, `binderRunIs`), `compiler/frontend/resolve.mdk` (`stampClauseWith` loses its only caller, and deleting it is a removal from the LEG A golden of `frontend.resolve` that the packet must license; the stamp's header says where it runs). No new export. The shared functions it changes and their callers: `rewriteArgScoped` is reached through `markClauseWith` from `markGroupClauses` (the schedule), `recMarkMembers` (`markRecursiveOccurrences`, after inference) and `markTailDecls` (the tail and `tc_mark_test.mdk:487`), each fed by every typecheck drive, so by the census; `binderSpan` and `binderRunIs` are called by `medaka interface write` (`tools/interface_cmd.mdk:255`), by `preludeDeclsOf` and its check (`types/prelude_decls.mdk:64`, `:168-169`), by `preludeElabOf` (`prelude_elab.mdk:85-87`) and by `driver/interface_files_test.mdk:92`, fed by `diff_interface_onoff` and the build's own `interface write` of the prelude. Gates: `./medaka gate explain` on `tc_mark.mdk`, `tc_module.mdk` and `prelude_elab.mdk` names, among others, `diff_compiler_dict_semantics` (and `_ir`, `_permute`), `diff_compiler_selfproc`, `diff_compiler_engines_part1` to `_part3`, `diff_compiler_vm_parity`, `diff_interface_onoff`, `diff_compiler_shadow_semantics`, `diff_compiler_import_order` and `lsp_warm_session`. LEG A: `types.tc_mark` moves only if a top-level binding's type changes, which b1 does not intend. The prelude's interface files change bytes: the arm's `stdlib/core.mdke` grew, because its trees now hold occurrence references, which `ast_codec` already writes; the compiler fingerprint keys the files (§7.1). Refusal moment: a marked tree whose stamped occurrence the mark pass decides differently from its spelling (the arm found none on the compiler); an occurrence the stamp gives `Local` that the mark pass's `bound` map does not hold, or the reverse; a reader after the typechecker that matches `EVar` and not `ERef`.

### 5.5 The names sprints

Each is sized for one review; each slice leaves the compiler's IR identical (same source, one `stdlib/`) and runs the census of §5.4.

**First: one scope, stamped first.** Question: does the typechecker stamp a module once, before it marks it, and read the one scope resolve built? Depends on: the names-nm8 sprint merged (it changes `name_scope`'s answers to `Ident`s). It landed as names-nm9-one-scope-stamped-first: b1, then b2, b3 and b4 as ONE slice (the single file's scope reports nothing and cost +2.16% of `check` alone, so only the mark pass's own scope going pays for it; the sum measured below base on every small workload), and the scope reaches the mark pass as answer functions on a `DriveInputs` field (`diScopeAnswers`), because `types/tc_types` cannot import `frontend.resolve`.

| slice | surface | acceptance | depends on |
|---|---|---|---|
| b1 stamp first | `types/tc_module.mdk`, `types/tc_mark.mdk` (+ `tc_mark_test.mdk`: a stamped occurrence marked as its spelling), `types/prelude_elab.mdk` (+ a binder-census cell with an occurrence reference), `frontend/resolve.mdk` (the stamp's header) | §5.4's b1 row; allocation of `check` on the compiler at or below base | none |
| b2 the scope travels | `frontend/resolve.mdk` (`ResolvedModule` keeps the scope; the constructor stays private, §3.8; a reader by module id), `types/typecheck.mdk` (`DriveArgs` holds the `ResolvedProgram`: lines leave, D1), `types/tc_mark.mdk` (`markSetsOf` takes the scopes) | IR identity; `lsp_warm_session`; `typecheck.mdk` does not grow (D1) | b1 |
| b3 the single-file scope | `frontend/resolve.mdk` (`buildEnv`) | the census over every single-file door's programs: no verdict, code or message moves; `check --json` and the LSP `docEnv` give the same answer for one file | b2 |
| b4 the mark pass reads resolve's scope | `types/tc_mark.mdk` (`unitScopesOf`, `scopeOfUnit`, `unitScope` deleted), `types/tc_scope.mdk` if a reader of `msAliasKey` moves | IR identity; the census; `diff_compiler_dict_semantics`, `_ir`, `_permute`; `check` instructions on the compiler at or below base; the test-sibling cells of `tc_mark_test.mdk` | b2, b3 |

**Second: every top-level occurrence carries its identity.** Question: after resolve's scope is read by the stamp, does every value, method and constructor occurrence carry its `Ident`, and do validator clauses 1 and 3 hold on every verb? Depends on: the first sprint.

| slice | surface | acceptance | depends on |
|---|---|---|---|
| the namespace rules (N13) with MedakaLang/medaka#5443 | `name_scope.importRung`, `frontend/visibility.mdk` (the newtype's type name is not a constructor binding of an import), `docs/spec/SHADOW-SEMANTICS.md` lines 9-14 (where the ladder lives) | a fixture per row of the names-nm8 census rule table (every effect-label row and the explicit-beside-wildcard rows for constructors and types are unpinned today); a per-engine census class, because the change turns a rejection into an acceptance; `diff_compiler_shadow_semantics`, `diff_compiler_import_order` | the first sprint |
| b5 the stamp reads the scope | `frontend/resolve.mdk` (`StampEnv`, `stampTopScope`), `frontend/name_scope.mdk` if a query is missing, `types/tc_module.mdk` (the scope handed to the stamp) | IR identity; the census; validator clause 3 on the compiler's graph and the census; the probe programs of §5.4 unchanged on `check`, `run`, `run --engine vm`, `build` | first sprint |
| b6 the marked nodes keep their reference | `frontend/ast.mdk` and every match over the two nodes | IR identity; clause 3 over the marked nodes | b5 |
| b7 the origin field | `frontend/ast.mdk`, `frontend/parser.mdk`, `frontend/resolve.mdk` (the alias strip and the term stamp fill it), the match sites (`git grep -w` over `compiler/` for each of the four constructors) | IR identity; validator clause 1 on every verb over the census | b5 |

> The second sprint landed as NM10, cut differently from the table: (1) the namespace rules. N13 row (ii), an explicit import of a name the module declares is an error, holds in all four namespaces; row (i), an explicit import beats a wildcard import of the spelling, holds for types, interfaces and effect labels, in the scope and in the type-origin stamp's import layer. Row (i) for constructors is deferred: the engines select a constructor by spelling and import order, and the base refuses every program that sees two same-named constructors of different modules, even through an alias (`strippedCtorAmbiguity`), so the constructor namespace keeps explicit and wildcard at one rung until constructor identity reaches the consumers (`Names: NM4`; MedakaLang/medaka#1319, MedakaLang/medaka#4115). MedakaLang/medaka#5443 is fixed for a wildcard import and for `import a.{N}` (no import binds a constructor spelled like the imported module's newtype); through a re-export hub it still rejects, and that shape stays open on the issue. (2) b5, in two slices: the stamp asks the scope for what its locals and its top table miss, so an imported, prelude, generated (`$core.n`), alias-qualified or own-interface value or method occurrence, and a constructor in an expression, leaves the typechecker as `ERef n (Global i)` with its spelling unchanged. The mechanism is in `docs/spec/SHADOW-SEMANTICS.md` (NS1-NS5) and the module comments of `name_scope`, `resolve` and `tc_mark`. (3) Validator clause 3. `resolved_check` takes a predicate, `MarkSets.msDeclared`: whether a declaration of the module graph provides an `Ident`. It lives on `MarkSets` so that `resolved_check` reads no scope and holds no index type; no runtime `Global` reaches a typechecked tree, and clause 3 shows no fault on the compiler's graph or on the census.
>
> **Third: references on the marked nodes, the catalog, core's scope, clause 1's term half.** Landed as names-nm11, the term half. The catalog rung answers a runtime extern as `Ident NsValue runtime n` at the prelude rung, and `True` and `False` are `Ident NsCtor builtin` identities, not `Global` references to prelude declarations. Core has a scope in every drive: `resolvedCoreScope` builds it, and `scopeAnswersOf` answers `""` and `core` alike (`frontend/resolve.mdk`, `types/tc_mark.mdk`). Validator clause 1's term half, `UnresolvedName` and `clauseOneIn` (`frontend/resolved_check.mdk`), runs on every accepted module. Clause 1 landed split by node kind: the term half now, the origin half with b7. b6 landed: `EMethodAt` and `EDictAt` keep the `NameRef` of the occurrence they mark (the `ERef`'s the mark pass read, or the builtin class's for an operator or literal), and the mark pass leaves an `EVar` unmarked. Still open: b7, the origin field of §3.3 filled by resolve's origin stamp; the Fourth paragraph records what the fourth sprint answers for it. Depends on: the second sprint.
>
> **Fourth: the origin field, the type-origin stamp, clause 1's origin half.** Landed as names-nm12, the origin half. In the order it landed: an own constructor `Ref` answers over the catalog's extern `Ref`, because a constructor occurrence is answered by the constructor row, not by the value row (MedakaLang/medaka#5520); a member list and a dotted import bind no constructor, `T(..)` is the constructor import, and the engines' own binders moved with that rule (`memberCells` in `compiler/eval/eval.mdk`, `compiler/types/private_mangle.mdk`); a record head reached through a plain member is answered from the type namespace after the constructor answer, as the type column of SYNTAX.md's table gives (MedakaLang/medaka#5478, MedakaLang/medaka#5443). b7 landed: `PCon`, `PRec`, `ERecordCreate` and `EVariantUpdate` carry `TyConOrigin` right after the name; the parser writes `OriginUnresolved`; the alias strip fills an alias-bearing module's heads from the spelling written, and resolve's term stamp, which runs after it, fills every head still unresolved. Clause 1's origin half runs inside the term half's body walk, so it adds no walk. The elab format is 12 (`compiler/types/prelude_elab.mdk`).
>
> **Fifth: the type, interface and label namespaces (names-nm13).** The scope has a prelude rung for them: `PreludeNames` holds core's exported types, interfaces and effect labels by declaring module and the language's builtin heads and labels as identities of the builtin origin, below every own declaration and import, binding no ambiguity and naming no importer (`compiler/frontend/name_scope.mdk`, `preludeNsBindings`, the last arm of `namespaceBinding`). The type-origin stamp reads it: `stampGraphTyOrigins` (`compiler/frontend/resolve.mdk`) fills every type head, interface occurrence, effect atom and kind authority from the module's scope (`ScopeAnswers.saNamespace` in `compiler/types/tc_types.mdk`, filled by `scopeAnswersOf` in `compiler/types/tc_mark.mdk`); the alias strip shortens `A.x` only when the scope binds the dotted spelling as an identity of the namespace being stripped (`bindsIn`), so a qualified value stays qualified; the runtime catalog's signatures are stamped from the prelude rung (`saPrelude`); and the old producer, an export table threaded through the graph under a last-wins precedence fold, is deleted, so one producer answers type identity. Resolve's own check of a constructor-spelled expression occurrence asks the same scope (`unboundCtorErrs`, `compiler/frontend/resolve.mdk`), so a `newtype` constructor imported as a plain member is one resolve error, `R-UNKNOWN-CTOR` (MedakaLang/medaka#5541). **What stays open:** constructor row (i) of N13 waits for constructor identity in the consumers (`Names: NM4`; MedakaLang/medaka#1319, MedakaLang/medaka#4115); step c of §5.2.
>
> **Sixth: the record head is a constructor occurrence (names-nm14).** A record head (`R { .. }` in a construction or a pattern, `R { v | .. }` in an update) is a constructor occurrence in every import form and for an own type, answered by the scope's constructor namespace (`compiler/frontend/resolve.mdk`), as `R 5` is. So `import m.{R}` or `import m.R` leaves the head unbound: the program gets one `R-UNKNOWN-CTOR` at the head, with the remedy `import m.{R(..)}`, and a record-head pattern takes the same route (MedakaLang/medaka#5574). The contest between a head's type and another import's constructor is deleted, so a head's ambiguity is the constructor namespace's alone. The remedy of an unbound constructor is read from the type's declaration (`typeDeclOf`, `compiler/frontend/visibility.mdk`; MedakaLang/medaka#5573). The typechecker reads the record by the head's stamped constructor module (`lookupHeadRecord`, `compiler/types/tc_env.mdk`), so a field-less head whose bound constructor is not that record is `T-UNKNOWN-RECORD` (a head that writes a field the bound constructor lacks is judged by resolve: `R-UNKNOWN-FIELD`, or `R-FIELD-NOT-IN-RECORD` when another record owns the field). The mirrors are deleted (`private_mangle`'s head pass, `refindex`'s `nsRecordHead`, `saHeadReference` merged into `saNamespace`), which fixes the LSP answer for an own constructor beside a member's type (MedakaLang/medaka#5540). The identity rename key's per-occurrence cost was measured and the key stays: the candidate flag saved 0.014-0.031% of the emit step, under the 0.2% of the emit step this sprint set as the bar (MedakaLang/medaka#5545). The rule is MedakaLang/medaka#5546; the head-naming shape and the remedies are MedakaLang/medaka#5542 and MedakaLang/medaka#5544.
>
> **Constructor identity in the consumers (MedakaLang/medaka#4115).** The typechecker's constructor and record tables are identity-keyed populations (`SpellingPop`: `TcEnv.teCtors`, `recordPopRef`), read by the `Ident` or `TyConOrigin` the occurrence carries (`lookupCtor`, `lookupHeadRecord`, `compiler/types/tc_env.mdk`); the exhaustiveness oracle and its matrices key a constructor by `ctorKey` (`compiler/frontend/exhaust.mdk`); the engines run on constructors `private_mangle` has renamed by identity. The per-module scope overlays and `strippedCtorAmbiguity` are deleted, and `A.T` and `B.T` are two constructors (NS6). Row (i) of N13 for constructors no longer waits on the consumers; it is a scope rule of its own and stays open (MedakaLang/medaka#1319).
>
> **Seventh: the runtime's write and the pattern position (names-nm15).** `r := v` is the runtime's `setRef` extern under the generated name `$setRef` (`setRefName`, `compiler/support/util.mdk`): the `:=` arm of `rewriteSugar` (`compiler/frontend/desugar.mdk`) emits it, and the extern is declared in `stdlib/runtime.mdk` as `__setRef__`, which `sentinelExternName` renames the way it renames `__fallthrough__` to `$fallthrough`. No program can bind the generated name, so a user's own, imported, parameter or local `setRef` never captures the write (MedakaLang/medaka#4951). The price is two names for one extern in each table that keys externs by name: the eval prims, the extern catalog, the runtime ABI, the wasm ref-cell arms, and the VM's `inlineAliases` (`compiler/backend/bc_isa.mdk`). A binding position whose text is not a pattern (a lambda parameter, a `do` bind, a guard bind, a nested argument) is a located `P-PARSE` "expected a pattern", never a wildcard: `patOrFail` (`compiler/frontend/parser.mdk`) raises it at the start of the position (MedakaLang/medaka#5597; a record pun in a lambda parameter, MedakaLang/medaka#4677). The shadow-semantics gate grades `run --engine vm` against `run` on every row (`test/diff_compiler_shadow_semantics_test.mdk`, MedakaLang/medaka#5223).
>
> **What stays open:** step c and step d of §5.2; constructor row (i) of N13; `Names: NM4`, `Names: NM5` and M-IDENTITY; the wasm column of MedakaLang/medaka#5223.

## 6. The consumers

Each consumer's change is the deletion of a scope it keeps. This is the map `Names: NM4`
and the M-IDENTITY milestone cut their issues from.

| consumer | reads instead | deletes |
|---|---|---|
| the typechecker's import readers | the `Ident` on the occurrence, and tables keyed by `Ident` (#2563) | the `DUse` readers of §1; `currentImportDefinersRef`, `currentImportOriginsRef`; `TkBare` |
| the mark pass | the namespace of the `Ident` | `bound`, `letPatRename`, `scopeClassFrom` |
| inference | `Local` or `Global` | `teIsLocal`; the id-0 fallback of `lookupSchemeObls` |
| Core IR | `CLocal BinderId` and `CGlobal Ident` in place of `CVar String Addr` | `Addr`; every optimiser scope set and capture suffix |
| the mangler | nothing: a private name is already distinct by its `Ident` | `renameScoped`, `$pm`, `unitSurfaces` |
| DCE | reachability over `Ident` | `canonRef` and its three mirrors |
| both evaluators | a frame keyed by `BinderId`, a global table keyed by `Ident` | import frames; `lookupMethod`'s search by value shape; `mangleCtorCollisions` |
| the VM | `Local` to a slot, `Global` to a link reference | `Scope`'s miss-means-global rule |
| both backends | the node kind | the spelling ladders in `emitVar` and `emitVarRefPlain`; `canonFnName`, `canonFn` |

`True`, `False` and `otherwise` stop being spellings an engine tests. `True` and `False` are `Ident NsCtor builtin` identities, the language's own (`identModule` reads a builtin origin as `core`), not `Global` references to prelude declarations. `otherwise` stays as written: a `Global` reference to a prelude declaration. A backend that wants to fold `otherwise` asks whether the `Ident` is the one it was handed by the catalog, and `True` and `False` by their builtin origin.

## 7. Rendering an identity

### 7.1 What is fixed on disk

Two things are written to disk: the structured identities in an interface file, and the
symbol strings in a package's object file and in a bytecode object's link references.

Neither is a compatibility surface yet. An interface file's key includes the compiler
fingerprint (#4791), so a format change invalidates every file and is absorbed by a
rebuild. The constraint before `Interp: V1` is narrower than "settle the format": it is
that **the native package and the VM linker render a symbol with the same function**,
and that an interface file holds identities in structured form, never a rendered
symbol. Both follow from this section.

One table already on disk is keyed by a rendered name: the package identity table
(`backend/package_identity.mdk`) assigns a type number to a type-name string taken from
`planConstructors`. Under §7.3 that key is the type's `t` symbol.

### 7.2 The structured form

```
module   ::= (module <package> <segment>+)
ident    ::= (ident <ns> <module> <name>) | (ident <ns> builtin <name>)
binder   ::= <ordinal>                         -- relative to the file; rebased on load
```

`<ns>` is one of `type iface method ctor field value effect`. This is what
`interface_sexp.mdk` writes today, with `module` structured as #5259 makes it and the
seventh namespace added.

### 7.3 The symbol grammar

One renderer, in `backend/`, from identities. It replaces `encodePair`, the string
fields of `LlvmName` and `WasmName`, `typeTagOf`, `ifaceIdentity` and
`implRouteKeyWord`.

```
symbol   ::= "mdk." kind "." body
kind     ::= "v" | "c" | "t" | "i" | "m" | "x" | "d" | "n" | "g"
decl     ::= module "." comp                   -- a declaration: its module, its name
module   ::= count "." comp ("." comp)*        -- count components; the first is the package
comp     ::= ( [A-Za-z0-9] | "__" | "_" hex hex )+
count    ::= [1-9][0-9]*
```

| kind | body | identity |
|---|---|---|
| `v` `c` `t` `i` `m` | `decl` | a value, constructor, type, interface or method |
| `x` | `decl "." count ("." decl)* "." comp "." module` | an impl's method: the interface, the head types, the method, the module that declares the impl |
| `d` | `decl "." comp` | an interface's default method |
| `n` | `module` | a module initialiser |
| `g` | `family "." decl "." count` | a generated function: its family, the declaration it was generated inside, an ordinal |

A component is escaped so that it contains no `.`: an ASCII letter or digit is itself,
`_` is `__`, and any other byte is `_` and two lowercase hex digits. `_` is not a hex
digit, so the two escapes cannot be confused.

Properties, each a test under #5270:

- **Injective.** Every production is read left to right with no lookahead past a
  count, so two identities that differ render differently.
- **Decodable.** One decoder inverts the renderer. `displayCtorName`,
  `externDeclaredName`, `typeTagName`, `stripModPrefix`, `candIface` and the
  `splitOnChar '|'` readers of the impl key are deleted.
- **Legal unquoted** in LLVM IR, in Wasm text after `$`, and in an ELF or Mach-O symbol
  table.
- **Readable.** `readSection` of `frontend.ast_codec` is
  `mdk.v.3.compiler.frontend.ast__codec.readSection`, taking `compiler` as its package.
  In today's binary it is `mdk.user.` followed by 100 hex digits: the hex of
  `m<hex of the module id>__readSection`. No profile can be read from that.

The type word and the interface word that engines compare at run time are the `t` and
`i` symbols. A lifted local function is a `g` symbol of family `lift`; it no longer keeps
its source name, so `core_opt_lift`'s refusal of "a name the program defines twice" goes.

## 8. Precedent

| | after name resolution | an unresolved name | generated names | symbol |
|---|---|---|---|---|
| GHC | `HsVar` holds a `Name` with a `Unique` | `HsUnboundVar` | `Exact` and `Orig` `RdrName`s | z-encoding at code generation |
| rustc | `Res::Local(HirId)` or `Res::Def(kind, DefId)` in a side table keyed by `HirId` | `Res::Err` | lang items, hygiene marks | the v0 scheme, a grammar with a demangler |
| OCaml | `Texp_ident` holds a `Path.t` built from `Ident.t` stamps | typing stops | `Ident.create_local` | `caml<Module>__<name>_<stamp>`, unspecified |

rustc's side table works because every HIR node has a `HirId` and the table is a query
result of the crate that owns the node. Neither holds here (§4). GHC and OCaml rewrite
the tree, and both let a tree cross a module boundary (inlining, functor application)
with its identities intact.

What each regrets is in the epic. One addition from this census: OCaml's
`caml<Module>__<name>` is `encodePair`'s shape, an unspecified join that tools take
apart by guessing, and `stripModPrefix` is that guess.

## 9. Decisions

Adopted under decision-triage, 2026-11-12. Val can overturn any of them on the epic.

- **N1. The identity is a field of the tree.** Not a decision: the measurement of §4.
- **N2. A method is an `Ident` in `NsMethod`; `NameRef` has two arms.** Settled by Q1:
  law A4, with `R-DUPLICATE-IFACE-METHOD` making the shorter identity sufficient.
- **N3. An unresolved occurrence stays an `EVar` and means a reported error.** Settled by
  Q2 (GHC's `HsUnboundVar`; rustc's `Res::Err`) and Q3 (no "unresolved" inhabitant of an
  identity type, the lesson of `OriginUnresolved`).
- **N4. Effect labels are a seventh namespace.** Settled by Q1: they already have their
  own ambiguity rule; the type was missing the case.
- **N5. Constructors, types and interfaces carry `TyConOrigin`, not `NameRef`.** Settled
  by Q3: one carrier for one question. Reversible and internal.
- **N6. The symbol grammar of §7.3.** Reversible and internal (decision D5 of the epic:
  spellings may change until a package ABI exists).
- **N7. The typecheck drivers take `ResolvedModule`.** Settled by Q1: law A2, and
  Architecture D4.

Adopted under decision-triage, 2026-11-27, for step b (§5.4 holds the evidence). Val can overturn any of them on #5262.

- **N8. A method occurrence gets its identity because the stamp runs before the mark
  pass.** Settled by Q1 and a measurement: law A4 (one producer of "which declaration"),
  and the stamp-first prototype built the compiler with byte-identical IR at -0.09%
  allocation. Rejected: the marked nodes carrying an identity the mark pass looks up,
  which keeps the mark pass's scope as a second producer and at `c1d78cb4d` finds none
  for the own-module markings; and merging steps b and c, which the prototype shows is
  not needed. The marked nodes do keep the reference the stamp gave them (b6), so no
  later stage derives it again.
- **N9. The scope travels in `ResolvedModule`; the stamp moves into resolve only in
  step c.** Settled by Q1: resolve builds the scope once per module (`buildEnvMM`),
  carrying it keeps one producer (law A4), and the pass cache already keys a
  `ResolvedModule` on what the scope reads (`driver/diagnostics.mdk:2349-2369`). Moving
  the stamp now would change the input of the pre-inference analyses, which §5.2 orders
  last. The single-file doors get a scope in b3, before any reader moves to it.
- **N10. The origin field of §3.3 lands with its filler, in one merge, with no
  constructor-function migration first.** Settled by Q1 and Q3: a field no stamp fills is
  dead plumbing; Medaka has no pattern synonyms, so every match site changes whatever a
  construction helper would save, and `PCon`'s match sites include `*_test.mdk` files.
- **N11. The mark pass's own scope is deleted in step b (b4), after b2 and b3.** Settled
  by Q1: law A4, on §5.4's census, where the two scopes agree on every own-module
  row and on every other row but two classes, both a test
  sibling's view of its subject. The mark pass builds that view from the declarations
  after the typechecker's `deAliasMethodImports` appended an import of every core method
  (`types/typecheck.mdk:1215-1226`); resolve builds it from the declarations the subject
  wrote. The written declarations are right: `writtenImportsOf`
  (`frontend/visibility.mdk:240-246`) exists to keep the appended import from witnessing
  a declaration, and `unitScope` applies it to the module's own declarations but
  `withSubjectView` (`visibility.mdk:1103-1110`) not to the subject's. No verdict moves.
- **N12. Step b changes neither #4313 nor #2640.** Settled by Q1: b5 stamps
  `F.derivedArgNeedsParens` as `Global (Ident NsValue core derivedArgNeedsParens)`,
  because both scopes bind it, and no consumer reads the identity in step b, whose every
  sub-step keeps the IR identical. #4313 is two readers of core's surface disagreeing:
  the scopes bind every core binding (`preludeBindings`, `frontend/name_scope.mdk`),
  the mangler's alias table only what core exports (`unitFnSyms`,
  `types/private_mangle.mdk:646-657`). #2640 decides which answer is right; #4313 closes
  when one reader remains, which is the mangler reading the identity under `Names: NM4`
  (§6 deletes `unitSurfaces`), with #2640's answer applied to it: a loud rejection if
  private core values are not bindable, an acceptance on every engine if they are.
- **N13. Constructors, types, interfaces and effect labels take Rust's rule, option B
  (Val, 2026-11-28).** An explicit import beats a wildcard import of one spelling, and an
  explicit import of a name the module declares is an error, in these four namespaces as
  in values (SHADOW-SEMANTICS L3 and L4). The prelude row and the bare-`import m` effect-label
  row keep their rules (`pds/lib/credential.mdk` imports `lib.pbkdf2.{int32Be,
  pbkdf2HmacSha256}` and writes `<Kdf>`). It landed as one slice in the second sprint of §5.5 (NM10), except row (i) for constructors, which waits for constructor identity in the consumers (the engines select a constructor by spelling and import order; `Names: NM4`).

## 10. What this changes in the epic

- #5260: the sketch's `Method` arm is dropped (N2); the measurement is §4.
- #5261: also covers the `PropParam` binder. `EVarAt`, `annotateProgram` and `Addr` leave under `Names: NM4`
  with #5266 (Core IR carries the identity).
- #5262: `name_scope` is told its module's `ModuleId`, so it depends on #5259 for the
  type and can start on the dotted string. Its sub-steps are b1 to b8
  (§5.4), cut as three sprints in §5.5 (NM9 and NM10 landed b1 to b5 and clause 3): the stamp runs before the mark pass (N8), the scope
  travels in `ResolvedModule` (N9), the mark pass's own scope goes in b4 (N11), and the
  origin field lands with its filler (N10). NM11 landed b6 and clause 1's term half; names-nm12 landed b7 and clause 1's origin half. names-nm13 landed the type-origin stamp reading the scope (§5.5, Fifth), which completes step b.
- #4313 is fixed apart from #2640: resolve reads a `core` use-path against core's exports
  (`coreImportSurface`, `compiler/frontend/visibility.mdk`), the surface the mangler's
  alias table already used, so a facade cannot carry a private core value. #2640 stays
  open: the prelude rung still binds a private core value under its bare name.
- A namespace's rule (constructors, types, interfaces and effect labels against the value
  ladder) is decided (N13: Rust's rule, option B, Val 2026-11-28); its slice landed in §5.5's second sprint (NM10), constructor row (i) deferred. The record head's rule landed as names-nm14 (§5.5, Sixth).
- #5263: every front door resolves (§5.3) and every drive takes a `ResolvedProgram` (§3.8).
  Open: the stamp move, the prelude target's double resolve (MedakaLang/medaka#5430) and the playground's single-module double resolve (MedakaLang/medaka#5432).
- #5270: the grammar is §7.3; the "before the format freezes" constraint is restated in
  §7.1.
- #4080 is not a scope fault (§3.7): it is desugar and moves to `Names: NM1`.
- #5277 (a `where` group split by another binding is two bindings, the second shadowing
  the first) is a local-binder fault with no milestone. It belongs to `Names: NM3` with
  #5261: one scope holds two binders of one name, and resolve should report it as it
  reports the same shape at top level (`contiguityErrors`).

## 11. Not in scope

The epic's list stands. In addition: interning identities to integers (#5066). The
contract permits it, since nothing may depend on an identity's representation beyond
equality and order, and step a's numbers are the baseline it would improve on.
