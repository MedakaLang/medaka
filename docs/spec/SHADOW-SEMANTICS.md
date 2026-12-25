# Name Resolution Semantics (the lexical ladder)

**Status:** specification, ruled by Val 2026-11-04 (option A, the lexical ladder),
implemented by sprint `shadow-ladder-1` (#4890, shadow ladder sprint): the compiler
implements this ladder, and the older S1-S9 regime is gone. The earlier
2,469-line text (clauses S1-S9, the decision matrix, the per-stage table) is archived at
[`archive/design/SHADOW-SEMANTICS-S1-S9.md`](../../archive/design/SHADOW-SEMANTICS-S1-S9.md).

**Scope:** what one bare lowercase name `n` written in module `M` denotes, when several
declarations carry that spelling: a local binder, a top-level function, value or extern,
an interface method, an imported name, a prelude name. `A.n` (dotted) is a qualified
occurrence: it is outside the ladder and is answered by L10.

Constructors, types, interfaces and effect labels have a ladder of their own
(`name_scope`'s `namespaceBinding`), with their own ambiguity errors (`R-AMBIGUOUS-CTOR`
and the ambiguous type, interface and effect-label errors). It follows Rust's import
rule, with one exception and one deferral, and a module's export surface binds these
namespaces by L10(a), as it binds values:

- **NS1 (own over imports).** The module's own declaration of a name answers over every
  import of that name in its namespace. An explicit import of it (a member list, a dotted
  name, `export import m.{...}`, or a constructor a `T(..)` member brings) is a located
  error at the import member, `R-IMPORT-OWN-NAME`, as L4 says for values. A wildcard, bare
  or alias import loses to the own declaration silently.
- **NS2 (explicit over wildcard).** A type, interface or effect label an explicit import
  binds answers over one a wildcard import binds, in either order, as L3 says for values.
  Two declarations at one rung are a located ambiguity error at the occurrence. The
  type-origin stamp the typechecker reads is the module's scope's answer, so it follows the same rule.
- **NS3 (constructors: one import rung, deferred).** Every unaliased import binds a
  constructor at one rung, so an explicit `T(..)` and a wildcard that bring two
  constructors of one spelling are ambiguous, in either order. Letting the explicit one
  answer, as NS2 does, is deferred (MedakaLang/medaka#1319).
- **NS4 (labels are installed; exception).** Every import of a module installs every
  label it exports, a bare import and a module alias included: an import that names the
  label (a member list or a dotted name) at the explicit rung, any other import at the
  wildcard rung. Two installed labels of one spelling at one rung are ambiguous.
- **NS5 (the prelude is the last rung).** An own declaration or an import of a type or
  label spelled like a prelude one answers over the prelude's. An interface never does,
  because a program cannot declare a prelude interface's name
  (`docs/spec/SYNTAX.md`), and a program's constructor cannot reuse a prelude
  constructor's name. The prelude answers
  last in the type, interface, effect-label and constructor namespaces, takes part in no
  ambiguity and names no importer; a language-provided head or label (`Int`, a tuple head,
  `IO`) answers as an identity of the builtin origin.

- **NS6 (a constructor is its declaration).** A constructor is identified by the module
  that declares it and its name. `A.T` denotes the constructor `T` the module `A` names
  declares or carries through an `export import`, in an expression, a pattern, a record
  construction and a variant update, whatever other `T` the module declares or imports,
  and no later stage asks for it by the bare spelling (MedakaLang/medaka#4115). Two
  aliases, or an alias beside an own or an imported declaration, are therefore never
  ambiguous. Two modules under one alias are, when both have a `T`.

Only a `T(..)` member, a wildcard and a module alias bind a constructor. A plain member
or a dotted name binds the type alone, a self-named one included: after `import m.{T}`
or `import m.T`, an occurrence of `T`'s constructor `T` is unbound, and the error names
the remedy `import m.{T(..)}` (MedakaLang/medaka#5478). A record head (`R { .. }` in a
construction or a pattern, `R { r | .. }`) and a constructor pattern are constructor
occurrences under the same rule: after `import m.{R}` the head `R` is unbound with the
same remedy, a head naming a type whose constructor is spelled otherwise is an unknown
constructor, and beside another import's constructor `R` the head is that constructor,
whose fields it must name (MedakaLang/medaka#5546). A `newtype`'s constructor is
bound by no import of its module and carried by no re-export, whichever spelling names
it: `import m.{N}`, `import m.N` and `import m.*` bind the type `N` alone, and a hub's
`export import m.{N}` or `export import m.*` carries the type alone, so an importer of
the hub that also imports another constructor `N` means that one (MedakaLang/medaka#5443).
An `export import m.{...}` carries constructors only through `T(..)`.

## 1. The ladder (clauses L1-L10)

- **L1 (one name, one declaration).** A bare lowercase name occurrence denotes exactly one
  declaration, chosen by the name and the scope it is written in. The receiver type, impls,
  constraints and the occurrence's syntactic position (applied, piped, sectioned, passed
  as a value) take no part in the choice.
- **L2 (the rungs).** Innermost first: (1) local binders (lambda and pattern variables,
  `let`, local `let rec`); (2) the module's own top-level declarations, including the
  methods of interfaces it declares; (3) explicit imports (`import m.{x}`, or
  `import m.{y as x}` binding `x`); (4) wildcard imports (`import m.*`: every exported
  value and every method of every exported interface); (5) the prelude (the values `core`
  exports, the runtime catalog's `extern` names as values (`Ident NsValue runtime n`), and
  its interface methods alike: a name only the prelude binds as a function is that function
  at rung 5, and no import of an interface name changes that). A name `core` declares
  without `export` is bound at no rung outside `core`: it is unbound in a program, the
  program's own declaration of that spelling shadows nothing, and generated code (L6) names
  `core`'s exports only. `import m.{I}` (an interface name) and `import m as A` bind no bare method name. Record fields are not
  bare bindings: `data W = W { size : Int }` defines no function `size`; `w.size` reads
  the field and the bare `size` is whatever the ladder says without the field. An own
  `extern`, an own top-level function and a local `let rec` each take their rung (an own
  `extern size` or `let rec size` beats an imported method `size`, measured in S-census
  F-Q1 on check, run and build).
- **L3 (ties).** The innermost rung that binds the name answers. Two distinct declarations
  at one rung 3-5 are a located ambiguity error at the occurrence; two at rung 2 are a
  duplicate-declaration error. In particular (F-R4) an interface method and a top-level
  function, value or extern of one name declared in one module is that duplicate error; it
  extends the existing rule for two interfaces declaring one method
  (`R-DUPLICATE-IFACE-METHOD`). One declaration reached by two paths (a re-export hub) is
  one binding, not two. A name never used is never ambiguous.
- **L4 (rung 3 against rung 2, F-R3).** An explicit import of a name the module also
  declares at top level is a located error at the import member. A wildcard import loses to
  the module's own declaration silently.
- **L5 (method or not).** A name bound to an interface method is a method occurrence and
  dispatches by type as dictionary passing always does. A name bound to anything else is an
  ordinary reference. Nothing after the ladder re-decides which. An unannotated recursive
  definer is covered: its own name inside its own group is rung 2, never the method.
- **L6 (generated names).** A name the desugarer generates (`slice`, `sliceInclusiveEnd`,
  `index`, `setIndex`, `display` in interpolation, `andThen` and `pure` in `do`,
  `deferThen` and `deferPure` in `defer`, `fromEntries` in map and set literals, `hash`,
  `eq`, `compare`, `debug`, `derivedHashStep`, `derivedDisplayWrap`, `toRep` in
  `deriving`) denotes the prelude declaration, whatever the module binds. The desugaring
  of `r := v` is the runtime's `setRef` extern under the generated name `$setRef`
  (`setRefName`), declared in `runtime.mdk` as `__setRef__` and renamed by desugar like
  the guard sentinel `$fallthrough`; no program can bind it, so a user, imported, parameter
  or local `setRef` leaves `r := v` alone, and an `extern` of either `runtime.mdk`
  spelling outside `runtime.mdk` is refused (`T-FFI-RESERVED-NAME`).
  The references a build inserts after resolving, the located form of `panic m` and the
  one of a prelude `xs[i]`, denote the runtime's and the prelude's declarations in the
  same way, whatever a program declares or binds under those spellings.
- **L7 (operators).** An operator denotes its prelude method; no bare binding changes it.
- **L8 (reaching a hidden method).** A method hidden by rungs 1-4 is reached through a
  module alias (`import core as C`, then `C.m`) or a member alias
  (`import core.{m as m2}`). There is no interface-qualified syntax, and no dict-var
  carve-out: a `=>` constraint on the receiver does not make the bare name mean the method.
- **L9 (engines agree; pin values).** `check`, `run` and `build` (and wasm) agree on every
  program. Agreement alone is not evidence: two engines can be wrong the same way for
  months, and a silent wrong value (S0 silent wrongness) exits 0 on every verb. Each
  fixture pins the expected value, derived from the clause, not captured from a binary.
- **L10 (qualified occurrences and export surfaces).** (a) A module's export surface binds each
  name it exports, in each namespace: a value or a method, a constructor, a type, an interface,
  an effect label. A name the module exports and declares at top level (L2 rung 2) is bound to
  its own declaration: a wildcard re-export of another declaration of that spelling in that
  namespace is not carried, and an explicit re-export of one is the L4 or NS1 error in the
  module that writes it. A private top-level declaration of that spelling settles nothing on the
  surface, and a constructor of an abstract type or of a `newtype` is private in this sense. One
  exception: a re-exported interface method survives the module's own interface method of the
  same spelling (two methods are two declarations, L3). Among re-exports the explicit one
  answers over the wildcard one, as L3 says for imports: a name an `export import` writes, or a
  constructor its `T(..)` brings, is bound in that namespace to the declaration it names there,
  and a wildcard re-export's other declaration of the spelling is not carried, whichever line
  comes first. Two explicit re-exports of two declarations under one name in one namespace are a
  located error at the later member, `R-DUPLICATE-REEXPORT`, used or not. `T(..)` does not
  write the constructors it brings: `T(..)` and `U(..)` that bring two of one spelling are
  accepted together, and that spelling is ambiguous where it occurs. The methods an
  interface member brings are not written by it, so they hide nothing. Every other exported name
  is bound to every distinct declaration its re-exports carry, at any hop count (L3: one
  declaration by two paths is one). A re-export that names an interface carries the methods of
  that interface which the source's surface binds, and no other declaration of their spellings.
  A namespace is settled by itself: an own type `T` hides a carried type `T` and leaves that
  type's constructor `C` on the surface unless the module exports a constructor `C` of its own.
  `T(..)` names the constructors that the types the surface binds `T` to have there, each of them
  that type's and no other constructor of its spelling, and, where none of them is spelled `T`,
  a constructor spelled `T`; it is refused when an own constructor hides them all, and a member
  that names a constructor `C` whose type the surface does not bind is refused with an import
  of the declaring module. A record's fields belong to its constructor and go where the
  constructor goes. (b) A qualified
  occurrence `A.n`, where `import m as A`, denotes the declarations that `m`'s export surface
  binds `n` to; when several imports name the alias `A`, the declarations of all their surfaces.
  One declaration answers, and the occurrence is a method occurrence exactly when it is an
  interface method (L5). Two or more are a located ambiguity error at the occurrence, whether
  they are values, methods or both, and whether one surface binds them or several do; an import
  that brings them is accepted while no occurrence names them. A qualifier is written, by
  `as A`, or derived from the module's name (`import thing.{x}` derives `Thing.`,
  `docs/spec/SYNTAX.md`), and a written one answers over a derived one: beside
  `import m as Thing`, `Thing.n` reads `m`'s surface alone, whichever import comes first. Two
  written aliases of one spelling, like two derived ones, name both surfaces.
  `import core as C` reads the prelude's surface (L8). (c) A member alias `import m.{n as k}` binds `k` at rung 3 to the
  declarations that `m`'s export surface binds `n` to, and an ambiguous `k` is reported where it
  is written.

## 2. Consequences of the ruling

- **F-R2.** The `=>` carve-out is gone. Inside a module that declares a function `n` beside
  an imported method `n`, a receiver typed by a constraint variable still calls the
  module's `n`. The method is reached by `C.n` or `import core.{n as n2}`.
- **F-R3.** `import m.{x}` plus a top-level `x` in the same module is the L4 error, located
  at the member `x`. `import m.*` plus the same top-level `x` is accepted and `x` is the
  module's own.
- **F-R4.** `interface I { size : a -> Int }` plus a top-level `size` in one module is the
  L3 duplicate error, located at the second declaration.
- **F-R5.** `import c.{Pick}` (an interface name) beside a use of the prelude function `fst`
  leaves `fst` the prelude's, whether or not `c` is also imported elsewhere in the graph. The
  interface's method `fst` is reached only where a rung binds it (L2, L5). Pinned by
  `x25_prelude_standalone_beside_iface_name_import`, `x26_prelude_standalone_beside_iface_name_import_noimpl`
  and `x27_prelude_standalone_iface_in_graph_not_imported` in `test/shadow_fixtures`.
- **F-R6.** A prelude declaration reached by an explicit import, directly or through any number of
  re-export hubs, with or without an alias, is the same declaration with the same constraints
  as the prelude's own (L3: one declaration by two paths is one binding). `import hub.{clamp}`
  where `hub` is `export import core.{clamp}` calls `clamp` with its dictionary. Pinned by
  `x28_prelude_constrained_via_hub` through `x34_prelude_constrained_via_two_hubs`.
- **Warnings.** `W-PRELUDE-METHOD-SHADOW` stays and its statement stays true: an interface
  method declared in `M` beats the prelude standalone of the same name inside `M` (rung 2 over
  rung 5). No other shadow warning or ambiguous-shadow error exists: the
  ladder settles every bare name by scope, so there is no further disagreement to report.
- **Own definitions keep their meaning.** A stdlib module that defines its own `length`
  beside the prelude's keeps meaning itself in its own module (rung 2 over rung 5); it
  never meets a live-impl receiver for the method inside that module.

## 3. Decision table (census classes)

Rows are the classes of programs whose answer the ladder moved, taken over a whole-tree
census at base `217afb473` (225 programs). Each moved program falls in exactly one.
Examples are `file:line` rows of that census.

| class | what moves | deciding clause | example |
|---|---|---|---|
| C1 | the importer arm picked the METHOD at a live-impl receiver; the ladder picks the import (silent where its type fits, else a located type error) | L2 rung 3 or 4 over rung 5, L1 | `parsec/lib/toml.mdk:42` (`orElse`) |
| C2 | the definer `=>` dict-var carve-out (or an unannotated recursive definer) dispatched the method; the ladder picks the module's own function | L2 rung 2, L5, L8 (F-R2) | `probes/p4/a.mdk:1` (#4714: today `E-PANIC intToString`, ladder `500`) |
| C3 | explicit import of a name the module also declares: new located error | L4 (F-R3) | `compiler/tools/lint_scope_test.mdk[inline-str]:120` (`expectEqual`) |
| C4 | interface method and function of one name in one module: new duplicate-declaration error | L3 (F-R4) | `compiler/types/effect_bindings_test.mdk[inline-str]:908` (`size`) |
| C5 | a desugar-generated name was captured by a user binding; it moves to the prelude | L6 | `probes/c5/display_derive.mdk:4` (today `T mine`, ladder `T 1`) |
| C6 | `import m.{I}` admission made a name a shadow; the ladder ignores the admission | L2 (an interface name binds no bare method) | `probes/p2/with_n.mdk:5` (today `2`, ladder `1`) |
| C7 | alias, re-export or multi-declaration cases decided the shadow | L3 (one declaration by two paths is one binding), L8 | `test/dict_fixtures/1386-alias-reproB-standalone-collision-rejected/control.mdk:8` |

A class C8 (a move no clause answers) means the clause list is incomplete; the census at
base found none. The one row that fits no instrumented site, `probes/p4/a.mdk`, is a
site gap, not a clause gap: L2 rung 2 and L5 answer `500`.

### Worked example: #4714 (P4, unannotated recursive definer)

```medaka
length n = if n == 0 then 0 else 1 + length (n - 1)
main = println (length 500)
```

The module declares `length` at rung 2 with no signature. Inside its own body the
occurrence `length (n - 1)` is rung 2 (L2), the function, so it is an ordinary reference
(L5); nothing re-decides it as the prelude method `length`. The program prints `500` on
check, run and build (L9). Today `run` panics (`E-PANIC intToString`) and the built binary
prints a heap address at exit 0. With a signature `length : Int -> Int` it already prints
`500`; the ladder removes the dependence on the signature.

## 4. Clause map from the S1-S9 regime

Existing citations of "SHADOW-SEMANTICS S2" and kin in `compiler/**`, `test/**` and
`docs/**` name the clauses of the archived text. They resolve as follows; sub-labels
(`S1-NS`, `S1-PRELUDE`, `S2-DECL`, ...) go with their parent clause. Row and cell numbers
(`row 26`, `cell d11`) index the archived matrix, which grades the old regime and is
replaced by the re-graded gate under `test/diff_compiler_shadow_semantics_test.mdk`.

- **S1 (shadow-hood) -> L2, L3, L4.** Which names were shadows. Now no notion of shadow:
  the rung table decides. `S1-SCOPE` and `S1-CHAIN` (nameable in `M`, re-export chains)
  become L2's import rungs reading the module's export surface; `S1-NS` (the per-method
  admission by `import m.{I}`) becomes L2's "an interface name binds no bare method"
  (class C6); `S1-PRELUDE` (a prelude standalone against a method, `W-PRELUDE-METHOD-SHADOW`)
  is rung 2 over rung 5, section 2.
- **S2 (applied) -> L1, L2, L5.** The inversion (a definer wins inside its module) is L2
  rung 2. The importer arm (a live impl picks the method) is deleted: L1 forbids the
  receiver taking part. `S2-DECL` (which declaration among several, import-order
  independence) is L3: one declaration per rung, ties are errors, order never decides.
  `S2-IMPORT-DIFFER` is class C1.
- **S3 (N-way) -> L3.** Several interfaces declaring one name: ambiguity at rungs 3-5,
  duplicate at rung 2.
- **S4 (value position) -> L1.** Position takes no part; an applied, piped, sectioned and
  value occurrence mean the same declaration.
- **S5 (ungrounded receiver) -> L1, L8.** The `=>` carve-out is removed (F-R2); the method
  is reached by `C.m` or a member alias.
- **S6 (module-independence) -> L2, L3.** The answer depends on the module's scope alone,
  not on the impls graph-wide.
- **S7 (path agreement) -> L9.** Kept in spirit, section 1: agreement between engines is
  not evidence; pin values.
- **S8 (arity and typaram arity) -> L1.** Arity and type-parameter count no longer gate a
  choice; they remain ordinary type errors where the chosen declaration does not fit.
- **S9 (constrained standalone) -> L5.** A constrained function is an ordinary reference
  when the ladder binds it; no dictionary channel decides method versus function.

## 5. Where the spec meets the other documents

- `docs/spec/SYNTAX.md` "Import aliasing (`as`)" and `docs/spec/language-design.md`
  "Module System" state the import forms against these clauses.
- The re-graded gate is `test/diff_compiler_shadow_semantics_test.mdk`; each row names its
  L-clause. The fixtures are `test/shadow_fixtures/`.
- `x19_prelude_module_alias_escapes_shadow.mdk` and
  `x20_prelude_member_rename_lands_on_shadow.mdk` pin L8.
- Diagnostic codes: `compiler/DIAGNOSTIC-CODES-DESIGN.md`.
