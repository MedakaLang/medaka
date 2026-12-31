# An import costs what the importer uses

**Status:** proposed 2026-12-25 (§10, the emitter, added 2026-12-26), in answer to Val's question whether an import still brings
in the whole module. It does, in three places. Of §7, the first half of step 1 is done. Measurements
and the generator behind them are in
[`archive/perf/2026-12-25-import-cost.iEF6Dd`](../../archive/perf/2026-12-25-import-cost.iEF6Dd/REPORT.md).
Layer 3 is the open half of law A11 (`compiler/ARCHITECTURE.md`) and of the
M-IDENTITY milestone of MedakaLang/medaka#5253 (EPIC: a name is resolved once); layer 1
is the open part of MedakaLang/medaka#4792 (the loader serves every stdlib module from
its interface file).

## 1. The problem

Three stages each take a whole module when a program imports it, whatever the program
uses of it.

| layer | what is taken whole | where |
|---|---|---|
| 1. the loader | the saved syntax tree of the module and of everything it imports, every function body included, and its whole fact section | `savedSyntax` and `seedCheckedLibraries`, `compiler/driver/interface_files.mdk` |
| 2. resolve | one scope entry for each export, under the importer's spelling of it (`"B.f"`), in the importer's own tables | `pathBoundNames` (`compiler/frontend/visibility.mdk`), `realImport` (`compiler/frontend/resolve.mdk`), the space tables of `compiler/frontend/name_scope.mdk` |
| 3. the typechecker | one environment entry for each export, and one for each name of the prelude, in every module | `moduleSeedFor` (`compiler/types/typecheck.mdk`), `seedFromBindings` (`compiler/types/tc_scope.mdk`), `extendVars` in `checkBodyImpl` (`compiler/types/tc_module.mdk`) |

Measured at `f647f53f0`, caches off (`MEDAKA_NO_CHECK_STORE=1`, `MEDAKA_NO_RUN_CACHE=1`):

**A script.** `main = println "hi"`, alone and under four imports it does not use
(`fs`, `regex`, `json`, `map`; `test/stage_count_fixtures/startup4.mdk`):

| | no import | four imports |
|---|---:|---:|
| `check`, instructions | 89 M | 355 M |
| `check`, wall | 52 ms | 155 ms |
| `run`, instructions | 237 M | 627 M |
| `run`, wall | 93 ms | 260 ms |

Of the 355 M, checking the script's own module is 10 M. Decoding the saved syntax of
sixteen library modules (1.4 MB of text) is 116 M, decoding their fact sections 50 M,
and stamping those declarations, building their declaration tables and resolving them
about 55 M.

**A large module.** A module of 8,000 exported functions and 200 modules that each use
one of them, `check`:

| the import each of the 200 writes | instructions | peak memory |
|---|---:|---:|
| `import big.{f1}` | 6.2 G | 546 MB |
| `import big as B`, or `import big.{g}` and a use of `Big.f1` | 85 G | 1,580 MB |
| `import big.*` | 115 G | 3,172 MB |

The cost is linear in importers × exports: about 53,000 instructions for each export of
the imported module, in each importer, under an alias or a derived qualifier, 70,000
under a wildcard, and 3,300 under a member list. A derived qualifier is bound as an alias
(`compiler/frontend/import_qualifier.mdk`), so `import big.{g}` beside one `Big.f` costs
what `import big as Big` costs. For scale, the check of the whole compiler is 53 G.

Outside the collector, each importer of a 2,000-export module under an alias spends
30 M instructions building its typechecker seed (`moduleSeedFor`), 15 M building
obligation rows under the alias (`aliasConstraintEntries`), and about 25 M in resolve's
import tables (`foldImports`, the space tables, `importNamesIn`, the constructor rows of
the exhaustiveness oracle). Inferring its one function is under 1 M.

**The prelude.** Two hundred modules of one four-line function each cost 4.6 M
instructions a module outside the collector. Inferring the function is 0.13 M of it;
2.5 M is spent around that in the typechecker: the prelude's interface methods are
turned into schemes again (`ifaceMethodSchemeRows`, 0.83 M), the prelude's rows are
inserted into a fresh environment (`extendVars`, 0.60 M), and the marking and method
tables are rebuilt.

**The compiler's own check** (435 modules, 54.1 G, of which the collector is 9.3 G).
Of the 44.8 G outside the collector, inferring the binding groups is 14.8 G and parsing
5.5 G. The tables each module builds of what it can see are about 7 G: 12.8% of the
44.8 G in the typechecker (`moduleSeedFor` 1.8%, `beginModuleMarking` 1.3%,
`rejectCyclicAliases` 1.3%, `aliasConstraintEntries` 1.2%, `annotateImportedMethodRows`
1.1%, `ifaceMethodSchemeRows` 1.0%, the two `registerAllData` passes 1.6%, `extendVars`
0.9%, and smaller ones) and about 3% in resolve (the space tables 1.3%, `foldImports`
0.6%, field owners 0.5%, imported constructor rows 0.5%). That is 16 M instructions a
module, against 34 M for inferring it. It is the upper bound of what layers 2 and 3 can
remove from the compiler's own check; layer 1 does not bear on it.

## 2. The rule

> What an import costs its importer is proportional to what the importer writes and
> uses. What a module offers is computed once, by the module, and read by reference.

Three consequences, one per layer:

1. A checked module is read as an interface, one declaration at a time. Its syntax is
   not read by a stage that does not run its code.
2. A scope holds its imports, not their names. A spelling is answered by asking the
   surfaces of the imports that could bind it, and each answer is kept.
3. A global's type is found by its identity in a table its defining module owns. No
   module's environment holds another module's names.

No rule of `docs/spec/SHADOW-SEMANTICS.md` changes. L2 to L4 already say that a name
never used is never ambiguous and that ambiguity is reported at the occurrence, which is
the behaviour of a scope that answers on demand; today's tables compute the answer for
every export and then discard all but the ones asked for.

## 3. Layer 1: a checked module is read by declaration

Today a library module has two saved files. `m.mdkd` is the whole syntax tree as text,
3.5 times the size of its source for `map` (238 KB for 69 KB), kept as a parse memo.
`m.mdki` is a header, an index and one section holding every fact. The loader hands
every later stage a `List Decl` for each module, checked or not, so each process decodes
every body, stamps every type in it and builds the declaration tables again.

Half of the answer is already in the tree. `declHeads` (`compiler/frontend/decl_heads.mdk`)
is a module's declarations as an importer reads them, each body it does not read
replaced by one the drive recognises, and `check` hands a module it serves from its
interface on as its heads; a drive that would check such a module refuses
(`refuseHeads`, `compiler/types/serve_policy.mdk`). But whether a module is served is
decided after every module is loaded, so the heads are cut from a tree that was decoded
whole, and `run` does not use them at all: it desugars, mangles and stamps every
library body (about 120 M of the four-import run).

The saved form becomes one file of four parts, each located by a byte offset in the
header and read on demand:

| part | holds | read |
|---|---|---|
| surface | the rows of `ModuleExports`: names by namespace, constructors by type, field owners, interface methods, labels, origins | whenever the module is imported |
| heads | data, alias, interface and effect declarations and the heads of impls, with origins already stamped | whenever the module is imported; they feed the registry and dispatch, which an import brings into scope whole |
| value rows | for each exported value its scheme, obligations and effect summary, behind a name index | the row of a name at its first lookup by identity |
| bodies | for each function its clauses, behind a name index | by an engine that runs or lowers that function: a unit that inlines it, the evaluator, a build that reaches it |

`check` needs no body of a module it is not checking, and `run` needs none of a
module whose code it links from the package: with the bodies of library functions
skipped by the reader, both give the same answers and the evaluator alone fails (the
experiment in the report). Step 2 of §7 keeps a body read on those paths loud. The surface and the heads are what resolve and the typechecker need of
a module they are not checking, so `stampGraphDecls`, `buildDeclEnvs` and
`buildSurface` do not run for it.

In memory the loader's record of a checked module carries a handle to the file and no
declaration list. A stage that still wants declarations asks the handle for them and
gets what it gets today, so the stages move one at a time.

The first move needs none of that, and is in the tree (`types.prelude_decls`,
`driver.interface_files.stdlibPartParser`). The saved syntax is three parts, each a line
with its own digest and its place in the header: the module's imports, its heads as
`moduleHeads` gives them, and the whole. A reader cuts out, hashes and decodes one. What a
module needs to be served is its file's key, its imports and the drive's key, none of
which is a body, so `check` loads heads and takes the load again, whole, only when a
module read so turns out to be checked. What says whether a kept object answers a `run`
is each module's file and source, so a `run` that may be kept loads imports and takes
the load again once nothing was kept. The second load parses no module the first parsed
whole. One writer cuts the heads, and a test holds the saved heads of every stdlib
module equal to `moduleHeads` of its saved whole.

Who reads a library body, by reading the drivers (the survey is in the report):

| drive | reads library bodies |
|---|---|
| `check`, `check --json`, the MCP check | no, for a served module |
| `run` on the VM, library code linked from the package | the target gate does (`builtinRefusals` reads the references of every body, `compiler/tools/target_check.mdk`), and a whole lowering does when user-only lowering falls back, which is known only after typecheck |
| `run --engine eval`, `test`, `build` | yes: elaboration, the binder count that admits saved trees, lowering |
| the LSP | resolve and the raw-tree passes do |

So `run` cannot take heads until the gate's answer for a library module is a saved fact
of that module, read with its interface; the experiment's equal output does not show
the gate was unaffected. That fact is part of this layer.

Decisions taken here:

- The parts stay S-expression text. The cursor of `compiler/support/sexp_value.mdk`
  already slices its source without copying; what is missing is the offsets to slice at.
  A binary form is a later measurement, not part of this.
- One digest still covers the file. Hashing 360 KB costs under a millisecond with the
  hardware instructions the runtime uses.
- Private declarations live in the body part and are reached only from bodies.

**Expected:** the four-import `check` falls from 355 M towards the 89 M of no import
plus the surfaces and heads of sixteen modules. The first step alone, bodies behind an
index, removes most of the 116 M decode: expressions are 79 M of it.

## 4. Layer 2: a scope holds its imports

`ModuleExports` is already built once for each module and carries its own indexes
(`nameSet`, `valueSet`, `ctorSet`, `typeSet`, `ifaceSet`, the declarer maps). The value
ladder already answers `B.f` from it: `qualifiedBrought` splits the spelling and reads
the alias's surfaces. What remains per importer and per export is:

- resolve's `Env` (`imported`, `values`, `types`, `ctors`), filled by `realImport` with a
  composed string for each export of each alias;
- the four space tables of `NameScope` (constructors, types, interfaces, labels), filled
  for each wildcard and alias;
- `pathBoundNames`, which composes a string for each export of an alias and is run
  again by each of its readers (`resolve.mdk` and `name_scope.mdk`).

The scope keeps, for each import, its form and a reference to the exporter's surface:

- **A qualified spelling** `A.n` is a qualifier and a name from desugar on (it is one
  string today). It is answered from the surfaces under `A`. An alias costs its importer
  one entry.
- **A bare spelling** is answered rung by rung: own declarations, then the members the
  imports name (a table the size of what is written), then each wildcard's surface, then
  the prelude's. The answer for a spelling is kept in the scope, so each distinct name
  is settled once.
- **Whole-set readers** are few and none is on the path of an accepted program: the
  "did you mean" pool enumerates on an error; labels (NS4: every import installs every
  label), field owners, record punning and the constructor rows of the exhaustiveness
  oracle are point lookups against the surface.

**Expected:** resolve's 25 M for each importer of the 2,000-export module falls to the
cost of the names it uses; on the compiler's own check the bound is the 3% of §1.

## 5. Layer 3: a type is found by identity

Every occurrence of a global leaves resolve as `ERef x (Global ident)`
(`docs/design/NAME-IDENTITY-DESIGN.md` §3.2, landed). Inference drops the identity and
looks the spelling up in `teVars` (`inferRef` and `lookupVar`,
`compiler/types/tc_infer_names.mdk` and `compiler/types/tc_term_env.mdk`), so `teVars` has to hold every spelling the module could
write. `moduleSeedFor` therefore builds, for each module, a row for each export of each
alias and wildcard import under the importer's spelling, six tables keyed by it
(`ModuleSeed`), and a copy of the runtime's and prelude's rows in front
(`base ++ …`). The modules' published rows are an association list of association lists
(`depEnv`), so even a member list scans the exporter (`importFormRows`).

- **One table for each module, keyed by declared name**, built when the module is
  checked or read from its interface, holding what `ExportBinding` holds. The graph keeps
  them by module id. `inferRef` on `Global (Ident ns origin name)` reads the row of
  `name` in the table of `origin`. This is the table of MedakaLang/medaka#2563
  (identity-key every cross-module namespace).
- **`teVars` holds locals and the module's own top level.** The seed, `extendVars` over
  it, `importSeed`, `seedExplicitOverWild` and the spelling-keyed halves of `ModuleSeed`
  go. Its point readers (`msImportedNames`, `msSuppliers`, `msImportedExterns`) ask the
  scope or the identity. Its enumerating readers (`valueBound` in `checkBodyImpl`,
  `closeModuleRows`, the inherited dictionary names of the mark pass) are each rewritten
  over the names the module uses.
- **The prelude is a module like any other here.** Its method schemes are built once in
  its interface and shared; a module takes a fresh instance of a scheme when it uses the
  method, as it does of any imported scheme.
- **Rows about a qualified name are found, not built.** `aliasConstraintEntries` builds
  an entry under `A.n` for each export of each alias by filtering the whole obligation
  list for each one (`graphAliasEntry`: exports × obligations, a list used as a map).
  With the identity on the occurrence the obligation is read by identity and the pass
  goes.

This is the row "the typechecker's import readers" of NAME-IDENTITY-DESIGN §6, and it
deletes what that row lists: the `DUse` readers, `currentImportDefinersRef`,
`currentImportOriginsRef`, `TkBare`.

**Expected:** the 45 M for each importer of the 2,000-export module and the 2.5 M of
every module go; on the compiler's own check the bound is the 12.8% of §1.

## 6. Precedent

| | a qualified name | a wildcard | the type of an imported name | bodies |
|---|---|---|---|---|
| GHC | the importer's `GlobalRdrEnv` holds one entry for each imported name, a shared `Name` and the import it came by; the qualifier is a field of the entry, not part of the key | the same entries | by `Name` in the tables the interface loader fills; each declaration of an interface is turned into a type when first asked for | unfoldings, read from the interface when the simplifier asks |
| rustc | a path is walked through the module's own table | a glob copies a binding for each name into the importer | a query by `DefId`; crate metadata is tables indexed by definition, decoded an entry at a time | MIR, the same tables |
| OCaml | `M.x` reads the components of `M`, built once and forced lazily | `open` adds a layer over the same components | by `Path.t` in the environment the `.cmi` gave | the `.cmx`, read by the native compiler only |

All three keep one copy of what a module offers and find types by identity; none copies
type information into the importer. GHC and rustc do pay one small entry for each name
of a wildcard, which is more than §4 pays and far less than today. None of the three is
moving away from its arrangement: reading an interface by declaration and bodies on
demand are long-standing in GHC and in rustc, and both have since moved further in that
direction (rustc's queries), not back.

## 7. Order of work

Each step is measured on the three programs of §1 and on the whole-compiler check, and
lands with its numbers.

1. **Two lists used as maps**, independent of everything else: index the obligation
   list `graphAliasEntry` filters (done: 10.5% of the alias program, 0.5% of the
   compiler's own check). The other, `importFormRows` scanning `depEnv`'s rows for each
   member, is 0.15% of the compiler's own check and is left to step 5, which removes it.
2. **Heads saved beside the syntax** (§3) and read first by `check`; a module that is not
   served is read again whole. `refuseHeads` already makes a check of heads an internal
   error. Done, with the imports as a third part that a `run` reads to find its kept
   object: on the four-import script `check` 361 M to 286 M instructions, a repeated
   `run` 179 M to 55 M (52 ms to 28 ms), a first `run` 638 M to 647 M
   (`archive/perf/2026-12-26-saved-syntax-parts.dzqOKL/REPORT.md`).
   The same for a program's own modules, from a check's store: the store keeps a
   module's heads by its text and a check loads them in place of a parse, keeping a
   module so when the drive will serve it and resolve has read its bodies against the
   same imports under the same answer on internal primitives. The clause and guard
   rows of a served module come from its file. Check of the compiler's driver with
   every module served: 21.15 G to 18.78 G instructions with the rows
   (`archive/perf/2026-12-26-check-store-carried-rows.LrUn4G/REPORT.md`), then
   19.05 G to 8.62 G with the heads (`archive/perf/2026-12-26-check-store-heads.DpPCvA/REPORT.md`).
   Heads then lost what only a module's own bodies read: its private functions and
   their signatures, its tests and its props (`moduleHeads`). The same check 8.80 G to
   6.56 G, a body edit 6 to 24% less, a check of one module as the entry 7 to 21% less
   (`archive/perf/2026-12-26-heads-nothing-private.IPHqLB/REPORT.md`). That report
   also says where the 8.8 G went: the entry's own check is 0.3 G of it.
   A store's facts file then lost the two fields its reader steps over: 6.56 G to 6.03 G
   (`archive/perf/2026-12-26-store-facts-unread-fields.Wqcvf6/REPORT.md`).
   After an edit the importers of the edited module were still read whole, however far
   up, since whether they are served is known only once it is checked. A check now
   checks the edited modules first, in a process of its own, when enough modules import
   them: an edit to `frontend/ast` 18.70 G to 6.68 G
   (`archive/perf/2026-12-26-check-edited-first.dU9SSK/REPORT.md`). No prediction is
   made, so there is nothing to fall back from.
   A module with an error was never kept, so while one stood every check typechecked
   it again and read its importers whole. A module with type errors of its own, over
   imports that have none, is now kept with them and served as a clean one is: a check
   with an error standing in `frontend/ast` 18.72 G to 6.00 G
   (`archive/perf/2026-12-26-store-keeps-errored.E1LK9o/REPORT.md`).
3. **The target gate's facts of a library module saved** with its interface, then `run`
   on the VM reads heads too; its fallback to a whole lowering reads the syntax whole.
4. **The surface and the heads** saved and read in place of declarations (§3).
5. **The identity-keyed value table** and `inferRef` reading it (§5), behind the
   existing seed, then the seed's removal reader by reader.
6. **The scope by reference** (§4): the `Env` first, then the space tables.
7. **The prelude's schemes** shared (§5).

A scaling fixture joins `test/diff_compiler_perf_scaling.sh` with step 5: allocation
may not grow with the exports of an imported module the importer does not use.

## 8. Decisions

Adopted under decision-triage (any of them is Val's to overturn):

| decision | settled by |
|---|---|
| Types are found by identity; no importer-keyed copies | Q1: law A11 and M-IDENTITY already require it |
| A scope answers on demand and keeps each answer | Q1: L2 to L4 define ambiguity at the occurrence; Q2: OCaml, rustc paths |
| Interfaces are read by declaration; bodies on demand | Q2: GHC and rustc both do it and both regard it as right |
| The saved form stays text, with offsets | reversible and internal; a measurement decides later |
| Order: loader, then typechecker, then resolve | the measured shares of §1 |
| The emitter is told which modules keep their bodies by a forecast, and runs again when it is wrong (§10) | Q1: what is emitted is decided by unit keys as before, so only time depends on the forecast; exact knowledge needs the front end to have run |
| A module that declares an interface keeps its bodies (§10) | Q3: one rule for what the dictionary pass skips, in place of a pass over interface defaults alone |

Open, and Val's: layer 3 is in `compiler/types/`, where another agent is working on
typechecker speed. Who takes steps 5 and 7 is a coordination call, not a design one.

## 9. Not in scope

- Reading less of the prelude's own interface in each process (31 M of the 89 M of an
  empty script).
- What `run` reads whole with no import at all. Of the 237 M of `run` on an empty
  script, about 70 M decodes and verifies the package's interface (`vmLinkVerdict`),
  52 M decodes the prelude's elaborated trees (`loadPreludeElab`) and 25 M renders an
  S-expression. The same rule applies to each and each is its own piece of work.
- The on-disk package format of `docs/design/PACKAGES-DESIGN.md`; the four parts of §3
  are what it would carry for each module.

## 10. The emitter: bodies only where a unit is lowered

A build outside CI links `./medaka` from units, one a module
(`docs/design/SEPARATE-COMPILATION-DESIGN.md`). When the emitter cannot emit a part of
the program from its record (a module was added or removed, the entry changed, more
than six modules changed, or the tree has no record yet) it emits the whole program.
On this box (`scripts/build_census.py`, the day to 2026-12-26) that is about 280
emissions a day at a median near 30 s, two thirds of the time all emissions take. Such
an emission lowers few units: with one module added under `tools/fmt`, ten of 491. Of
the other 481 it read every module whole all the same:
it parsed, desugared and resolved their bodies, decoded their checked trees, and gave
them the dictionary pass. A lowering unit reads none of that. It reads the types, the
interfaces and the names of the modules it sees, and of their functions what the stored
unit hands on.

**The rule.** The emitter holds the bodies of the modules it lowers, of the modules
that see one of those, and of no other.

**Which modules those are** is known only when each unit's key has been compared with
the store, which is after the front end ran. So the front end is given a forecast
(`tools.unit_bodies.bodiesWanted`), read from the record of the last emission of the same
entry: a module keeps its bodies unless its source is the recorded one, its trap sites
name the file the record names, its recorded unit is in the store, and it sees no module
of which one of those is false. The record is this tree's last, or else the last any
tree left for a program of the same entry module, so the first build of a new worktree
has one. A module that declares an interface always keeps its bodies: the dictionary
pass gives a default with constraints of its own its dictionary parameters, and the
unit of an impl that omits the method lowers that default.

**A module without bodies** is seeded from its stored checked tree with each function's
body replaced (`interface_files.withoutBodies`, by `frontend.decl_heads.declHeads`), and
takes no dictionary pass. The parsed heads cannot stand in for it: the checked tree's
types carry their origins and its constructors their mangled names.

**A forecast can be wrong**, and nothing but time depends on it. A unit that was handed
on without its bodies and is not in the store ends the emission before anything is on
standard output, and the emission runs again in a process that holds every body
(`againWithBodies`). Units stored before that are units of modules that held their
bodies. `MEDAKA_UNIT_HEADS=0` hands every module on whole.

**What must hold** is that an emission leaves the same bytes either way: the entry's IR,
the manifest and every file of the unit store. `test/build_cmd_test.mdk` holds a small
program to it, with the forecast right, with it wrong under one process and under
three, and across two trees. On the compiler's own source the two emissions were
compared file by file for the case above.

One thing in the checked tree did depend on what else the process had checked: the
names `tc_elab.grantPass` gives the arguments it binds were numbered across the whole
drive. They are numbered within a module now.

**Measured**: the case above, one lowering process, 58.8 G instructions to 47.0 G, the same
bytes left
(`archive/perf/2026-12-26-emit-bodies-forecast.z8gq8w/REPORT.md`). Of the 11.8 G, 7.1 G is a
module's surface digest read from the last record where it was computed from the parsed
bodies, which no forecast is needed for.

### 10.1 Heads before desugar

The forecast alone still had every body parsed, desugared and resolved, and every
checked tree decoded whole, before the bodies were dropped. Under a module store that
names a module by what its importers read (`MEDAKA_STORE_CUTOFF=1`, which a build of
units sets) the emitter now replaces a module's bodies before it desugars anything
(`entries.entry_support.stubbedOf`, `withHeads`).

**Which modules.** One the forecast says no unit is lowered of, that the drive may serve
from a file (not the entry, not a test's subject, not the module whose invocation views
the drive captures), that binds no C symbol another module of the program binds
(`serve_policy.symbolSharers`: such a module is checked when the other owns the symbol
at another signature, and its heads leave nothing to check; `check`'s store follows the
same rule), for which the store kept the digest of what its importers read
beside its source text (`module_store.savedObservedOf`), and each of whose imports is
such a module. The last clause is the drive's own rule: it serves a module only when it
serves every module that one imports (`serve_policy.headedModules`).

**What such a module is seeded from** is its facts file alone, found by the kept digest:
its parsed heads give its imports and not what an importer reads of it, so the digest
cannot be computed again. No tree file is read. The heads stand for the tree
(`serve_policy.servedTrees`): a later stage reads of a module it lowers no body of only
its types, its interfaces and its names, which the heads hold as they were parsed.

**When the store does not serve one** (its facts file is gone, or an import is no longer
what the file was checked against) the drive would have to check a module it holds no
body of. The emission ends before the drive starts and runs again with every body
(`emit_again.againUnserved`), as it does for a unit that is missing. Nothing but time
depends on the choice. `MEDAKA_HEADS_FIRST=0` reads every module whole.

**What a module's file says of its own body.** The guard and clause warnings are computed
from a module's raw tree, which a module read as its heads does not have. A module's
stored files therefore carry those rows (`module_store.persistStore`,
`diagnostics.rawPassRows`), and the fold reads them for every module the drive served
from a file (`DriveOutputs.doCarried`), as `check`'s store does. An emission says what it
said before of a module it did not read.

**What must hold** is what §10 holds the forecast to: the same entry IR, manifest, unit
store files and diagnostics either way. `test/build_cmd_test.mdk` holds a small program
with a guard warning to it, and has the store lose a facts file. On the compiler's own
source, with one module added under `tools/fmt`, the two emissions were compared file by
file.

**Measured**: that case, one lowering process, 46.8 G instructions to 27.8 G and 14.7 to
8.4 CPU-seconds; 484 of the 487 modules the store holds are read as heads. A test run
costs 7% to 17% fewer instructions
(`archive/perf/2026-12-27-emit-heads-first.rRQ0ic/REPORT.md`).

**A part does the same.** An emission of the changed units alone lowers those and
nothing else, so its drive reads every other module of their import closures as its
heads, by the same rules (`part_plan.partWithout`; a module that declares an interface
keeps its bodies, as in the forecast). An attempt whose module the store does not serve
ends before its drive, and the run starts again with every body. A one-module emission
of the compiler costs 7% to 20% fewer instructions by where the module sits (13.11 G to
10.51 G for `types.tc_unify`), and leaves the same bytes
(`archive/perf/2026-12-27-part-heads-and-plain-link.KRkAAr/REPORT.md`).

**Not done yet.** The source of a module read as its heads is still read and its saved
syntax decoded whole (the loader, about an eighth of what is left); its heads alone
would do. The forecast is made after the load for the same reason.
