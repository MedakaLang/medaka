# Instance scope: a module means what its imports say

**Status:** implemented by sprint `instance-scope` (#5312), §6's deletion of
I7 and of `libraryUserImplRefs` included. Written 2026-11-14.
It answers #5288 (library calls that resolve to user-owned impls break a separately
built package), the question step 3 of the interpreter epic (#4811, package build) is
waiting on. The decisions in §9 were adopted under the `decision-triage` skill; Val can
overturn any of them on #5288. The census in §5 was measured at `015e16214` with a
throwaway diagnostic (§5 says how).

The question in one sentence: **when a call inside a library module needs an impl,
which impls may answer: every impl in the program, or the impls the library module can
see?**

---

## 0. Recommendation

Two rules, adopted together. Neither is sound alone.

- **S1. Scope.** The impls that can answer a goal arising in module `m` are the impls
  declared in `m`'s import closure: `m` itself, the prelude, and every module `m`
  imports, transitively. This replaces `docs/spec/DICT-SEMANTICS.md` I5 ("instance
  candidacy is graph-global").
- **S2. The orphan rule.** An `impl I t1 … tn` is legal only in a module that declares
  `I` or declares a type constructor that occurs in `t1 … tn`. Anything else is an
  orphan and `check` rejects it. This is the rule `docs/spec/language-design.md`
  already states under "No Orphan Instances", which no engine enforces today.

S1 makes a module's meaning a function of its import closure, so a library compiled on
its own means what it means inside any program. S2 makes that safe: with no orphans, a
closed goal finds the same impl whichever module solves it (§3), so narrowing the scope
loses nothing a program could observe.

The answer to #5288's two questions follows. A library call resolves against the
library's own instances. The package records nothing new and the linker checks nothing
new, because a library site can no longer select a user impl: the three programs the
split harness refuses today are rejected by `check` as orphans.

## 1. What happens today

`DICT-SEMANTICS.md` I2 and I5 assemble one instance environment over the whole loaded
graph before any body is elaborated. A site in module `a` can select an impl declared in
a module `a` does not import. The rule was adopted on purpose: with orphans allowed,
any narrower scope lets two modules solve the same goal differently, and I5 says so
("the price I5 pays for coherence is that a program's meaning is a function of the whole
loaded graph").

That price is what step 3 cannot pay. Three fixtures under `test/vm_split_fixtures/`
show it:

| fixture | the user module declares | effect on the library |
|---|---|---|
| `split_refuse_orphan_impl`, `split_refuse_orphan_ref` | `impl Pretty (Option a)`, where `Pretty` is the library's and `Option` the prelude's | the library's `prettySome x = pretty (Some x)` typechecks only because the user's impl exists |
| `split_refuse_overlap_impl` | `impl Pretty (List Int)` beside the library's `impl Pretty (List a)` | the library's `prettyInts _ = pretty [1, 2]` prints `user-ints+40`; compiled alone it prints `list2` |

The first library does not typecheck alone. The second typechecks alone and means
something else. A package built once cannot be either.

Graph-global candidacy has already cost one rule elsewhere. Top-level initialisation
runs modules in import order, so a value whose initialiser may run an impl outside its
module's import closure can read an uninitialised global. I7 of the initialisation rules
(`docs/spec/language-design.md`) rejects that with `T-INIT-UNIMPORTED-IMPL`, and each
module records which of its functions and impls "may run such an impl" so importers can
apply the rule too. Under S1 no site selects an impl outside its closure, and I7 has
nothing left to reject.

## 2. The rules

### S1. Scope

For a goal `C τ̄` arising at a site in module `m`, `match(IE, C τ̄)` ranges over the
impls declared in `reach(m)`: `m`, the prelude, and the transitive imports of `m`.
Every question the typechecker asks of the instance environment on behalf of `m` reads
the same set:

- selection of the `⊑`-minimum for a goal (`inst`);
- the `requires` and super goals of a selected impl;
- R-STABLE at a generalising binder ("another head unifies");
- improvement and determination ("the one matching instance", "the one unifying
  instance");
- the declaration-time existence check for a super impl;
- the coherence scan at an impl declaration.

`reach(m)` already exists as `DeclEnvs.deReach`, built for I7.

Import scoping of *names* is unchanged. `import map` with no member list still binds no
names and still brings `map`'s impls into scope, now by rule: `map` enters `reach(m)`.

### S2. The orphan rule

`impl I t1 … tn` declared in module `m` is legal iff one of:

- `m` declares the interface `I`;
- some type constructor occurring anywhere in `t1 … tn`, after alias expansion, is
  declared in `m`.

Otherwise `check` rejects it with a new code, `T-ORPHAN-IMPL`, located at the impl's
interface token. The message names the interface's module and the modules of the head's
type constructors, and gives the remedy: declare the impl in one of them, or wrap the
type in a local `data`.

"Occurs anywhere" is deliberate. `impl Eq (List Color)` in the module that declares
`Color` is legal, although its head constructor is the prelude's `List`. That is the
case Val kept legal when the declaration-stability rule was declined on #4010, and
§3 shows the proof needs no more than this. Rust's rule is stricter (§7).

A head with no type constructor at all (`impl I a`, `impl I (f a)`) is legal only in
`I`'s module. A head built only from structural types (a tuple, a function, a record)
is legal only in `I`'s module as well: nobody else declares anything in it.

### S3. Compiler-provided types

A type the compiler provides (`Int`, `List`, `Array`, `U8`, …) has no declaration, so
S2 needs to be told who declares it. Most belong to the prelude. The sized integers and
`Array`, whose impls sit in `u8` … `i64` and `array`, belong to the standard library as
a whole: a module the stdlib owns may declare an impl for one, and a user module may
not. Ownership is the loader's path fact (`stdlibOwnership`), not the module's name:
the first implementation matched the name `u8`, which rejected the scratch copy of
`stdlib/array.mdk` that the property harness compiles and would have accepted a user
module called `array`. A scratch entry that stands for a stdlib file inherits that
file's ownership.

`(1 : U8) == 2` needs `import u8`, because `Eq U8` is declared there. Before S1 that
import could be anywhere in the program; under S1 it must be in the closure of the
module that writes the comparison (measured: a module that takes a `U8` and compares
it without importing `u8` was accepted when the entry imported `u8`, and is rejected
now). Moving the impls into the prelude instead would cost prelude
size on every `check`; the N4 ruling measured that for three `U64` impls and accepted it
only because the prelude's own code needs them.

One gap remains and is recorded in §10: a compiler-provided type can be named without
importing its home.

## 3. Why it is coherent

**Claim.** Under S2, a closed goal has the same candidates in every module that can
state it. So S1 and graph-global candidacy select the same impl for every closed goal.

*Argument.* Let `G = C τ̄` be a closed goal arising in `m`, and let impl `J`, declared
in module `n`, match it: `σ(head J) = τ̄`. Every type constructor in `head J` occurs in
`τ̄`, and `J`'s interface is `C`. By S2, `n` declares `C` or one of those constructors.
A module can only state a type built from declarations in its import closure (a type
reaches `m` through a name `m` imports, whose own module imports the declaration), and
it can only state `C` by importing it. So `n ∈ reach(m)`. Every impl that matches `G`
is in scope at `m`.

The same holds for the `requires` and super goals of the selected impl, which are closed
goals over subterms of `τ̄`.

**Corollary: no duplicate heads across modules.** If modules `n1 ≠ n2` both declared an
impl with the same head, each would declare something the head mentions and so each
would import the other. Imports are acyclic.

The corollary is about identical heads only. Two modules that do not import each other
can still declare overlapping impls where neither is more specific
(`impl C (Result TA b)` in the module of `TA`, `impl C (Result a TB)` in the module of
`TB`). A closed goal both match is ambiguous wherever it can be stated, by C1. A goal
that is not closed commits in its own module (below), so an unsigned binder in each
module would reduce through that module's impl and one program would answer
`C (Result TA TB)` two ways, with no goal site in either module seeing the overlap.
Such a pair is therefore an error of the program that loads both modules
(`T-CONFLICTING-IMPL`, Val 2026-11-16;
`test/dict_fixtures/i5-scope-incomparable-overlap-unrelated-modules`). When one of the
two modules imports the other the pair stays a warning, because the importing module
has both impls in scope and reports a closed goal that matches both
(`test/dict_fixtures/i5-scope-incomparable-overlap-importing-module`). The sweep is a
statement about the program, so it keeps reading every impl in the graph. It is the one
rule here under which a module that checks alone can be rejected in a program: Rust
avoids the case by forbidding both impls outright (its orphan rule does not count a
local type below a foreign head), which S2 deliberately does not do.

**Goals that are not closed.** These are the only places S1 changes an answer, and in
each the new answer is the one separate compilation requires.

- *A rigid goal under a signature.* `f : Eq a => List a -> Bool` solving `Eq (List a)`
  commits to the general impl today (DICT §6.1, choice-point 3: specialisation is not
  retroactive). Unchanged.
- *R-STABLE at an unsigned generalising binder.* Today a downstream
  `impl Eq (List Color)` unifies with the library's `Eq (List a)`, so the library
  binder keeps the goal quantified and the user's impl wins at `a := Color`. Under S1
  the library does not see that impl, reduces the goal, and behaves as its signed twin
  does. An unsigned library binder stops depending on who imports it.
- *Improvement and determination.* Today a downstream impl that unifies with a library
  goal can make it ambiguous, so a user impl can break a library that compiled. Under
  S1 it cannot.

## 4. What the package build gets

- The stdlib typechecks and lowers once, against itself. No user program can change
  what it means, so `medaka build` (whole program) and `medaka run` (package plus
  bytecode) agree by construction rather than by a link-time check.
- An interface file for a module (#4791, #4792) is a function of that module's import
  closure. Under I5 it was a function of the program.
- `libraryUserImplRefs` in `compiler/backend/package_plan.mdk`, the split harness's
  refusal, and class C7 of `test/vm_split_gaps.txt` are deleted. The three
  `split_refuse_*` fixtures become `T-ORPHAN-IMPL` rejection fixtures.
- User impls still reach library code the ordinary way: as a dictionary argument.
  `sort` on a user type receives the user's `Ord` method table (v3-2). That is evidence
  travelling (DICT I3), not candidacy, and nothing here changes it.
- `INTERPRETER-DESIGN.md` L5 ("nothing in the language needs whole-program knowledge")
  said the census found no such feature. Instance candidacy was one. With S1 the law
  holds.

## 5. Census

Measured at `015e16214`. A throwaway diagnostic in `checkCoherence`
(`compiler/types/tc_global.mdk`) reported every impl whose module declares neither its
interface nor a type constructor of its head, and `medaka check` ran on each of the
6,863 `.mdk` files in the tree. An impl in a file that fails before the coherence scan
(a parse-error fixture) is not counted, nor is program text held in a string literal.

| where | orphan impls | files | under S2 and S3 |
|---|---|---|---|
| `stdlib/` | 40 | 7 | all legal: the sized-integer modules' impls for their own type (39) and `impl Filterable Array` in `array`; S3 names those modules as the types' homes |
| `compiler/`, `pds/`, `sqlite/`, `parsec/`, every other project, every `*_test.mdk` sibling | 0 | 0 | |
| `test/dict_fixtures` | 33 | 30 | rejected |
| `test/core_ir_typed_modules_fixtures` | 11 | 11 | rejected |
| `test/llvm_fixtures_modules` | 7 | 5 | rejected |
| `test/run_check_agreement_fixtures` | 7 | 7 | rejected |
| `test/import_order_fixtures` | 4 | 4 | rejected |
| `test/vm_split_fixtures` | 3 | 3 | rejected; these are #5288's three programs |
| six other fixture directories | 7 | 6 | rejected |
| **total** | **112** | **73** | 40 legal, 72 rejected in 66 fixture files |

Seven more impls have a foreign head constructor over a local type
(`impl Debug (List Color)`); S2 admits them (IS3).

No production code is rejected. The 66 fixture files fall in three classes, and the
migration slice sorts each file into one:

- **Incidental.** The fixture tests something else and happens to implement a prelude
  interface for a prelude type, or a local interface in a second file. Repair: wrap
  the type in a local `data`, or move the impl beside the interface.
- **About cross-module candidacy.** The fixture exists to pin I5 (`r2_widening`,
  `import_order`'s `init-unimported-impl-*`, the `w_selfkey_foreign` pair). It is
  retired with the rule it pins, or rewritten as a `T-ORPHAN-IMPL` rejection.
- **About #5288.** The three `split_refuse_*` programs become rejection fixtures.

How many answers S1 changes once the orphans are gone, measured with S1 built: a
two-arm `medaka check` over the same 6,863 files (base binary against the scoped one,
comparing exit code, inferred schemes and diagnostics) changed 9 files, every one of
them a fixture that declares an orphan. No program free of orphans changed its
verdict, a diagnostic or an inferred scheme. §3's unification cases are real (the
`test/dict_fixtures/i5-scope-*` units pin each) but nothing in the tree depended on
the old answer.

Cost: `medaka check compiler/driver/medaka_cli.mdk`, user-mode instructions, three runs
each on a loaded box: base 83.3 to 83.9 billion, scoped 83.6 to 85.2 billion (medians
83.7 and 84.2, +0.7%, inside the run-to-run spread). `diff_compiler_perf_scaling`'s
modules shape: ratios 2.31 and 2.56 against 2.29 and 2.54 at base, ceiling 3.0.

## 6. What it deletes

- I7 of the initialisation rules, `T-INIT-UNIMPORTED-IMPL`, and the per-module record
  of what "may run an impl outside the closure" (`unimportedSelections` in
  `compiler/types/tc_solve_entail.mdk`, the orphan nodes of the initialisation graph in
  `compiler/types/tc_init.mdk`, the carried rows in the module interface).
- `libraryUserImplRefs`, the split refusal and ledger class C7 (§4).
- `ieCandidacyVisibleAt`, a predicate that is the constant `True` and exists to mark
  where a scope would go. S1 gives it a body or replaces it.
- The four hazard classes DICT I5 lists for "adding an unrelated module to a build"
  (new acceptances, new rejections, silent answer changes, unsatisfiable contexts).
  Adding a module a module does not import can no longer change it.

## 7. Precedent

| language | scope of instances | orphans | regarded as |
|---|---|---|---|
| Rust | the crate graph a crate depends on | hard error (E0117); the type or trait must be local, with a stricter covering rule than S2 | necessary; the friction is answered with the newtype pattern, not by relaxing coherence |
| Haskell (GHC) | the import closure of the module | allowed, `-Worphans` warns | orphans are the known source of incoherence (two `Set`s built under different `Ord` instances); the community treats the warning as an error in libraries |
| PureScript | the import closure | hard error; the instance must be in the module of the class or of a type in the head | unregretted; this is S2 almost exactly |
| OCaml | no type classes; modular implicits propose lexical scope | n/a | n/a |

No mature language resolves instances over the whole program. Rust's covering rule is
stricter than S2 so that an upstream crate can add an impl without breaking downstream
ones (a semver property). S2 does not need it for coherence, and it would reject
`impl Eq (List Color)`.

## 8. Alternatives

- **Keep I5; the package records every instance selection and the linker re-resolves.**
  Each library site with a closed goal reads its dictionary through a cell the linker
  patches after re-running selection against the user's impls. It keeps today's
  semantics. It also keeps a library that does not typecheck alone legal, makes an
  interface file a function of the program, makes every `run` re-solve the stdlib's
  goals, and cannot serve R-STABLE or determination, which change a library binder's
  *type*. It is "global instance resolution at link time", which L5 names as a design
  finding.
- **Keep I5; refuse at link time.** The package records nothing and `run` refuses a
  program whose impls could change a library selection. Deciding "could change" exactly
  is S2 plus the unification cases of §3, checked late and reported at the wrong place,
  while `medaka build` goes on accepting the program with the other meaning.
- **S1 without S2.** GHC's position. `split_refuse_overlap_impl` then prints `list2`
  from the library and `user-ints+40` from the entry: one goal, two answers, silently.
  The #3633 ruling says an impl never silently loses.
- **S2 without S1.** Closed goals agree, but R-STABLE and determination still read the
  whole graph, so `build` and the package can still disagree on an unsigned or
  under-determined library binder.
- **S2 per package, not per module.** Rust's granularity. It lets `impl Display U8`
  live anywhere in the stdlib, but the argument of §3 needs the declaring module in the
  solver's closure, and a package is not in a module's closure. Medaka has no package
  boundary in the language to hang it on.

## 9. Decisions

Each was run through the three questions of `decision-triage` on 2026-11-14.

| | decision | settled by |
|---|---|---|
| IS1 | Instance scope is the import closure (S1). Amends DICT I5 and I2, and the A-3.6 (#1558) and RUN-055 rulings that made candidacy and super-existence graph-global. What is new since those rulings: the stdlib package, and S2 as a way to get coherence without the whole graph. | Q2: Rust, GHC and PureScript all scope by the import graph; none regrets it. Q3: one rule makes separate compilation, interface files and per-module caches sound. |
| IS2 | Orphan impls are a `check` error (S2), not a warning. | Q1: `language-design.md` "No Orphan Instances" already states it. Q2: Rust, PureScript; GHC's warning is the regretted form. A warning would leave the program meaning what §1 shows. |
| IS3 | S2 counts a type constructor anywhere in the head, not only at its head position. | Already ruled in substance: `impl Eq (List Color)` stays legal (#4010, the declined declaration-stability rule). §3 needs no more. |
| IS4 | Compiler-provided types get a home module by table (S3); their impls do not move into the prelude. | A measurement: the N4 ruling's prelude cost. Internal and reversible. |
| IS5 | A `*_test.mdk` sibling is its own module for S2. | A measurement: no test sibling in the tree declares an orphan (§5). Revisit only if a real test needs an impl for its subject's type. |

Alternative kept cheap to restore: IS1 is one predicate (`ieCandidacyVisibleAt` and its
successor), IS2 is one check.

## 10. Residuals

- **A compiler-provided type named without its home.** `U8` can be written in a module
  that does not import `u8`. A goal on it there finds no impl and is rejected (§2 S3). If the prelude ever declared a fully general `impl I a`, such a module would
  select it while an importer of `u8` selects `I U8`. No stdlib interface has a fully
  general impl today (measured: no `impl I a` in `stdlib/`). Filed as a follow-up; the
  fix, if one is ever needed, is to refuse a goal that mentions a homed type whose home
  is outside the closure.
- **Drivers that do not say who owns a module.** `check`, `run` and `build` pass the
  loader's ownership fact. The in-process check of `medaka test`, the LSP, the REPL and
  the probe entries do not, and there a module of unknown ownership is allowed an impl
  on a sized integer or `Array` (never on a prelude type). A user impl of that kind is
  therefore reported by `check` and `build` and not by the editor. Follow-up: thread
  the fact through those drivers and delete the unknown case.
- **Unsigned exported library binders.** §3's R-STABLE case changes an inferred type
  only when a downstream module declares a more specific impl. The implementation
  sprint's differential run reports every such change in the tree.

## 11. Implementation

One sprint, cut with `sprint-plan`. The order matters: S2 lands first so that S1's
change is, by §3, visible only in the unification cases.

1. **S-orphan-census.** The S2 predicate and the home table as a pure function with
   tests; the full-tree census of §5 regenerated from it.
2. **S-orphan-migrate.** Every in-tree orphan repaired (§5's table says how per class),
   with `T-ORPHAN-IMPL` still off.
3. **S-orphan-reject.** `T-ORPHAN-IMPL` on; the `split_refuse_*` fixtures become its
   rejection fixtures; spec text for S2.
4. **S-scope.** S1 at the instance environment's read seam (`ieUniverseAt`,
   `ieRowsVisibleAt`, the bucket accessors, the `ieRowsAll` readers), with the perf
   contract of that seam kept (no per-module rebuild of the universe). A differential
   over every corpus against the pre-slice binder; each changed answer is one of §3's
   cases or a defect. Spec: DICT I2 and I5 rewritten.
5. **S-delete.** §6: I7 and its machinery, `libraryUserImplRefs`, class C7, the
   `split_refuse` ledger rows.

Step 3 of the interpreter epic (package emission, #4793) is unblocked when slice 5
merges.
