# Name identity: a name is resolved once

**Status:** PROPOSED 2026-11-12. The design note for epic #5253 (a name is resolved once),
deliverable 1 of #5260 (the resolved-name contract). It fixes what a name looks like
after resolve, who produces that answer, who reads it, and how an identity becomes a
string. The remaining issues of milestone `Names: NM3` (resolve answers every
occurrence), and all of `Names: NM4` and `Names: NM5`, cite its sections. The
decisions in §9 were run through the `decision-triage` skill; none is brought to Val, and
she can overturn any of them on the epic.

Every `file:line` below was read at `8d1488718`.

## 1. What exists

The epic counted thirteen places that answer "what does this name refer to". This census
re-derived the count by reading each stage. It is larger than thirteen, and one shape
explains all of it: **a variable is a string from the parser to the symbol table**, so
every stage that needs to know what the string means keeps a scope of its own.

| stage | how it decides what a spelling means | sites |
|---|---|---|
| resolve, the check | a `Scope` of local names plus an `Env` of bare-name sets; returns errors, no tree | `checkExpr`, `frontend/resolve.mdk` |
| resolve, the stamps | a second scope walk, `stampExpr`, called from the typechecker per binding group; a local gets the sentinel `0` | `resolve.mdk:4790`, `types/tc_module.mdk:624` |
| `name_scope` | the ladder for values and methods, rungs 2 to 5; names its own module `""` | `frontend/name_scope.mdk` |
| the typechecker | re-reads the import declarations: about fifty functions in `tc_scope`, `tc_env`, `tc_module`, `tc_decls`, `tc_init`, `tc_unify` and `typecheck` take a `DUse` list | `importFormRows` (`tc_scope.mdk:240`), `importDefinersOf` (`tc_module.mdk:2795`) |
| the mark pass | its own `bound` map; renames local `let` binders; asks `name_scope` through the mangler's surfaces, not resolve's | `rewriteArgScoped` (`tc_mark.mdk:377`), `unitScopesOf` (`tc_mark.mdk:715`), `scopeClassFrom` (`tc_mark.mdk:729`) |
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

1. **Resolve produces no tree.** `resolveProgram`, `resolveModuleG` and
   `resolveModulesErrorsByFile` return `List ResError`. The identity stamps
   (`stampTopScope`, `stampGraphTyOrigins`) live in `resolve.mdk` and are called from
   `compiler/types/`. "Resolve stamps every occurrence" therefore means resolve becomes a
   pass that returns a tree, and its two scope walks become one (§5).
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
their own ambiguity list (`effectAmbiguous`, `resolve.mdk:478`) and their own string tag
in the origin table (`effectKey`), so they are a collision surface the six-namespace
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

Resolve does not stop at its first error, and `check --json` and the LSP typecheck a
module that had one (`DriveUnblocked`, `driver/diagnostics.mdk:916`). So a tree that
leaves resolve can contain a name resolve could not answer.

That occurrence stays an `EVar`. The contract is: **an `EVar`, or an `OriginUnresolved`
head, in resolve's output corresponds to exactly one reported `ResError`.** The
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
| b | The stamp walk takes the module's `NameScope` and gives every top-level occurrence its `Ident`. `name_scope` covers the remaining namespaces. Constructors in patterns gain their origin field. Clauses 1 and 3 run. | #5262 | nothing new |
| c | The walk moves in front of the typechecker and merges with the check walk. `ResolvedModule` is the typecheck drivers' input. The mark pass reads `Global (Ident NsMethod …)` instead of asking `scopeClassIn`. | #5263 | the mark pass |
| d | `refindex`, the LSP and rename read the tree. | #5264 | tooling |

Step a is first because it is self-contained: binders already have ids, the walk already
exists, and the measurement in §4 is that step's cost. Step c is last among the three
because it is the one that changes which pass the typechecker's pre-inference analyses
see: they read `EVar` today and will read `ERef`.

### 5.3 Every front door

Every door that reaches the typechecker, with the producer that makes the `ResolvedProgram` its drive takes. `internalFrontWalk` and `guardedFrontWalk` (`driver/diagnostics.mdk`) build the walk; `openWalk` is the no-guard walk and `keyedWalk` the same with a prelude key.

| door | driver | resolve |
|---|---|---|
| `check`, `run`, `check-policy`, the LSP and `check --json` faces | `frontEnd`, `driver/diagnostics.mdk` | `resolveFile` (one file) or `resolveGraph`; the `DriveUnblocked` policy resolves per module through the pass cache (`resolveModuleIn`, `assembleResolved`) and drives `restrictResolved` of the modules a rejection does not block |
| `build`'s gate, the VM package harness | `frontGate`, `driver/front_gate.mdk`; `runVmPackage` | `gateResolve` (`resolveFile` or `resolveGraph`); the value is `FrontGraph.fgResolved`, handed to the child as `ResolvedByGate` |
| the test engines' emitter child | `runEmitAsked`, `driveModulesGo`, `entries/entry_support.mdk` | gated: the gate's value (`ResolvedByGate`). Ungated: `resolveGraph` once, and `refuseResolved` refuses a program that resolve rejected before any drive, with the text and exit code `build`'s gate gives (`resolveRefusal`, `driver/front_gate.mdk`) |
| `test`, exempt modules | `singleFileGateParts`'s exempt arm and `exemptResolveGate`, `tools/test_cmd.mdk` | the single-file arm resolves with `resolveProgramG2` (no walk); `exemptResolveGate` reads the errors of the written graph, which `prepareMultiParts` resolved once with `resolveGraph` over `internalFrontWalk`; `exemptGateFail` refuses on resolve's errors |
| `test`, the single-file gate's drive | `singlePairDrive`, `tools/test_cmd.mdk` | the gate's `FrontNamedFile` value, driven under the loader's module id; a target that is the prelude is resolved again against an empty prelude |
| `test`, the graph arm's gate | `gatedDrive`, `tools/test_cmd.mdk` | `DriveUnblockedOf` over the written graph, the value `prepareMultiParts` resolved once; no pass cache |
| `test`, the doctest phase | `examplesResolved`, `singleExamplesResolved`, `tools/test_cmd.mdk`; synth bindings by `buildSynthDecls`, `tools/doctest.mdk` | the graph arm resolves only the entry again, over the written graph's value (`injectedResolved`, `resolveLastAgain`: the entry's decls with the synth bindings appended, against the exports of the modules before it); the single-file arm resolves the injected tree once. The value serves the examples' verdict and the interpreter's drive of that tree (`forceInjected`, `runChosen`'s `DtSingle`). When an example is rejected the drive resolves the judged tree itself |
| LSP project hover miss | `projectEntryAnalysisOr`, `driver/diagnostics.mdk` | `servedResolve`, through the pass cache the publish filled |
| LSP single-document hover miss | `docEnv`, `tools/lsp.mdk` | `resolveFile` over `internalFrontWalk` |
| the playground | `queryResult` (hover), `analyzeSingle`, `analyzeMulti`, `doEmit`, `entries/playground_main.mdk` | `queryResult`: `resolveFile` over `internalFrontWalk`; the multi-module emit drives the value its analyze resolved (`analyzeProjectResolved`, `driver/diagnostics.mdk`) and resolves nothing again; the single-module emit resolves the loader's module itself, because its analyze drives the file as `__user__`, a name `originPhrase` and `qualifiedIfaceLabel` (`types/tc_diag_text.mdk`) read, and driving it under the loader's id changes the playground's wording |
| `interface write` | `elaborateCore`, `tools/interface_cmd.mdk` | a value with no module, over `openWalk` |
| the REPL | `runPipeline`, `tools/repl.mdk` | a producer over `openWalk` |
| `medaka snapshot` | `workerRender` → `workerStages`, `tools/snapshot.mdk` | each of the four sections resolves its own tree over `openWalk`; the sections render no resolve output |
| `check-policy`, `package_build`, `package_fixture`, `vm_probe.checkVm` | `analyzeLoaded`, `driver/medaka_cli.mdk`; `tools/package_build.mdk`; `tools/package_fixture.mdk`; `driver/vm_probe.mdk` | `check-policy` takes the front end's value (`analyzeProgram`, `tools/check_policy.mdk`); the others resolve their program with a producer over `openWalk` (`package_build` over the keyed walk) |
| the entries (`check_batch`, `profile_main`, the typed emit and probe drivers) | `compiler/entries/*` | a producer over `openWalk`, once per drive |
| `entries/native_doctest_probe_main.mdk` | `runProbe` → `runNativeDoctests`, from raw `buildSynthResults` | none: it is not a door of `medaka test` and exists so `test/typecheck_compiler_source.sh` typechecks `tools.native_doctest`; the doctest verdict is `examplesResolved` and `singleExamplesResolved` |

No door reaches a drive without a `ResolvedProgram`: the drives take one (§3.8), so a door with none calls a producer. Two doors still resolve one tree twice in one process: `medaka test --engines eval stdlib/core.mdk`, where `singlePairDrive` resolves the written prelude again against an empty prelude, and the playground's single-module emit (the analyze and the emit read the file under two module ids; MedakaLang/medaka#5432). It stays: the executing drives (`run`, `vm`, `build`; the snapshot evaluator and the typed entries were not probed) need the prelude for a core-shaped target, so the rule cannot move into `resolveFile` (MedakaLang/medaka#5430). The ungated emitter child resolves in its own process and refuses a program resolve rejects; its resolve costs about 3% of the instructions of a native `medaka test` over `stdlib/string.mdk`, because its drive reads its trees from the value.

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

`True`, `False` and `otherwise` stop being spellings an engine tests. They are `Global`
references to prelude declarations, and a backend that wants to fold them asks whether
the `Ident` is one of three it was handed by the catalog.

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

## 10. What this changes in the epic

- #5260: the sketch's `Method` arm is dropped (N2); the measurement is §4.
- #5261: also covers the `PropParam` binder. `EVarAt`, `annotateProgram` and `Addr` leave under `Names: NM4`
  with #5266 (Core IR carries the identity).
- #5262: `name_scope` is told its module's `ModuleId`, so it depends on #5259 for the
  type and can start on the dotted string.
- #5263: every front door resolves (§5.3) and every drive takes a `ResolvedProgram` (§3.8).
  Open: the stamp move, the prelude target's double resolve (MedakaLang/medaka#5430) and the playground's single-module double resolve (MedakaLang/medaka#5432).
- #5270: the grammar is §7.3; the "before the format freezes" constraint is restated in
  §7.1.
- #4677 and #4080 are not scope faults (§3.7): the first is a parser arm, the second is
  desugar and moves to `Names: NM1`.
- #5277 (a `where` group split by another binding is two bindings, the second shadowing
  the first) is a local-binder fault with no milestone. It belongs to `Names: NM3` with
  #5261: one scope holds two binders of one name, and resolve should report it as it
  reports the same shape at top level (`contiguityErrors`).

## 11. Not in scope

The epic's list stands. In addition: interning identities to integers (#5066). The
contract permits it, since nothing may depend on an identity's representation beyond
equality and order, and step a's numbers are the baseline it would improve on.
