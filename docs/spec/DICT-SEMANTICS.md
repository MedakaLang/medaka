# Dictionary-Passing Semantics for Medaka Interfaces

**Status:** specification (theory-first). **Scope:** the elaboration of
constrained, interface-using source programs into an explicit
dictionary-passing core, and the conditions under which that elaboration is
sound and coherent — including overlapping instances resolved by
most-specific-wins specialization (§3, §6).

## 0. Purpose and the non-derivation principle

Medaka's interface machinery — `interface`/`impl`, `=>` constraints,
`requires` — has been a recurring source of defects. The defects cluster:
return-position dispatch, nested/structured dictionaries, superclass
(`requires`) entailment, cross-module identity, selection among overlapping
instances, and an eval-vs-emit split in *where* a dispatch decision is made.
These are symptoms of an implementation
that grew incrementally without one authoritative answer to two questions:

1. **What is a dictionary** (its shape), and
2. **How is evidence built and threaded** (its discipline).

This document fixes those answers **from the theory of qualified types**, not
from the current code. It is deliberately written without consulting
`resolve`, `method_marker`, `typecheck`, `dict_pass`, or either evaluator. The
intent is a target the implementation can be *audited against*. Where this
spec and the implementation disagree, that disagreement is a finding to
triage — the spec is not a description of present behavior.

Theory anchor: the **theory of qualified types** (Jones) and the
**dictionary-passing translation** for type classes (Wadler & Blott 1989; Hall,
Hammond, Peyton Jones, Wadler, "Type Classes in Haskell"). Dictionary passing
is exactly *evidence translation*: a constraint is discharged by constructing
an evidence value, and a class method is a projection out of that evidence.
"Theory, not code" is consistent with "anchored on prior work" — the theory is
external to Medaka's implementation.

Terminology bridge (Medaka surface → theory; no implementation terms):

| Medaka surface | This document |
|---|---|
| `interface C a` with methods | class `C` of arity-1 (the spec generalizes to n params) |
| `impl C T` | instance `C T` |
| `requires` on an interface | superclass predicate |
| `requires` on an impl / `=>` in a signature | instance context / qualifier predicate |
| dictionary (informal) | evidence value for a predicate |

**Revision (2026-07-31): C1's quantifier is corrected — it is the closed goals `inst`
decides, not the ground goals** (owed before **F-3d** of #311/#614; recorded on issue
1155). §6 C1 said *"for any ground `C τ̄`"* while §6.1.3 says `inst` also fires at
**rigid**-variable goals and commits there, and §3's determinism paragraph already
cited C1 as covering them (*"wherever `inst` fires"*). C1, and with it §6.1.2's (b)
and (c), now quantify over every goal that **reaches** `inst` — closed, not discharged
by `assum`/`super`, **and not abstracted by `gen` into the binding's context** (that
third exit is what keeps the clause off deferred predicates). The class is the ground
goals plus the rigid-variable ones. The argument that the old wording genuinely left
the rigid class uncovered rests on §6.1.2's *"acceptance is per-goal"* — **not** on any
claim that the old wording was unsatisfiable or undecidable, both of which were offered
in an earlier draft and are wrong; §6 C1's ⚠️ states the strongest opposing reading and
defeats it there.

**The change is a two-way move on acceptance, and both directions are real.** Rigid
goals enter C1's scope (a narrowing that changes no program's status under this
document — §3 `inst` was already inapplicable without a `⊑`-minimum, rigid or ground —
and moves only what an implementation is obliged to check and diagnose). Predicates
discharged by `assum`/`super` leave it, and that is a genuine **acceptance widening**
in (c)'s direction: a program whose only occurrence of an ambiguous predicate is
discharged from a context, with no caller, was rejected before and is accepted now.
Correct under per-goal semantics, unobservable in any program that constructs the
evidence — but a widening, and §6 C1 carries the counterexample rather than the word
"inert".

Two side repairs travel with it. C1 now says **at most one** `⊑`-minimal element, so an
**empty** matching set is `inst` inapplicability rather than a C1 violation — it was
literally a violation before, under either quantifier. Every clause that read
**totality** out of C1 is corrected to stop; **§6 C1's ⚠️ carries the list, and this
banner deliberately does not repeat it** — an earlier draft kept a second copy here,
which went stale the moment the list grew, exactly as the count inside that ⚠️ had.
One list, one place. And §6.1.2 now records
that the (a) → (b) → (c) ladder **breaks at α-equal heads** — at (b) ⇒ (c) under the
preorder reading of (b) the document now fixes, at (a) ⇒ (b) under the antisymmetric
one, and either way **(a) ⇏ (c)** — so C1's rigid half may not be derived from (a).
See §6 C1's ⚠️ and §11's C1 row.

**Revision (2026-11-14): §8 I5 is re-stated; instance candidacy is the import closure.**
I5 read "instance candidacy is graph-global" and I2 "global instance environment". Both
are replaced: a goal is answered from the instances of the import closure of the module
it arises in (I5), and an impl may be declared only beside its interface or a type of
its head (I5.1). C4 is restated as what the two together guarantee. The design and the
census are in `docs/design/INSTANCE-SCOPE-DESIGN.md`. The 2026-08-07 revision below
describes the clause this one replaces.

**Revision (2026-08-07): two CLAIM repairs in §8 I5 and its §11 row — no rule changes.**
Both were claims reaching past their evidence, in the clause that carries this document's
one licensed acceptance widening, so they are corrected in place with the superseded text
quoted rather than deleted. (1) I5's consequence class **(1)** asserted, in the present
tense, that the widening *"is carried by a fixture that could not pass before"*. **No such
fixture exists**: `test/dict_fixtures/` holds `s8-*` units for I1, I2 and I3 only, and the
design assigns the fixture to A-3 (#1112, OPEN). ⚠️ The repaired clause says *"gated by a
CONFORMANCE fixture"* and not "gated", because class (3) **was** pinned — **inversely** —
by `test/must_fail_fixtures/1072-overlap-xmod-bare-head-arm-order/`; the clause named it
and said the red it would go is the drain. 🚨 **That fixture NO LONGER EXISTS in the tree**
(derive: `ls test/must_fail_fixtures | grep 1072`), so class (3) is pinned by nothing
today — see `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §9.5a for the current disposition,
which also records that its absence must not be read as "already drained". (2) I5's
§11 row closed by quoting a `SHADOW-SEMANTICS.md` **S2** gloss that S2 itself retracted on
2026-08-06 (#1375) — that row is the DICT half of the **reciprocal citation** #1375 added,
so a stale quotation there is load-bearing, not decorative. Repaired to S2's current
wording; the row's 🔴 PARTIAL verdict is deliberately unchanged. **(2) is #1380's item 3;
(1) is not filed anywhere** — it was found while verifying item 3, which is the argument
for enumerating this clause's claims by class rather than repairing the one that was
reported. #1380's other two items are **not** repaired here: they are
`SHADOW-SEMANTICS.md`'s, and that document is not this one's to edit.

**Revision (2026-08-01): §8 gains I6 — the three heads I4 does not cover.** I4 says
every *declaration* has a module-qualified identity; it says nothing about the heads
this implementation builds with **no declaration behind them**. **I6** pins the three,
each of which fails a mechanical reading of I4 in a different direction: a head
fabricated from a **type-parameter name** (a rigid variable, which must carry *no*
identity — I6.1), a **builtin** head such as a tuple constructor (one program-global
identity, *not* the writing module's — I6.2), and the **empty module id** (neither an
identity nor a wildcard; the absent case must be unrepresentable — I6.3). I6.2 splits
into two conjuncts — *one type* and *unforgeable* — and the second is the
soundness-bearing one. I6.1 and I6.3 also carry a **joint corollary neither states
alone**: a rigid variable cannot remain in the type-constructor node. Each conjunct
carries its own §11 row. Most of I6 holds in the tree today **only because the
name-collapse I4 rejects is still in place**, which is why those rows say "carried"
rather than "enforced": the stage that implements I4 (A-1, see #1110) has to keep them
on purpose.

**Revision (2026-07-30): six rules that the implementation had been enforcing — or
failing to enforce — with no governing clause are now written down** (#1107, Stage S
of the typechecker target-architecture arc, epic #1122). They are **§4.1** (`gen` at a
local binder: uniform abstraction, the value-restriction gate, evaluation-timing
neutrality, predicate deferral), **§5.1** (impl completeness, extraneous methods, and
where a phantom-method rejection belongs), **§6.2** (group scheduling and when `inst`
may commit), **§6.3** (numeric-literal defaulting), **§7.1** (driver unimodality), and
**§8 I4/I5** (module-qualified identity in every namespace; instance candidacy over
the import closure). Each carries a §11 row, and not one of those rows reads ENFORCED-as-stated
— they are UNIMPLEMENTED, PARTIAL, DIVERGENT or HOLED. **These clauses describe the
target, not the tree.** Two of them license behaviour changes stated in the clause
itself rather than left to a migration to discover — **I5** (re-stated 2026-11-14;
I5.3 lists where the scope is observable) and **§6.2 T4** (which carries a normative
"not before I5" constraint). And one, **§4.1
G3**, is explicitly a valid argument about a value set the implementation has never
been **shown** to have — #1150, the last known counterexample, was fixed 2026-08-26,
but no hole is not the same as set equality — so it may not be cited as discharged: it
is F-1's (#1082) gate. As of this revision the gate is open: the migration landed on a
3-engine (eval/native/wasm) green spike over the value set `isNonexpansive` decides
(owner ruling, 2026-09-26) — see the §11 G1/G4 rows for the current status.

**Revision (2026-07-16): overlapping instances are specified.** Overlap with
specialization — `impl Foo Int` alongside `impl Foo a`, the more specific
instance winning — is an **intended Medaka feature** (owner decision); the
implementation deliberately accepts such pairs. The original spec forbade all
overlap (the old C1), which left the tie-break *unspecified* — and "overlap
makes `inst` nondeterministic" was not a hypothetical: with no written
tie-break, the implementation's several resolution paths diverged on which
overlapping instance wins (#203, an S0 across all four execution paths). This
revision defines the specificity order (§3), makes `inst` select by it, and
relaxes C1 (§6) to "unique most-specific match", so that entailment remains a
**total, coherent function** and every resolution position — top-level,
argument, return, nested `requires`, superclass projection — is obligated to
the *same* winner. Points where a defensible alternative design exists are
collected in §6.1 rather than silently chosen.

⚠️ **Two phrases in the paragraph above are SUPERSEDED by the 2026-07-31 revision
and are kept only as the historical record of what that revision said.** C1's
condition is now *"at most one `⊑`-minimal element"*, not *"unique
most-specific match"* — the difference is existence, and it matters. And C1 does
**not** make entailment a *total* function and never did: it bounds the winner
from above and asserts no existence, so a goal with an empty matching set leaves
entailment undefined (the missing-instance rejection). Read §6 C1 and §3's
well-formedness paragraph for the operative statements; this paragraph is
history, and is deliberately not rewritten, because a superseded revision note
that has been quietly edited stops being a record of anything.

---

## 1. Source language (the qualified fragment)

We model only what bears on dictionaries. Types and predicates:

```
τ  ::= a | T τ̄ | τ → τ              -- monotypes (a: type var; T: type ctor)
π  ::= C τ̄                          -- predicate: class C applied to type args
ρ  ::= P ⇒ τ                        -- qualified type
σ  ::= ∀ā. ρ                        -- type scheme
P  ::= {π₁, …, πₙ}                  -- predicate set (the constraint context)
```

A **class environment** `CE` records, for each class `C`:
- its parameter(s) `ā_C`,
- its **superclass predicates** `super(C) = {D₁ ā_C, …}` (Medaka `requires` on
  the interface), and
- its **method signatures** `m_i : ∀ā_C. C ā_C ⇒ τ_i` — every method's type
  mentions `C ā_C` as a constraint; `ā_C` may appear in argument position,
  result position, or not at all (see §5).

An **instance environment** `IE` records, for each declared `impl`, an
**instance declaration**

```
instance Q ⇒ C T̄        -- Q = the impl's own context (Medaka requires/=>)
```

where `T̄` are the instance head types and `Q` is the (possibly empty) set of
predicates the instance depends on. The instance also carries the method
implementations `{m_i ↦ e_i}` for `C`. Distinct instances of the same class
**may have overlapping heads** (two heads that unify); §3's specificity order
and §6 C1 govern when that is legal and which instance a goal resolves to.

We write `⌜·⌝` for the core (target) language: source minus predicates, plus
explicit evidence abstraction and application (§7).

---

## 2. Evidence representation — what the theory dictates

This section answers question (1). The representation is **derived from the
entailment rules** of §3, not chosen for convenience: the shape of evidence is
whatever lets superclass and instance-context evidence be **resolved once at
construction** — reached thereafter by a projection or a captured closure — and
never re-resolved at the use site.

**Definition (dictionary).** Evidence for a predicate `C T̄` is a record

```
DictC⟨T̄⟩ = {
    methods:  m₁ ↦ v₁, …, mₖ ↦ vₖ    -- impl of each method at T̄, each closed over
                                       -- the instance-context evidence (§3 `inst`)
    supers:   D ↦ DictD⟨σ̄⟩            -- one per superclass D ā_C ∈ super(C),
                                       -- with σ̄ = [T̄/ā_C](D's args)
}
```

That is, a dictionary is **structured and nested**: it *contains* sub-evidence
for every predicate it transitively depends on — its superclasses appear as
`supers` sub-dicts, and its instance-context evidence is captured inside the
method closures — rather than naming them for later lookup. (Superclass head args
are written `[T̄/ā_C](D's args)`; for the common case `D ā_C` this is just `D T̄`.)

**Why nested, from the rules (not from code).** Entailment has two
non-assumption rules: superclass projection (§3, `super`) and instance use
(§3, `inst`). For `super` to be a total, side-effect-free *projection*
— `P ⊢ D T̄ ⇝ supers(e).D` — the `D`-evidence must already be *present inside*
the `C`-evidence. If instead a dictionary were a flat key (e.g. only an
instance identity) and superclass evidence were recovered by re-running
resolution at the use site, then:

- the use site re-derives `D T̄` independently of how the `C T̄` evidence was
  built, so the two can disagree when resolution is path-sensitive — a direct
  **coherence** break (§6); and
- nested constraints whose evidence is itself constraint-dependent (an
  instance context `Q` mentioning class parameters) cannot be reconstructed at
  all from a flat key: that evidence is captured in the method closures at
  construction time, and a flat impl-key discards it. This is the structural
  cause of the "nested element-dict" class of failures.

**Verdict:** evidence is a tree of dictionaries. Superclass predicates are
**`supers` fields**, resolved once at construction and thereafter only
projected; instance-context evidence is **captured in the method closures** at
construction, never re-resolved. A flat, impl-key representation is *unsound for
the general case* and admissible only as a representation **optimization** under
the side conditions of §8 (a dictionary with no superclasses whose methods
capture no context evidence is isomorphic to its instance identity, so it may be
represented by that identity — but the general shape is the tree).

**Uniformity of nested resolution.** Every piece of sub-evidence in the tree —
each `supers.D` field, and each instance-context dict captured in a method
closure — is built by the **same entailment judgment** (§3) as a top-level
goal, at the types of the *construction site's* goal instantiation. Under
overlapping instances this is load-bearing: a nested obligation (the
`requires` context of a general instance, discharged at a now-concrete type)
must select the most-specific instance at that type exactly as a top-level
goal there would. Sub-evidence is therefore **never pre-baked at the instance
declaration** against the general head — a polymorphic instance's context and
supers are resolved per construction goal — and never resolved by a different
lookup (first-match, declaration order, "the instance syntactically at hand")
than top-level goals use. A construction path with its own weaker lookup
agrees with top-level resolution on non-overlapping instance sets and
diverges precisely under overlap; that is the defect class of #203 (§10).

**Equal evidence exists once.** The tree is the meaning of evidence, not its size.
An instance with two prerequisites on related types (`C (Box a) requires C a, D a`,
with `D (Box a)` alike) names the same sub-dictionary along two paths at every level
of the type, so the tree is exponential in the type's depth while the number of
distinct predicates in it is linear. An implementation MUST take time and space in
the number of distinct dictionaries, never in the size of the tree, from the solver
to the running program. The implementation keeps evidence as a graph: two
occurrences of one dictionary are one node (`instanceRoute`,
`compiler/frontend/route.mdk`), whether the goal is closed or stands under a binder
whose given dictionaries it names, and each stage reads a node with children once.
Sharing changes no result: a dictionary is immutable, building one runs no code of
the program, and no program can compare two.

Method values `v_i` are closed over their needed evidence — both the instance
context `Q` (captured at construction, §3 `inst`) and any constraints internal
to the method body — so projecting `methods.m_i` yields a directly-applicable
value. (Exception: a method whose *own* signature adds a constraint over a fresh
variable not fixed by the instance keeps that dictionary abstract; projection
then yields a value still awaiting that dict at the call site.)

---

## 3. Entailment: constructing evidence

The judgment

```
P ⊢ π ⇝ e
```

reads: under the in-scope predicate assumptions `P` (each available as an
evidence variable), predicate `π` is entailed, **witnessed by evidence `e`**.
`P` is the constraint context of the enclosing scope; its members are bound to
evidence variables `d_π`.

### Specificity

Instance heads may overlap; the `inst` rule below therefore needs a
**tie-break**, and the tie-break must be a property of the instances and the
goal alone — never of search order, declaration order, or resolution position.

**Definition (specificity, `⊑`).** For instances `I_A = (Q_A ⇒ C Ā)` and
`I_B = (Q_B ⇒ C B̄)` of the same class (head variables taken disjoint),

```
I_A ⊑ I_B    iff    ∃σ.  σ(C B̄) = C Ā
```

— `I_A` is *at least as specific as* `I_B` iff `I_A`'s head is a substitution
instance of `I_B`'s head. The relation compares **heads only**; the contexts
`Q_A`, `Q_B` play no role (§6.1, choice-point 1). Write `I_A ⊏ I_B`
(*strictly more specific*) for `I_A ⊑ I_B ∧ ¬(I_B ⊑ I_A)`.

`⊑` is a **preorder on instances** — reflexive (`σ = id`) and transitive
(compose the substitutions) — and descends to a **partial order** on heads
up to renaming: mutual substitution instances are equal up to a variable
bijection (antisymmetry modulo α). Two instances with α-equal heads are
`⊑`-equivalent yet distinct, which C1 (§6) rejects as ambiguous — duplicate
heads never tie-break.

For a goal `π = C τ̄`, define the **matching set**

```
match(IE, π) = { I ∈ IE  |  ∃φ.  φ(head(I)) = π }
```

Overlap — `|match(IE, π)| > 1` at some goal — is **permitted**. What §6 C1
requires is that there be no *rival* winner: `match(IE, π)` must have **at most
one** `⊑`-minimal element. Where one exists it is the goal's *most-specific
matching instance*, written `min⊑(match(IE, π))`. (The matching set is finite,
and in a finite preorder a unique minimal element is a minimum — equivalently,
one matching instance is `⊑` every other matching instance.) If two
`⊑`-incomparable instances match and no matching instance lies `⊑`-below both,
no minimum exists and the goal is **ambiguous overlap** — rejected, not chosen
from. ⚠️ The other way to have no minimum is for `match(IE, π)` to be **empty**;
that is *not* ambiguous overlap and not a C1 violation but `inst` inapplicability
— the missing-instance rejection. C1 bounds the winner from above and asserts no
existence (§6 C1).

*Example (the #203 shape).* Let `IE` contain `DL_a = (Default a ⇒ Default
(List a))` and `DL_Int = (Default (List Int))`. Then `DL_Int ⊏ DL_a` (via
`σ = [Int/a]`). The ground goal `Default (List Int)` is matched by both;
`min⊑` is `DL_Int`, so **its** evidence witnesses the goal — at *every*
resolution position: as a top-level goal, and equally as the nested context
obligation that arises when `DL_a` is selected for the goal
`Default (List (List Int))` (matched only by `DL_a`) and its context
`Default a` is discharged at `a := List Int`. A path that hands that nested
obligation to `DL_a`'s evidence has changed the program's meaning.

### The rules

```
            (d_π : π) ∈ P
(assum)  ───────────────────
            P ⊢ π ⇝ d_π


            P ⊢ C T̄ ⇝ e        (D ā_C) ∈ super(C)
(super)  ──────────────────────────────────────────
            P ⊢ D T̄ ⇝ supers(e).D


            I = (instance Q ⇒ C T̄) ∈ IE
            I = min⊑(match(IE, C τ̄))      -- the unique most-specific match;
                                          -- none/no-unique ⇒ rule inapplicable
            φ a most-general matcher with  C τ̄ = φ(C T̄)
            for each πᵢ ∈ φ(Q):   P ⊢ πᵢ ⇝ eᵢ        -- ē = (e₁ … eₚ)
(inst)   ──────────────────────────────────────────────────────
            P ⊢ C τ̄ ⇝ DictC⟨τ̄⟩{
                  methods = φ(impl_C) closed over ē;
                  supers  = { D ↦ e_D | D ā_C ∈ super(C),
                                        P ⊢ [τ̄/ā_C](D ā_C) ⇝ e_D } }
```

Notes.

- **`assum`** is dictionary-variable use: a constraint already in scope is
  witnessed by its bound variable. This is the rule that makes a constrained
  function *receive* rather than *rebuild* its evidence. An assumption answers
  only the goal it equals: the same interface declaration, and the same type at
  every argument position, effect rows included. `Eq (Option a)` does not answer
  `Eq a`, nor `Eq a` the goal `Eq (Option a)`; `Cv a Bool` does not answer
  `Cv a Int`; and `Debug a` does not answer an `==` at `a`, whatever order a
  context lists them in (`test/engine_fixtures/given_operator_predicate.mdk`,
  `test/run_check_agreement_fixtures/reject_given_other_argument.mdk`). A goal
  no assumption equals goes on to `inst`. An authority is part of that equality,
  as a row is (EFFECTS-SEMANTICS §6.9): an assumption that has the goal's types
  at another authority is another predicate. Where an instance has the goal's
  types the goal goes on to it, and the assumption is passed over
  (`test/effect_param_fixtures/given_other_authority_instance_accept.mdk`), though
  the instance's own context then finds no answer
  (`given_other_authority_reject.mdk`, `passedOver`). Where none has them, a
  qualifier of the goal that the body may still choose takes the assumption's,
  which then answers (`given_other_authority_no_instance_accept.mdk`); one that
  is fixed, as under a `Ref`, leaves the goal with no evidence
  (`given_other_authority_reject.mdk`, `fixedAuthority`). The assumptions also
  answer the selected instance's own context
  (`test/run_check_agreement_fixtures/accept_given_reduced_through_instance.mdk`).
- **`super`** is pure projection into the nested record — never a re-resolution.
  It is the formal meaning of `requires` on an interface. `super(C)` is a set of
  predicates, not of interfaces: `interface C a b requires R a, R b` has two
  superinterfaces, each owed where a `C` dictionary is built and each projected
  from one that is given
  (`test/run_check_agreement_fixtures/reject_super_second_argument.mdk`,
  `test/run_check_agreement_fixtures/accept_super_second_argument.mdk`).
  Each argument is a parameter of `C`: a `C` dictionary has no other type to build
  the superinterface's at, so a clause that names another variable is refused (`R-UNBOUND-TYPE-VAR`,
  `test/dict_fixtures/super-clause-unbound-variable-rejected.mdk`).
- **`inst`** is the only rule that *builds* a fresh dictionary. It selects the
  goal's **unique most-specific matching instance** `I` and resolves to *`I`'s*
  evidence: it recursively discharges **`I`'s own
  context `φ(Q)`** at the goal's (specific) instantiation through this same
  judgment — so nested obligations themselves resolve most-specifically —
  captures that evidence `ē` in the method closures, fills `methods` from
  `I`'s impl, and fills each `supers.D` by resolving `D τ̄` through entailment
  — not through `super`, which would need the very dict being built. Its
  recursive premises are what force the representation to be a tree. The
  context of the instance each `D τ̄` selects is therefore part of what the
  goal owes, and each impl declaration must entail it from its own `Q`
  (W-super, below).
- **When `inst` does NOT apply**, the formal premise above says only that the
  rule is **inapplicable** (`none/no-unique ⇒ rule inapplicable`), and *which*
  rejection follows depends on **why**. Two `⊑`-incomparable matches with none
  `⊑`-below both is **ambiguous overlap** (§6 C1). An **empty** matching set is
  the **missing-instance** rejection and is *not* a C1 violation (§6 C1's ⚠️) —
  and it need not be a rejection at all, since §3's precedence may already have
  discharged the goal by `assum`. ⚠️ This note read *"when the matching set has
  no `⊑`-minimum the program is rejected as ambiguous overlap"*, which collapsed
  the two and contradicted §6 C1 from inside the same section.

**Resolution determinism.** Entailment is intended to be a *function*: for a
given `(IE, CE, P, π)` at most one derivation exists up to evidence
equivalence (§6) — now **the unique most-specific derivation**, not the
unique derivation. Instance heads may overlap; `inst` stays deterministic not
by forbidding overlap but through its minimality premise: it applies only for
`min⊑(match(IE, π))`, which §6 C1 keeps free of a **rival** wherever `inst`
fires. Two `⊑`-incomparable matches with no common `⊑`-lower match are
**ambiguous overlap** and the program is rejected — most-specific-wins is a
total tie-break, never "pick one". That reject is an `inst`-vs-`inst` rule and
scopes to `inst` alone.

⚠️ **Note precisely what C1 supplies here, because this sentence used to
over-state it.** C1 gives *at most one* `⊑`-minimal element — never that one
**exists**. So `inst`'s minimality premise is either met by exactly one instance
or not met at all, and an **empty** matching set fails it just as an ambiguous
one does, for a different reason and with a different verdict (§6 C1). Existence
is `inst`'s applicability, not C1's guarantee. This sentence read *"which §6 C1
**requires to exist uniquely** wherever `inst` fires"* until the at-most-one
repair; its quantifier was already right, which is why it is cited in §6 C1 — and
is exactly why the rest of it went unexamined for a round.

When both `assum`/`super` and `inst` could apply, **`assum`/`super` takes
precedence**: a predicate already in scope is used, and `inst` fires only when
no assumption matches (GHC's rule). This is what makes this section's "nested
obligations themselves resolve most-specifically" realisable, and with it
§2's "never pre-baked at the instance declaration": inside the body of a
parametric instance the `requires` context is *in scope as an assumption*, so
the body forwards the dict built at the **construction site's** goal rather
than re-resolving its own rigid goal through `inst` to the general instance.
The two are therefore not in tension — they resolve at different types, and
`assum` is the one holding the construction goal's evidence. Note the
precedence is only reachable when an assumption actually **matches** the goal:
matching is structural, on rigid variables, never unification (§6.1.3) — given
`S a`, the goal `S (List a)` is *not* an assumption in scope, `assum` stays
silent, and `inst` correctly commits to the general instance.

In particular, the choice among overlapping instances is made **here, once,
during elaboration** — never re-made per resolution position, per engine, or at
run time (§6 "uniform resolution", §7).

**Well-formedness (for entailment to be a single-valued function).** Beyond
at-most-one most-specific match (§6 C1), resolution is decidable only if (W1) the
**superclass relation is acyclic** — otherwise `super`-search loops — and (W2)
**instance resolution terminates**. W2 is a rule on each *walk* through instance
contexts, not a static condition on declarations. Every walk that follows the
context `Q` of a selected instance — solving a goal (`inst`), checking an impl
body's goals (W3-inst), judging a boundary's prerequisites, checking a ground
obligation's nested `requires`, or building a dictionary's route — measures
each step by the structural size of the goal's whole argument vector, and all of
them use the one measure:
- a step to a premise `πᵢ ∈ φ(Q)` **strictly smaller** than its parent goal is
  free;
- any other step spends one unit of a fixed fuel (32);
- a premise **equal** to a goal already on the current walk (the same interface
  declaration, pointwise-identical arguments) is a **cycle**.

A cycle is rejected with `T-REQUIRES-CYCLE`, naming the instance whose context
repeats the goal; spent fuel is rejected with `T-REQUIRES-DEPTH`. Both are
located at the goal's site and reach every verb. Between two spending steps the
size strictly decreases, so every walk is finite, and because only a step that
does not shrink its goal spends fuel, a shrinking chain resolves at any depth its
types need. No declaration is rejected for its shape alone: an equal-size
context across classes (`impl U (List a) requires S (List a)`) is legal, and
only a walk that actually repeats or keeps growing a goal is reported. Most-specific selection itself adds no termination risk:
`match(IE, π)` is a finite subset of a finite `IE`, membership is one
one-sided matching problem per instance, and `⊑` between two heads is one
more — so `min⊑` is computed by finitely many decidable comparisons, before
any recursion. W1 + W2 + C1 together make entailment the **function** the
elaboration of §4 assumes it to be — **single-valued**, and that is the whole of
what they deliver. ⚠️ **They do not deliver TOTALITY, and this heading over-claimed
it in both of its previous forms.** C1 bounds the winner from above ("at most one
`⊑`-minimal element") and asserts no existence, so it cannot carry totality and
never could. Nor is entailment *"defined exactly where a matching instance
exists"* — a briefly-written repair that is false in **both** directions, by this
document's own cases: a non-empty matching set can still fail, when the selected
instance's own context `Q` is underivable (`inst` does not backtrack to a less
specific instance); and an
**empty** one can still succeed, when `assum` discharges the goal from `P`
(§5.1 M3's first bullet, where `match(IE, Mk a)` is empty at rigid `a` and the
program is nonetheless accepted). Where entailment is defined is `inst`'s
applicability *and* §3's precedence, not C1's business.

**W3 (method-scheme fidelity).** `inst` fills `methods` from `I`'s impl, and
`var` at every use site instantiates the **method's declared scheme** — so the
dictionary's method values must actually *inhabit* those schemes, at the
instance head, **at full generality**. For an instance
`I = (instance Q ⇒ C T̄)` and a class method

```
            m : ∀ā_C. C ā_C ⇒ ∀b̄ μ̄. Q_m ⇒ τ_m
```

(`b̄` the method-level type variables not bound by the class head, `μ̄` its
effect variables), the body supplied by `I` — or by the class's **default**,
which is checked by this same rule (it is the class-provided impl, at the head
`C ā_C` itself with `ā_C` also held rigid) — must satisfy

```
            (Q, Q_m) | Γ ⊢ impl_I.m ⇝ e_m : [T̄/ā_C] τ_m     with b̄, μ̄ RIGID
```

**rigid** meaning skolem constants: the body may not instantiate a `b ∈ b̄` to
a constructed type, may not identify two of them, and may not identify one with
a variable of `T̄`; a `μ ∈ μ̄` may not acquire a concrete effect atom nor be
identified with another. (One admitted exception on the effect side — a `μ`
identified with a **row parameter of `T̄` itself** — is a known, tracked
residual; see `EFFECTS-SEMANTICS.md` §6 "Known residual (#817)".) `b̄ μ̄` belong to the **caller** — `var` re-instantiates
them freshly at every use site — so a body that pins one inhabits a strictly
more specific type than the scheme every call site is entitled to. Checking the
body with *flexible* `b̄ μ̄` (unification metavariables) is unsound on both
axes, silently:

- **type axis** — `mk : a → b` with a body returning `42` fixes `b := Int`;
  a caller instantiates `b := String` and evaluation crashes (likewise a body
  forcing `b = c` between two method variables, or `b` = an instance variable
  of `T̄`);
- **effect axis** — the same body position can fix `b` to an *effect-bearing*
  type (`Unit →^⟨Stdout⟩ String`, alone or nested in a tuple or data argument);
  the caller pins `b` to the pure arrow and obtains a certified-pure value that
  performs IO — the laundering vein of
  [`EFFECTS-SEMANTICS.md`](EFFECTS-SEMANTICS.md) §6 (#814).

**W3 and graded interfaces.** One family of impls cannot satisfy W3 under a
*plain* interface signature: an effect-row-indexed container (`Async e a`) whose
functor/monad impls must store the method's callback in the container — the sound
result index is `e ⊔ e'`, inexpressible with the head fixed at `Async e`, so the
body can only typecheck by identifying a caller-owned effect variable with the
instance-head row parameter (the tracked #817 exemption). The resolution is
**graded interfaces** — the `Deferred*` family, interfaces over effect-indexed
constructors `f : Effect → Type → Type` whose signatures compose indices by the row
join in result position (`gmap : (a →^{e₂} b) → f e a → f (e ⊔ e₂) b`); see
[`EFFECTS-SEMANTICS.md`](EFFECTS-SEMANTICS.md) §6 "Graded (`Deferred*`)
interfaces" for the semantics, §6.1–§6.5 for the declared kind, and #820 for the
plan. Dictionary-wise nothing changes: a graded
interface elaborates to an ordinary dictionary, one instance per constructor
*family* (`impl DeferredMappable Async` — no overlap-on-grade dimension), grades erase
with the rows they are, and — the point — the graded impl inhabits its scheme at
full generality, so W3 holds for it with **no exemption**.

⚠️ **"No exemption" is a property of the design, not a description of the current
implementation.** Two verified S0s stand between the two: the `Effect`-kinded index
slot is not checked at unification at all (#1094), and a result-index occurrence is
miscounted as discharging the argument-coverage rule, so a graded impl that applies
its callback eagerly launders (#1095). Until those are addressed, migrating an impl
off the #817 carve-out and onto a graded signature moves it from a *tracked*
exemption to an *unchecked* one — filed, but with nothing in the type system
stopping it. See [`EFFECTS-SEMANTICS.md`](EFFECTS-SEMANTICS.md)
§6.7 for both mechanisms and §6.9 for what the graded design still leaves open.

W3 needs **no variance analysis**: rigidity decides scheme membership
uniformly. In particular a body like `mk d = k ⇒ k ()` (fixing `b` to a
callback-taking arrow — a shape a variance-aware effect check would be tempted
to admit, since the atom sits contravariantly) is rejected on the *type* axis
alone: `∀b` with `b` pinned to any shape is a lie to every caller, effectful or
not. This is the instance-side counterpart of `gen-sig`'s "a signature is a
contract the body must satisfy, not a floor it can raise" (§4): the method
signature is a contract the impl must meet **at every instantiation the caller
may choose**, not just one the impl finds convenient.

**W3-inst (the instance head is a declaration).** W3 holds `b̄ μ̄` rigid; the
variables `c̄` of the head `T̄` are held rigid too. They are the instance's own
quantifiers: `instance ∀c̄. Q ⇒ C T̄` is selected for every `c̄`, so each body is
checked as a signature's body is checked against its declared variables,

```
            (Q, Q_m) | Γ ⊢ impl_I.m ⇝ e_m : [T̄/ā_C] τ_m     with c̄, b̄, μ̄ RIGID
```

One rule, two rejections:

- **Pinning.** A body may not fix a `c ∈ c̄` to a constructed type, nor identify two
  of them. Such a body holds only for the narrower head it implies, while the
  instance is selected for the written one, so a receiver the written head admits
  reaches the body with a value of another type. `impl Sizer (P c d)` whose body
  annotates the `c` field `String` is rejected at the body with
  `T-IMPL-TOO-SPECIFIC`, naming the head it supports, `impl Sizer (P String d)`
  (#819).
- **Undeclared prerequisites.** A predicate the body leaves on `c̄` must be entailed
  by the givens: `Q` closed under superinterfaces (`requires Ord a` gives `Eq a`),
  the method's own `Q_m`, and the head `C T̄` itself. Each goal mentioning a `c` is
  reduced as §3 entails: a given ends the reduction (`assum` before `inst`, so
  `requires S (List a)` gives `S (List a)` as written rather than reducing it to an
  undeclared `S a`), and otherwise an instance reduces a goal with a constructed
  argument, with `c̄` rigid in its matcher, as a signature's variables are
  (`Pick a Int Int` is not reduced by `impl Pick x x x`). The goal is read at its
  final type, a literal's defaulted one included
  (`test/run_check_agreement_fixtures/accept_impl_requires_literal.mdk`). A goal whose arguments
  are all type variables is never reduced by an instance, exactly as in a
  signature's body: it is its own residual, so a blanket `impl Describe a` does not
  answer `Describe c` for a head variable `c`, and only a given does. The
  reduction is bounded by W2's measure, as on the signature path: a step that
  shrinks the goal is free, so a given that ends a shrinking chain is reached at
  any depth, and a cycle or spent fuel is rejected at the goal's site
  (`T-REQUIRES-CYCLE`, `T-REQUIRES-DEPTH`). A residual over
  `c̄` that no given answers is rejected at the goal's site with
  `T-IMPL-MISSING-REQUIRES`, naming the `requires` to add (#2721). Without the
  check such a residual was deferred forever: the impl obligation channel defers a
  non-ground predicate, and nothing grounds an instance's own variable. That holds
  for a residual with a constructed argument beside a `c` (`C (Int -> Bool) c`,
  `C (Box Bool) c`) as for an all-variable one: the obligation channel decides only a
  vector whose every argument has a constructed head. A residual that also mentions a
  variable of the body's own names no `requires`; it is rejected with `T-NO-IMPL`
  when no instance unifies with it.

A goal that an instance answers only by fixing a variable of `c̄` is rejected the
same way, whatever other variables it mentions: some instance head unifies with it
while `c̄` is free, and none does while `c̄` is rigid. `Conv c String` against the
only instance `impl Conv Int String` (#3817), and `Get (Box (List t)) b` for a head
variable `b` against `impl Get (Box a) a` (#3798), are each `T-IMPL-MISSING-REQUIRES`
at the goal's site, never a commitment to that instance. A goal no instance
answers even with `c̄` free is not checked here. Enforced in `inferMethodBody` by
`checkImplHeadRigidity` and `checkImplHeadPrerequisites`
(`compiler/types/tc_global.mdk`).

**W-super (the declaration entails its supers' instance contexts).** `inst` fills
`supers.D` by resolving `D τ̄` through entailment, so the context `Q_D` of the instance
`D τ̄` selects is part of what a `C τ̄` dictionary owes. A binder that reduces
`C τ̄` (`gen`, a signature's body, an impl body, a local `let`) discharges `C τ̄` by
`inst` and keeps only `φ(Q)`; were `Q_D` not entailed by `Q`, it would be dropped
there, and the super dictionary built at the use would run through evidence of the
wrong type (#3995). So each declaration is checked, as Haskell and Rust check theirs:
for `instance ∀c̄. Q ⇒ C T̄` and each **direct** super `D ā_C ∈ super(C)`, with `c̄`
rigid,

```
            I_D = min⊑(match(IE, [T̄/ā_C](D ā_C)))  = (instance Q_D ⇒ D T̄_D)
            Q, super*(Q) ⊢ φ_D(Q_D)                       -- entailment, c̄ rigid
```

Each goal of `φ_D(Q_D)` is reduced as W3-inst reduces a body's goal: a given of `Q`
or of its superinterfaces ends the reduction, an instance reduces a goal with a
constructed argument with `c̄` rigid in its matcher, a goal whose arguments are all
type variables is its own residual, and the walk is bounded by W2 (a cycle or spent
fuel is rejected at the impl). A residual over `c̄` is rejected at the impl
declaration with `T-IMPL-MISSING-REQUIRES`, naming the `requires` to add; a ground
residual no instance matches is `T-NO-IMPL` at the impl. When no instance matches
`[T̄/ā_C](D ā_C)` at all, and no given of `Q` answers `D T̄` either, the impl is
rejected with `T-MISSING-SUPER-IMPL` at the impl, whose message names both remedies:
an impl covering `D T̄`, or `requires D T̄` (for a derived impl, which takes no
`requires`: the `deriving` clause, or a hand-written impl). The same judgment holds
at a concrete head and a parametric one, so `impl C (Box Int) requires D (Box Int)`
is accepted with no `D` impl. The existence is asked of every impl row in the
program graph, by one matcher for the whole argument vector with `c̄` rigid
(`impl D (Box Int)` does not cover `D (Box a)`) and a repeated variable of the row's
head bound to one type (`impl D (Pair a a)` covers neither `D (Pair a b)` nor
`D (Pair Int Bool)`), so a super impl declared in a downstream module counts. The rows, qualifiers
and authorities of the selected impl's head hold at the head's own (EFFECTS-SEMANTICS §6.9):
`impl D (Unit -> <Stdout> Int)` is no super of `impl C (Unit -> <> Int)`, nor is
`impl D a a` one of `impl C (Unit -> <Stdout> Int) (Unit -> <> Int)`. Each is `T-MISSING-SUPER-IMPL`
(`test/dict_fixtures/super-instance-other-row-rejected.mdk`,
`test/dict_fixtures/super-instance-repeated-row-rejected.mdk`,
`test/dict_fixtures/super-instance-repeated-row.mdk`). Direct supers suffice,
because every impl is checked: in `Sub2 requires Sub`, `Sub requires Sup`, the impl of `Sub` is the one that
must entail the `Sup` instance's context, and the impl of `Sub2` only the `Sub`
instance's. This is a rule on declarations, so it rejects an impl that no use ever
reduces (`test/dict_fixtures/requires-super-decl-only-rejected.mdk`). It is
entailment at the declared head, not a pre-resolution of the super dictionary: a goal
may still select a more specific super instance (§6.1.4, point 4), and that instance's
context is carried to the binder that reduces the goal (**R-SUPER-CARRY**, below); a
generalizing binder whose uses could select different super instances does not
reduce the goal (§6.1.3, R-STABLE).
Enforced by `checkImplSuperContexts` beside `checkSuperImpls`
(`compiler/types/tc_global.mdk`).

**R-SUPER-CARRY (the reduced goal keeps its supers' contexts).** When a binder
reduces a goal `C τ̄` by `inst`, the super goals `D τ̄` its construction builds
(every super of `C`, transitively, at `τ̄`) each select an instance as the
construction does: `min⊑(match(IE, D τ̄))`, the goal's variables held as they stand
(§6.1.3). Each selected instance's context, instantiated at `τ̄`, is part of the
goal's residual, beside the residual of `C`'s own instance context, and is reduced
the same way. The binder treats that residual as every residual: a generalizing
binder (`gen`, a local `let`) quantifies it, R-STABLE and determination applying to
each of its goals; such a binder reduces `C τ̄` at all only when each of those super
selections is stable as well (§6.1.3, R-STABLE's super half: R-SUPER-CARRY makes a
super's context respect R-STABLE, and that half makes the super's selection respect
it); a signed binder, an impl body (W3-inst) and the end-of-body
obligation checker must entail it, and reject it at the goal's site otherwise. A
super goal the residual of `C`'s own context already answers, itself or through its
supers, adds nothing (the construction tries `assum` before `inst`), and by W-super
the super instance the declared head selects adds no goal, with one exception: a
super instance whose own context is unstable at a generalizing binder (R-STABLE) is
kept as a goal. Otherwise only a strictly more specific super instance adds one. So with `impl Sub (Box a)`,
`impl Sup (Box a)` and `impl Sup (Box (Two a)) requires Show2 a`,
`f x = useSup (Box (Two x))` has scheme `Show2 a ⇒ a → String`, `f True` is
`T-NO-IMPL` at the call when no `Show2 Bool` exists, and the signed
`f : a -> String` is `T-MISSING-CONSTRAINT` at its body
(`test/dict_fixtures/requires-super-carried-*.mdk`). Each super goal is entered
beside the goal on the W2 walk that reached it, as the route walk enters it, so a
cycle or a runaway chain through a super instance's context is rejected at the
goal's site. Enforced by `superGoalsEntered`, called from `residualPredsOf`,
`goalResiduals` (`compiler/types/tc_residual.mdk`) and `checkSuperGoalReqs` (`compiler/types/tc_solve_check.mdk`);
the last serves every ground goal, one a method's result type selects
(`checkSelectedReqs`) as one reached through an argument (`checkNestedReqs`), so
`(mk 1 : K Int)` is rejected when the instance `Base (K Int)` its dictionary
carries needs an instance at another effect row or authority
(`test/effect_param_fixtures/return_method_super_*.mdk`).

### Improvement by the one matching instance

`inst`'s matcher `φ` binds the **instance's** variables and no others: a goal's
free metavariables are constants to it. Where an instance head repeats a variable,
the types it stands at must therefore be equal as they are:
`impl Pick a a a` does not match `Pick (List t) (List Int) (List Int)`, and will
only once `t = Int`. Until then the goal is not that instance's. A binding group
keeps it in its scheme
(`test/dict_fixtures/match-goal-variable-is-constant.mdk`), a selection beside a
less specific instance is not stable
(`test/dict_fixtures/match-goal-variable-stable-selection.mdk`), and a goal nothing
settles is ambiguous (`test/dict_fixtures/match-goal-variable-ambiguous.mdk`).
Improvement is the one step that commits `t`.

**Rule.** Let `π = C τ̄` be a goal with a free metavariable. Let `U` be the
instances of `C` in `IE` whose heads **unify** with `π`, both sides' variables
free. If `U = {I}`, and `I`'s head matches `π` once each repeated variable's
bindings are unified jointly (#3521), then that unifier is applied to
`π`'s metavariables. Otherwise nothing is committed:

- `|U| = 0`: no instance can answer the goal, and the missing-instance
  rejection or deferral follows exactly as it would have.
- `|U| ≥ 2`: an overlap. This covers a second instance that only a later
  binding of a goal variable would make match, such as a numeric literal not yet
  defaulted. Committing there would decide the overlap by the order the
  variables happen to be solved in, so the goal is left undetermined.
- `U = {I}`, but `I`'s head has a type constructor where `π` has a variable
  that this boundary does not own — a signature's, an impl head's, an
  argument's, an enclosing binder's. Committing would decide a type the caller
  or the enclosing scope has the right to choose: the only instance
  `impl Show (List Int)` never fixes `Show (List t)` to `t = Int` when `t` is
  the caller's. For a variable the boundary owns, the commit is
  **determination** (below): the one instance whose head unifies with the goal
  is the one type the program can have at that position, and it is taken
  before numeric defaulting. This holds at every arity; see §4.2 OD3.
- A predicate in scope is another type `π` could have, one it can be instantiated to and
  cannot once the unifier is applied: which of the two answers `π` is not yet fixed
  (`test/dict_fixtures/local-boundary-given-beside-instance.mdk`).
- The commit would bind a variable of the group's own declared signature. A
  signature variable is rigid, and the check that a body is not less general
  than its signature has already run, so such a goal is left as it is. A fresh
  variable may still be bound *to* a signature variable: `g : a -> List a` with
  `g y = pick [y] []` fixes `pick`'s `t = a`.

**Signature variables in every matcher.** A top-level declared signature's
variables are rigid in every matcher that accepts a goal or commits a binding
against an instance head, not only in improvement: a goal that an instance
matches only by binding one (`weird : b -> b` posing `Get (Box (List t)) b`
against `impl Get (Box a) a`) is rejected at its site in the definition with
`T-MISSING-CONSTRAINT`, unless the declared context gives it
(`test/dict_fixtures/sig-var-rigid-free-var-goal.mdk`,
`test/dict_fixtures/sig-var-rigid-repeated-head-var.mdk`). An impl head's
variables are held the same way in its bodies (W3-inst above,
`test/dict_fixtures/impl-head-goal-only-by-binding.mdk`,
`test/dict_fixtures/impl-head-mixed-residual.mdk`). Every other declared variable
is held the same way, at its binder's close:

- An interface method signature's own variables, in an `impl` or default body:
  a goal of the body that an instance answers only by binding one is rejected at
  its site with `T-MISSING-CONSTRAINT` when the body closes, unless the method's
  own `=>` context gives it, closed under superinterfaces as a signature's is
  (`test/dict_fixtures/sig-var-rigid-method-var.mdk`,
  `test/dict_fixtures/method-given-through-super.mdk`). Nor does such an instance
  compete with the one that is generic in the variable: `impl Cv (W a) a` does not
  make `Cv b (R Int)` ambiguous beside `impl Cv a (R b)`
  (`test/run_check_agreement_fixtures/accept_method_context_reduced.mdk`).
- A variable written in an expression annotation, for the annotated expression:
  a goal of the expression that an instance answers only by binding one is
  rejected at its site (`test/dict_fixtures/sig-var-rigid-annotation-var.mdk`).
  Only a variable that is the annotation's own is held. One that meets a variable
  of an enclosing binder is that binder's, and its goals are held to the binder's
  context: `sum2 : Num a => a -> a -> a` may write `let z : a = x + y`
  (`test/run_check_agreement_fixtures/accept_annotation_enclosing_variable.mdk`).
  Past the expression the variable is its binder's: an annotated local that
  generalizes quantifies it (next item), and one that does not leaves it to the
  binder that will.
- A generalized local's own goals are improved before it generalizes, as a
  top-level group's are ("When" below), with each variable of an enclosing
  binder taking part as a constant. Its scheme is built from the improved type,
  so the local gets the verdict its top-level twin gets: `let k u = get (Box [])`
  generalizes to `k : a -> List t`, used at two element types it is accepted
  (`test/dict_fixtures/local-improved-get-two-uses.mdk`,
  `test/dict_fixtures/local-improved-where-two-uses.mdk`), and
  `weird2 : b -> b; weird2 x = k x` is `T-TYPE-TOO-GENERAL`, as with a top-level
  `k` (`test/dict_fixtures/sig-var-rigid-generalized-local.mdk`,
  `test/dict_fixtures/sig-var-rigid-generalized-local-pick.mdk`). From its
  generalization on, its quantified variables are its uses' to choose, as a
  signature's are its callers', and no matcher binds one: a goal improvement
  leaves on them stays in the local's scheme (§4 `gen`), and each use poses it,
  instantiated, to the binder enclosing the use, whose own rule then judges it.
  A leaf of that residual goal is either quantified or an enclosing scope's
  variable, which stays itself in the instantiated goal
  (`test/dict_fixtures/local-goal-on-enclosing-var.mdk`). Inside an impl body it is
  each use's goal, not the local's own, that `requires` must give
  (`test/dict_fixtures/impl-body-local-goal-is-its-uses.mdk`,
  `test/dict_fixtures/impl-body-local-goal-use-undeclared.mdk`), while a leaf on the
  head's variables alone is the body's at once
  (`test/dict_fixtures/impl-body-local-goal-head-leaf.mdk`). An own variable that
  improvement leaves open and no type of the local mentions is quantified or
  ambiguous at the local's boundary as at a group's (§4.1 G5).

Uniqueness is counted over unifying heads, not matching ones, because a
one-sided match undercounts. At `Pick (List t) (List n) (List Int)`, with `n` a
literal's variable, `impl Pick a (List Int) a` does not match yet but will once
`n` defaults. Committing `t` through `impl Pick a a a` alone then leaves a goal
both instances match. Pinned by
`test/dict_fixtures/impl-improvement-overlap-no-commit.mdk`.

**When.** At a top-level binding group's close, over the obligations the group
recorded, **before** §6.3's numeric defaulting and before the group
generalizes (`improveByUniqueImpl`, called from `processSCC`), and once more
after defaulting, since defaulting is a substitution like any other. Each time,
improvement runs before determination (below). Before
defaulting, so that `Get (Box Float) e` against the only instance
`Get (Box a) a` fixes `e = Float` before a literal at `e` could default it to
`Int` (`test/dict_fixtures/impl-improvement-before-num-default.mdk`). Before
generalization, so that a binding's scheme is built from the improved type
rather than having a quantified variable bound after the fact
(`wrap y = pick [y] []` generalizes to `a -> List a`;
`test/dict_fixtures/impl-improvement-unique-instance.mdk`). A local `let` or
`where` component settles at its own boundary first, before it generalizes, by the
same steps (`settleLocalBoundary`): improvement, determination, its numeric
defaulting, then improvement and determination again. Some types are still chosen by what
follows the boundary, and the one instance in scope does not choose them instead:

- A variable of a member's type is its uses' to choose, in result position as in an
  argument; at a binding that keeps one type (`let v = mk ()`) it is the enclosing
  binder's. Determination binds none of them, except one that numeric defaulting would
  fix at this boundary (§6.3 D3). So under the one instance `impl Mk Int`,
  `q : Mk b => b -> b` may bind `let v = mk ()` and use it at `b`, and an unsigned
  binder of the same body is inferred as `Mk a => a -> a`
  (`test/dict_fixtures/local-boundary-keeps-uses-choice.mdk`).
- An enclosing binder's variables take part in improvement as constants, and a goal
  that mentions one is determined at that binder's close, not here.
- None of these variables is rigid. An instance that answers the goal at some choice of
  them is a candidate, and a predicate in scope that the goal can still become keeps an
  instance from answering it
  (`test/dict_fixtures/local-boundary-given-beside-instance.mdk`,
  `test/dict_fixtures/local-boundary-given-ambiguous-rejected.mdk`).

A variable the boundary does own takes its type from the one instance. In
`let k z = [|5|][0]` the array's element type is in no member's type, so it becomes the
result's, and the literal `5` then defaults it: `k : a -> Int`, as at top level
(`test/dict_fixtures/local-boundary-determines-own-goals.mdk`).

The component's obligations still reach the enclosing group's close. One that
mentions a variable the component's scheme quantifies is each use's, posed at the
use's own variables (§4.1 G4). The enclosing close neither improves nor determines
it, and does not weigh it against another goal: binding an enclosing variable to a
quantified one would let that one out of its scheme
(`test/dict_fixtures/local-goal-of-uses-not-enclosing.mdk`).

**At a container literal.** `Name { … }` is `fromEntries [ … ]` pinned to the
container `Name`. Where the literal is read against a type that writes a
qualifier (`m : Map Int (String @"cfg/*")`) or has a function in a slot
(`m : Map Int (String -> <Stdout> Unit)`), the container's type is known
before the entries are, and determination runs there over the one goal the
builder poses, `FromEntries (Map Int (String @"cfg/*")) e`. No commit binds a
variable of the type the literal is read against, and `e`, which nothing else
mentions yet, is the literal's own. The rest of the program is still to be
read, so a variable of that type with no type yet is not rigid: an instance
that answers the goal at some type it could take is a candidate, as at a
local boundary. One candidate gives the entries their type before they are
read; none or two commit nothing, and the goal reaches the enclosing boundary
as it always did, so a variable solved after the literal still chooses among
the instances
(`test/effect_builtin_param_fixtures/literal_entry_open_variable.mdk`). Any
other literal is read entries first, so its goal is closed by the time a
boundary meets it
(`test/effect_builtin_param_fixtures/literal_entry_bound_accept.mdk`).

**At an element stored through an index.** `c[k] := v` is `setIndex c k v`, whose
goal is `IndexMut c k e` with `v : e`. Where the type of `c` holds a qualifier, an
index or a function (`Array (String @"cfg/*")`), determination runs over that goal
before `v` is read, as it does at a container literal: no commit binds a variable of
the container's type, `e` is the call's own, and one candidate gives `e` the type the
container stores its elements at. `v` then meets that type as an argument meets its
parameter: a text within the bound or a function that performs less is taken, and a
text outside it is refused at `v`. Read first, `v` would fix `e` at its own type, a
plain `String`, which no instance stores in such a container. A container of plain
elements has nothing to give, and its goal is closed by the time a boundary meets it
(`test/effect_builtin_param_fixtures/index_assign_bound_accept.mdk`).

**Inside a method body.** An `impl` body, and an interface's default method
body, is inferred outside every binding group, so its obligations never reach a
group's close. The body's own close runs the same steps over the obligations
the body recorded (`inferMethodBody`): improvement and then determination
(below) before the body's rigidity and head-prerequisite checks, and once more
after its numeric defaulting. The body does not own the instance head's
variables or the method's declared signature's variables, since a construction
site instantiates both, so both are held rigid; every other variable of a goal
is the body's. An `impl` body's head and method type carry the rigid
variables. A default body has no head, and its method type carries the
receiver's variables as well. `pick [] [3, 7]` inside `impl Q Int`, at the
declared result `List Int`, fixes `t = Int` as it does at top level
(`test/dict_fixtures/body-settle-pick-improved.mdk`). `v[0] + v[1]` inside
`impl Report (Array a)` determines `Index (Array a) k e` to `k = Int`, `e = a`
against the head's rigid `a`, so the dictionary that runs is the impl's own
`requires Num a` (`test/dict_fixtures/body-settle-index-element.mdk`).

**Before a held field read.** A read or update of a field that several records declare
waits for its receiver's type, which can be one only an instance gives: in
`jars[0].count` the receiver is the element of `Index (Array Jar) Int e`. Where a group,
a method body, or a test or property body closes with such a read still waiting,
improvement and determination run over its goals, held to the same rigid variables, and
the reads they give a receiver are resolved, until a round resolves none. A read that is
left is ambiguous and is rejected
(`test/dict_fixtures/index-element-field-read.mdk`,
`test/dict_fixtures/index-element-field-two-instances-rejected.mdk`). A statement
`c[k] := v` is likewise not judged until the type of `c` is known: it may stand alone
only when `c` is changed in place, and one whose container has no type when the module's
goals are settled is rejected
(`test/dict_fixtures/index-assign-container-known-later.mdk`,
`test/dict_fixtures/index-assign-open-container-rejected.mdk`).

### Determination by the one unifying instance

**Rule.** At the same group close, after improvement, let `π = C τ̄` be a goal
of any arity that is not closed. The group's **unowned** variables are
its declared signatures' variables, the variables in an argument position of
a member's type that every member's type mentions (§6.3 D3), and every variable of the
type of an unsigned member that signed members of its recursive group, still to be
inferred, use (`HM-CORE-SEMANTICS.md` §5); every other variable
of `π` (a result-position or body-local one, or an argument's that some member's type
lacks) the group owns
(`test/dict_fixtures/d3-group-variable-missing-determined.mdk`). Let `U` be the instances of `C` whose heads unify with `π`,
the unowned variables held rigid and the instance's variables fresh; every head
shape unifies by its structure, data, tuple, arrow, qualified and variable heads
alike (`goalCandidates`). Every instance in `U` is a candidate except one whose
first head unifies with `π` only by peeling a qualifier: an effect- or
constraint-qualified head (`<Stdout> Int`) elaborates to the type under the
qualifier, so against a `π` whose first position is already `Int` it is not a
second type `π` could have. Against a `π` whose first position is a variable,
binding that variable to the qualified head peels nothing, and the instance
counts. A candidate is kept only if its commit leaves every sibling goal on a
variable it binds satisfiable: a sibling goal the commit closes must have an
instance in `IE` (joint consistency; `siblingStaysSatisfiable`), read by types alone
while a row or an authority of the goal is still open: the instance then gives the
index its term (EFFECTS-SEMANTICS §6.9, `test/dict_fixtures/goal-key-by-goal.mdk`,
`test/dict_fixtures/numeral-key-open-row.mdk`). A sibling the
commit leaves open refutes nothing. The goals this rule determines are the ones the
group posed; a prerequisite of the instances they select has the rule below
("Through a prerequisite").
A prerequisite left open is judged at the boundary (**Reject**, below). If
exactly one candidate remains, and no predicate in scope at `π` is another type
`π` could have (a given of `C`, its own variables rigid, that unifies with `π` and
no longer does once `π` takes that head; a given whose every variable is absent from
its declaration's type, the `Sz a` of `Sz a => Int -> Int`, is no type `π` can have,
since nothing in the body has type `a`; nor is one that names a variable only the
scheme of a generalized local has, since what that local's body left open is the
enclosing boundary's, `test/dict_fixtures/determine-closed-local-context.mdk`), `π` is unified with a fresh instance of
its head, the fresh variables minted at the
group's own level so that a goal variable unified with one still generalizes.
Otherwise nothing is committed. So under `f : Pick Int b => b -> String` the goal
`Pick ?a b` of `pick 5 x` is not taken by the one instance `Pick Float c`; the
literal defaults and the given answers
(`test/dict_fixtures/determine-given-beside-instance.mdk`). A goal such a given and
an instance both leave open after defaulting is ambiguous (**Reject**, below;
`test/dict_fixtures/determine-given-ambiguous-rejected.mdk`). Where no instance's head unifies
with `π`, its rigid variables held, a predicate in scope is the only evidence there can be: when
exactly one, its own variables rigid, unifies with `π`, `π` takes its types, and with them its
rows and authorities. An instance that reaches `π` at some types of those rigid variables must
give it the predicate's types as well; where one gives others, `π` stays open (§6.2 T4,
`test/dict_fixtures/undetermined-method-goal-top-level.mdk`).
Under `g : Conv k (Dir p) => k -> Dir p -> …` the goal `Conv k (Dir ?q _)` of the body is the
given's goal (`test/dict_fixtures/determine-sole-given.mdk`); under two such predicates nothing is
committed (`test/dict_fixtures/determine-sole-given-two-rejected.mdk`). A goal with fewer positions than its
interface's heads (a per-slot projection of a wider goal) is not determined: the
positions it drops can still tell its candidates apart. Each pass sweeps the
group's goals until a sweep commits nothing, so a goal that another goal's
commit makes unique is determined in the same pass, whatever order the goals
were recorded in (`determineByUniqueInstance`, called from `processSCC` before
defaulting and again after it;
`test/dict_fixtures/determine-quiescence-apply-order.mdk`). A one-position goal
is determined by the same rule: `ignore2 zero` against the one instance
`impl Zero Int` fixes `?a = Int`
(`test/dict_fixtures/undetermined-sole-headed-determined.mdk`), and the one
instance `impl Sz a` is the evidence every engine dispatches through for an
open `Sz ?a` (`test/dict_fixtures/undetermined-sole-headless-determined.mdk`).

**Through a prerequisite.** Once the posed goals rest, let `ρ` be a prerequisite that is
not closed of an instance a posed goal selects *as it stands* (its head matches the goal,
binding none of the goal's variables), or of an instance such a prerequisite selects in
the same way. `ρ` is unified with the head of an instance `I` when

1. `I` is the only instance whose head unifies with `ρ`, the unowned variables held
   rigid. No sibling refutes a candidate here;
2. no predicate in scope is another type `ρ` could have, as for a posed goal;
3. every goal beside `ρ`, posed or prerequisite, on a variable the commit binds still
   has an instance whose head unifies with it, or a predicate in scope it can become;
4. the prerequisites below `ρ`, each taken from its one instance, come to an end under
   the measure of W2; and
5. the commit binds no variable of the type of a member of the group. `ρ` is then a
   predicate of the member's scheme, which a use can answer with a predicate in its own
   scope (`test/dict_fixtures/determine-prerequisite-quantified.mdk`). Where the member
   does not generalize, `ρ` is determined once every group of its module has closed. A
   variable that some member's type lacks and that no goal joins to that type (§4.1 G5)
   has no use to answer for it, so the group owns it here as it does in a posed goal
   (`test/dict_fixtures/determine-prerequisite-partner-variable.mdk`,
   `test/dict_fixtures/determine-prerequisite-partner-ambiguous.mdk`).

The posed goals are then swept again, since the commit can leave one of them a single
candidate. With `impl Cv a a` and `impl Conv k a b requires Cv a b`, the goal
`Conv Int (Bool, Int) (?j, Int)` selects the second instance whatever `?j` is, and its
prerequisite `Cv (Bool, Int) (?j, Int)` has the one instance, which is the one type the
program can have: `?j = Bool` (`test/dict_fixtures/determine-through-prerequisite.mdk`).
A goal or a prerequisite with an open row or authority selects by its types alone, here and
where the least of several instances is sought: the instance gives the index its term
(EFFECTS-SEMANTICS §6.9; `test/dict_fixtures/determine-prerequisite-open-authority.mdk`,
`test/dict_fixtures/determine-prerequisite-open-authority-rejected.mdk`).

Clause 1 is what makes the commit forced: any typing of the program answers `ρ`, and,
with clause 5, only `I` can. Counting as a posed goal's candidates are counted would not be: under
`impl Eq2 Bool` and `impl Eq2 (MyList a) requires Eq2 a`, the prerequisite `Eq2 ?n` of
`eq2 (Cons 1 Nil) …` has two instances, the closed `Num Bool` refutes the first, and
the second would be left alone though no instance answers its own open `Num (MyList ?m)`.
`Eq2 ?n` is not committed; `?n` defaults to `Int`, and the closed `Eq2 Int` has no
instance (`test/dict_fixtures/determine-prerequisite-not-committed.mdk`). Clauses 3 and 4
accept and refuse the same programs as clauses 1 and 2 alone, since a commit they
withhold has no typing; the goals are then reported at the types the program wrote
(`test/dict_fixtures/determine-prerequisite-sibling-without-instance.mdk`).

A goal over an unowned variable that no scheme quantifies, an argument of a member that
does not generalize, is determined by the same rule once every group of its module has
closed (§6.2 T4), beside the module's other goals on such variables:
`e = double >> conv` against the one instance `impl Conv Float String` is
`e : Float -> String` (`settleLiveGoals`;
`test/dict_fixtures/quiescence-determines-argument-variable.mdk`,
`test/dict_fixtures/quiescence-argument-variable-two-instances.mdk`). A variable no instance
determines there and a `Num` goal constrains is defaulted before an open goal is refused (§6.3
D1; `test/dict_fixtures/quiescence-argument-variable-defaults.mdk`).

The commit is a function of `IE`, `π` and the goals that share `π`'s variables:
with one candidate no order of solving can produce a different answer, because
every other instance of `C` either fails to unify with `π` or reaches it only
through a peeled qualifier. `Index Bytes Int ?v` against the one instance `Index Bytes Int U8` fixes
`?v = U8`, so `b[i] == 13` compares two `U8`s
(`test/dict_fixtures/determine-bytes-index-literal-compare.mdk`); the only
`Ix Float Char` makes the literal in `ix 5 'z'` a `Float`
(`test/dict_fixtures/determine-unique-instance-sets-literal-type.mdk`). Joint
consistency is what keeps `useIx 5` at `Ix a Bool =>`, with instances
`Ix Int Char` and `Ix Bool Bool`, from committing `?a = Bool` against the
literal's `Num ?a`; the variable then defaults and the closed goal is rejected
as `No impl of Ix for Int Bool`
(`test/dict_fixtures/s-nary-truncated-goal-joint-rejects/main.mdk`).

**Reject.** A goal that generalization abstracts belongs to the caller: when
every free variable of it is quantified by a member's scheme (a variable of the
member's type, or one §4.1 G5 joins to it), the goal enters that scheme and each
caller discharges it at its own type. `mk () = conv (Wrap 1)` with no instance of
`Conv` publishes `mk : Conv (Wrap Int) a => Unit -> a`, and an importer that
never calls `mk` owes nothing for it
(`test/dict_fixtures/determine-scheme-variable-exempt.mdk`,
`test/dict_fixtures/determine-scheme-variable-library/main.mdk`). After
defaulting, a goal that is still open, that no instance head unifies with, whose
variables the group all owns, and that generalization does not abstract has no
type that can satisfy it, because a variable no member's scheme quantifies has no
later boundary. It is rejected at its site with `T-NO-IMPL`, the vector's variables
rendered `_` (`No impl of Ix for _ Bool`), unless a given answers it or a
primary mismatch already explained one of its variables
(`test/dict_fixtures/determine-no-unifying-instance-rejected.mdk`). The check
runs once the group's schemes are registered, and at a method body after its
last determination. Before defaulting the same goal may still close, and a
closed goal is reported by the obligation gate under its own types. The same
verdict is given at every arity, to the whole goal, and once more when the
module's obligations are checked, for a goal no boundary's window held.
Such a goal that a call to a constrained binding posed and that two or more
candidates unify with has no type to choose its evidence by and is rejected at
the call with `T-AMBIGUOUS-INSTANCE`
(`test/dict_fixtures/determine-vector-ambiguous-two-instances.mdk`,
`test/dict_fixtures/undetermined-arrow-beside-headless-ambiguous.mdk`,
`test/dict_fixtures/undetermined-constrained-head-counts.mdk`), unless one of
them matches the goal as it stands and is ⊑ every other: min⊑ selects it, and no
binding of the goal's variables can make another instance more specific
(`test/dict_fixtures/undetermined-comparable-overlap-min.mdk`). The instance a verdict
reaches is the evidence of the goal, and is held to the goal's rows and authorities,
whether a call, a method's own occurrence or a prerequisite posed it
(`test/dict_fixtures/undetermined-overlap-min-evidence.mdk`,
`test/dict_fixtures/undetermined-overlap-no-min-method.mdk`,
`test/effect_param_fixtures/verdict_settled_goal_reject.mdk`). The candidates
counted are those joint consistency keeps; when a sibling refutes every one, the
goals have no type that satisfies them together, and the goal is counted by its
candidates alone (`verdictCandidates`). `c (Box s)`, with `S` answered only at
`Bool` and `String` and `C` at `Int` and `Box a` (requiring `C a`), is
`T-AMBIGUOUS-INSTANCE` for `S ?s`, whose two candidates the prerequisite `C ?s`
both refutes (`test/dict_fixtures/determine-prerequisite-refutes-every-candidate.mdk`).
The call poses
its goal whether or not the callee's body reads the dictionary: a declared
constraint whose variable the callee's type does not mention is instantiated at
a fresh variable (`test/dict_fixtures/undetermined-dict-unused-ambiguous.mdk`,
`test/dict_fixtures/undetermined-dict-unused-no-impl.mdk`). So is such
a goal that a group's own call poses on a variable the calling member's type lacks
(`test/dict_fixtures/d3-group-variable-missing-ambiguous.mdk`), and
a goal on a variable that defaulting withheld (§6.3 D3 clause 3) and no scheme
quantifies, wherever it was posed: the boundary owns the variable and nothing after
it can choose
(`test/dict_fixtures/default-guard-withheld-ambiguous-method-body.mdk`). Its
candidates are counted with the boundary's rigid variables held rigid, so a rigid
variable in it does not exempt it: an instantiation of a rigid variable can only
add candidates. The verdict is the same however the goal was posed: by a call to a
constrained binding, by an interface method's own occurrence, or as a `requires`
prerequisite of a selected instance (§6.2 "T4 implemented").

---

## 4. Elaboration: typing-with-translation

The judgment

```
P | Γ ⊢ e ⇝ e' : τ
```

elaborates source term `e` to core term `e'`. `Γ` binds variables to schemes;
`P` is the ambient constraint context (with evidence variables). The rules of
interest are those that *introduce* or *consume* dictionaries; ordinary
Hindley–Milner rules carry the translation through unchanged.

```
            x : ∀ā. Q ⇒ τ  ∈ Γ        S = [τ̄/ā]  (instantiation)
            for each πᵢ ∈ S(Q):   P ⊢ πᵢ ⇝ eᵢ
(var)    ────────────────────────────────────────────────
            P | Γ ⊢ x ⇝ x e₁ … eₙ : S(τ)


            P' = the predicates deferred to this binding (its principal context)
            (P, P') | Γ ⊢ e ⇝ e' : τ
(gen)    ───────────────────────────────────────────────────────────────
            P | Γ ⊢ (let x = e) ⇝ (let x = Λā. λ(d₁:π₁)…(dₘ:πₘ). e') : …
                where {π₁..πₘ} = P',  ā = generalizable vars


            P' = predicates deferred to the (mutually) recursive group
            d̄ = (d₁:π₁)…(dₘ:πₘ) fresh for P'
            (P, P') | Γ, x : ∀ā. P' ⇒ τ ⊢ e ⇝ e' : τ
            -- every recursive occurrence of x in e' is elaborated by (var) to
            -- (x d₁ … dₘ): the SAME dict params, NOT a fresh entailment
(gen-rec)──────────────────────────────────────────────────────────────────
            P | Γ ⊢ (let rec x = e) ⇝ (let rec x = Λā. λ d̄. e')


            x :: ∀ā. Q_sig ⇒ τ   (ascribed signature)
            P'ᵢ = the predicates the body infers on ā
            Q_sig ⊩ P'ᵢ          (entailment under `requires`-closure, §3)
            (P, Q_sig) | Γ ⊢ e ⇝ e' : τ
(gen-sig)───────────────────────────────────────────────────────────────────
            P | Γ ⊢ (let x : Q_sig ⇒ τ = e) ⇝ (let x = Λā. λ d̄_sig. e')
                where d̄_sig = (d₁:π₁)…(dₖ:πₖ),  {π₁..πₖ} = Q_sig
```

Reading.

- **`var`** is the **point of evidence application**. A use of a constrained
  binding instantiates its scheme, and *each residual predicate is discharged
  by entailment (§3)* and applied as an extra leading argument. The evidence is
  determined entirely by the instantiation `S` and the ambient `P` at the use
  site — statically, before evaluation.
- **`gen`** is the **point of evidence abstraction**. When a binding is
  generalized over a constraint set `P'`, the elaborated term abstracts a
  dictionary parameter for each predicate. Inside the body those parameters
  populate `P` and are consumed by `assum`. This is the dual of `var`: producers
  abstract, consumers apply, and the two must agree on **order and arity** of
  the dictionary parameters (§8 makes this a per-binding, identity-keyed fact —
  the source of the cross-module collision when arity is keyed by bare name).

- **`gen-rec`** is `gen` for a (mutually) recursive group, and it is the rule the
  recurring mutual-recursion dictionary bugs (#44) turn on. The recursive
  occurrences of `x` inside its own body must be applied to the **same** dict
  params `x` abstracts — `var` resolves them to the in-scope `d₁…dₘ`, **not** a
  fresh entailment. Re-resolving instead rebuilds a divergent or duplicated
  dictionary at each recursive step (non-termination, or evidence that disagrees
  with the caller's). A mutually-recursive group shares **one** `λ d̄.` prefix
  over the whole group. A member with an ascribed signature is `gen-sig`'s, so its
  prefix is its own `Q_sig`: where it calls an unsigned member, that member's
  inferred predicates are goals `Q_sig` must entail, and a predicate it does not
  entail is `T-MISSING-CONSTRAINT`
  (`test/run_check_agreement_fixtures/reject_group_call_undeclared.mdk`,
  `test/run_check_agreement_fixtures/accept_group_call_declared.mdk`).

- **`gen-sig`** is `gen` for a binding carrying an **ascribed signature** (#619).
  The distinction from `gen` is which set becomes the binding's principal context.
  `gen` reads it off the body (`P'` = the inferred deferred predicates); `gen-sig`
  takes it **from the signature**: `Q_sig` — not the inferred `P'ᵢ` — is the
  principal context, so the abstracted dictionaries `d̄_sig`, the displayed scheme,
  and every caller's discharged predicates (`var`) all come from `Q_sig`. A
  signature is a **contract the body must satisfy, not a floor it can raise** (the
  standard qualified-types reading — Jones; Hall–Peyton-Jones–Wadler). The body's
  inferred `P'ᵢ` is therefore **checked, not merged**: the side condition
  `Q_sig ⊩ P'ᵢ` demands every inferred predicate be entailed by the ascribed
  context, closed under `requires` (§3). If it fails — the body genuinely needs a
  predicate `Q_sig` does not license — the program is **rejected**
  (`T-MISSING-CONSTRAINT`), never silently widened to `Q_sig ∪ P'ᵢ`. Two
  consequences fall out, and both are the point of the rule:
    - a declared predicate the body never dispatches on is **still abstracted** —
      it is part of the contract (`sz2 : Sz a ⇒ a → Int` whose body ignores `Sz`
      still has `Sz a` in its scheme and every caller discharges it);
    - so is one over no type variable, or over a row variable alone
      (`N (List Bool) ⇒ …`, `Run (Unit -> <e> Int) ⇒ …`): it is a given of the body,
      which answers its goals there before any instance (§3 `assum`), and a goal of
      every use, at that use's row. A method's own context is read the same way
      (`test/dict_fixtures/context-row-only.mdk`,
      `test/dict_fixtures/context-closed-given.mdk`). A binding that is evaluated once
      has no use to supply it: a context on a body that is not a value (§4.1 G2), or
      on `main`, is refused
      (`test/dict_fixtures/context-closed-expansive-rejected.mdk`,
      `test/dict_fixtures/context-main-rejected.mdk`);
    - a predicate the body infers that `Q_sig` **already entails via a superclass**
      is **dropped, not displayed** (`when : Thenable m ⇒ …` whose body's `pure`
      infers `Applicative m` has scheme context exactly `Thenable m`, since
      `Thenable requires Applicative`). Merging it in — the pre-#619 behaviour —
      was sound but produced a redundant `(Applicative m, Thenable m) ⇒` display
      and propagated a superclass-redundant predicate to every caller.
  The side condition is judged on the goal's final type. A goal over a declared
  variable can also mention a variable that is open when the binding closes, such
  as the element type of a top-level `Ref None`; it is judged again once nothing
  is left to bind that variable, at the end of the module or, for a variable the
  importing modules can still ground, of the graph. What is still open there is
  chosen by no one: such a goal is undetermined (§6.2 T4), and the hole it leaves in
  the evidence is the reject. A method's context and an expression annotation are
  judged the same way, an annotation's goals once improvement (§3) has run on them.
  An annotation abstracts over no dictionary: a context it writes says which goals
  over its own variables the expression may pose, and they stay the enclosing
  boundary's to discharge
  (`test/run_check_agreement_fixtures/reject_open_goal_undeclared.mdk`,
  `test/run_check_agreement_fixtures/accept_open_goal_declared.mdk`,
  `test/run_check_agreement_fixtures/reject_open_goal_annotation.mdk`,
  `test/run_check_agreement_fixtures/reject_improved_goal_annotation.mdk`,
  `test/run_check_agreement_fixtures/accept_annotation_written_context.mdk`,
  `test/run_check_agreement_fixtures/reject_annotation_context_too_small.mdk`).
  When `Q_sig` is empty the rule degenerates to the ordinary monomorphic-signature
  case, and `gen-sig` still fires (a signed binding with no `⇒` has principal
  context `∅`, so a body that infers **any** predicate on `ā` is rejected — the
  usual `Could not deduce … add '… ⇒'` error).

The arity and order of `(d₁:π₁)…(dₘ:πₘ)` are part of the binding's elaborated
type and **travel with the binding's identity**, not its surface name.

### 4.1 `gen` at a local binder

`gen`, `gen-rec` and `gen-sig` are stated over `let`, and are therefore rules about
**every** binder that generalizes: a top-level binding, an `impl` method, a class
default, **and a `let`/`where` binding inside a body**. Nothing above distinguishes
them. This subsection says so normatively, because the distinction has repeatedly
been *read into* the rules by implementations, and reading it in is the structural
cause of an entire defect family (#866 / #1040 / #1043 / #1045 / #1052; the remedy is
tracked as #1082, gated on this clause).

- **G1 — Uniform abstraction.** A local binding generalized over a predicate set `P'`
  abstracts one dictionary parameter per predicate, exactly as `gen` states, and each
  of its use sites applies them by `var`. `gen-rec` likewise governs a *recursive*
  local: its recursive occurrences reuse the group's `d̄`, never a fresh entailment.
  A local binding's dictionary arity and order are part of **its** elaborated type
  and are keyed by **that binder's identity** — the local reading of §8 I1. Two
  `where` helpers spelled `g` in two different bodies have independent dictionary
  arities; a table keyed by the bare name `g` conflates them, with exactly the
  under-/over-application I1 describes.

- **G2 — The value-restriction gate, with the value set defined HERE.** A local
  binding **may abstract dictionaries only where it generalizes at all**, and it
  generalizes only where the value restriction licenses it: the bound expression must
  be a **syntactic value**. A non-value local is monomorphic, has no quantified
  variable for a predicate to range over, and therefore abstracts nothing. Dictionary
  abstraction is not a *second* gate stacked on generalization — it is a consequence
  of it. No local that fails the value restriction may acquire a `λd̄.` prefix.

  **Definition (syntactic value).** `v` is a syntactic value iff it is a literal, a
  variable, a lambda, or a **construction whose every component is a syntactic
  value** — a tuple, a list literal, a record construction, or an application of a
  data constructor, in each case with **all** parts syntactic values — modulo
  location/origin wrappers and type ascriptions, which are transparent. A constructor
  that allocates a **mutable cell** is not admitted at any position. Everything else
  is *expansive*. A variable or a numeric literal that takes a dictionary is a value
  only on the further condition below.

  **References that take evidence.** A method, a constrained name and a numeric literal
  elaborate to an application of a dictionary (`fresh` to the method `fresh` of an
  instance, `mk` to `mk d̄`, `5` to `fromInt 5`), and that application is what the
  binding evaluates. One is a syntactic value iff

  - (a) the binding abstracts a dictionary: a predicate survives in its scheme (written,
    for a signed binding; inferred, for another), so the binding is `λd̄. e` and each use
    evaluates `e` again; or
  - (b) every dictionary is an instance's, and what the reference denotes there is a
    value: the selected instance's method body, or the interface default it inherits, has
    a parameter or is itself a syntactic value; a constrained name has a parameter or a
    right-hand side that is a syntactic value; a numeric literal is read at a type with
    no variable in it, as every builtin numeric type is.

  A reference at a type with no variable left to quantify needs neither: there is
  nothing to share at two types. So `callMin : Ord a => a -> a -> a; callMin = min` is a
  value by (a), `mapList : (a -> b) -> List a -> List b; mapList = map` by (b), and
  `cell : Ref (Option a); cell = fresh` is expansive where the instance says
  `fresh = Ref None`: `fresh` runs once and every use of `cell` would share the cell.
  A goal over variables the signature declares is answered by no instance, so
  `g : a; g = empty` is not a question for (b): its constraint is missing, and that is
  the error.

  Neither admits a right-hand side that performs. A method or a name declared with a
  forcing row (`made : <Stdout> a`) performs when it is evaluated. A local under (a) is
  evaluated at each use, and its row is charged once, where the local stands: generalized,
  it would perform inside whatever function uses it, at a type that says the function
  performs nothing. So a local whose right-hand side recorded a row for the body around
  it is not a value, whatever its form (`localIsValue`): it keeps one type, takes no
  dictionary and performs where it stands. A lambda's body records nothing where the
  lambda stands, so a function stays a value.

  A definition read under (b) is read as it is declared, not inferred again, so three
  questions are answered without its types. A method in it is not a value. A numeric
  literal in it is a value iff no `Num` instance in the import closure is of a type with
  a parameter. A name declared with a signature that writes no context is a value,
  whatever its body: it takes no dictionary, and its own check decided what it may
  quantify. Each answer may refuse a value; none admits an expansive expression.

  The condition needs the instance each reference selected, so it is asked when the
  binding's scope closes, after its goals are improved, determined and defaulted
  (`valueObstacle`, `compiler/types/tc_groups.mdk`). What is asked earlier — the mark
  pass, which chooses the binders that can carry dictionary parameters
  (`localAbsCandidate`), and `isNonexpansive` — takes every reference for a value, and so
  never refuses what this condition admits. A binder marked and then not generalized
  abstracts nothing.

  🚨 **This definition is given in full, rather than by naming the implementation's
  predicate, and that is deliberate.** An earlier revision of this clause defined the
  set as *"whatever `isNonexpansive` accepts"*. That is the #1093 shape — a rule
  stated in terms of an existing relation silently inherits that relation's bugs —
  and it has now inherited **two**, one after the other:

  - **#1139 (CLOSED, fixed 2026-07-31).** The constructor-application arm tested only
    the **final** argument of the spine, so a mutable cell in any non-final position
    was admitted. The arm now walks the whole spine (`isCtorAppSpine`,
    `compiler/types/tc_occurrence.mdk` — `grep -n 'isCtorAppSpine :' compiler/types/tc_occurrence.mdk`),
    testing every argument met on the way to the head, so **"all parts" is now the
    words that arm has**.
  - **#1150 (CLOSED, fixed 2026-08-26) — was strictly wider than #1139.** The *head*
    test **was** a first-character heuristic, not a constructor lookup:
    `isCtorAppSpine (EVar name) = name /= "Ref" && ctorHeadIsUpper
    name`. A module alias is **required** to be uppercase (`aliasNameFor`,
    `compiler/frontend/parser.mdk`) and an alias-qualified value desugars to a flat
    `EVar` carrying the dotted name (`rewriteAliasQual`, `compiler/frontend/desugar.mdk`,
    via `qualifiedLocal`, `compiler/frontend/ast.mdk`), so `ctorHeadIsUpper "H.new"`
    reads `'H'` and returns `True`: **every alias-qualified application in the language
    is classified as a constructor application**. Classification is not the whole test
    — `isCtorAppSpine (EApp f x) = isCtorAppSpine f && isNonexpansive x` still rejects
    the spine when any argument is expansive, so `H.f (g 1)` is classified but **not**
    generalized. That does not save the repro, whose argument is a value:
    `let m = H.new ()` over `stdlib/hash_map.mdk` is a polymorphic mutable table —
    `check` exit 0, `run` `E-NOT-A-FUNCTION`, built binary **SEGFAULT** (exit 139).
    #1139 needed a hand-written `data` type with a `Ref` field; this needs one stdlib
    import, and the only safe **alias** spelling (a lowercase one) is a parse error —
    a selective import (`import hash_map.{new}` + `let m = new ()`) is the sole safe
    form, its head `EVar "new"` failing `ctorHeadShaped` and staying expansive.

    **The fix** (slice `S-ctor-head-identity`) replaced the spelling test with an actual
    lookup — `isDeclaredCtorHead env name = name /= "Ref" && ctorHeadShaped name &&
    isSome (lookupCtor env name)`, with `TcEnv` threaded through `isNonexpansive`,
    `isCtorAppSpine`, `clausesAreValue`/`clauseIsValue`, `memberClauseIsValue` and
    `sccSchemes`. `ctorHeadShaped` remains only as a fast path in front of the lookup,
    where it can narrow but never widen. The repro is now rejected identically by
    `check`, `run` and `build`.

  So the constructor arm now has a trustworthy notion of *what a constructor is*: it
  asks `TcEnv`'s ctor map, whose only two writers (`addCtor`, reached solely from
  `DData`/`DNewtype` registration, and the hand-seeded prelude `True`/`False`) are
  constructor-only. The three sibling arms (`ETuple`, `EListLit`, `ERecordCreate`) fold
  with `allList isNonexpansive` and always did.

  - **#2554 and #2556 (fixed 2026-09-02) — two EXEMPTIONS, not two holes in the
    set.** The predicate's arms matched this definition, but `sccSchemes` consulted
    it only *conditionally*: a member of a multi-member binding group was generalized
    unconditionally ("a mutually-recursive group is always a function group" — false
    for a zero-argument member such as `cell = Ref (helper 0)` whose sibling merely
    closes over it), and a **signed** binding whose *post-unification type* was an
    arrow was generalized regardless of its RHS (`weird : a -> a; weird = mk ()`,
    where `mk ()` allocates one cell and returns a closure over it). Both are the
    #1093 shape one level up — a rule stated in terms of something other than the
    bound expression's syntax — and both produced a polymorphic mutable cell:
    `check` exit 0, the native binary printing a garbage integer (#2554) or
    segfaulting (#2556). The fix deletes both exemptions: the decision is per
    binding, on the clauses' syntax alone, on every group shape and whether or not a
    signature is present. Consequence for authors: a point-free signed binding whose
    RHS is an application is expansive — write `maximum xs = fold step None xs`, not
    `maximum = fold step None` (`stdlib/core.mdk` and `stdlib/toml.mdk` were
    changed accordingly). Pinned by `test/typecheck_error_fixtures/
    value_restriction_scc.mdk` and `value_restriction_sig_pointfree.mdk`.

    Two consequences, both ruled 2026-09-02 (spec as written): a declared
    polymorphic signature over an expansive body is now a **definition-site error**
    (`T-SIG-OVER-EXPANSIVE`, `HM-CORE-SEMANTICS.md` §1 clause 4) rather than the
    #830 silent narrowing — this retires the "point-free constrained CAF" of Phase 89
    (`sumOf : (Foldable t, Num a) => t a -> a; sumOf = fold (+) 0`), whose dictionary
    prefix over a non-value is exactly what this clause forbids; and a variable is
    judged alike whether or not it has been marked (`EMethodAt`/`EDictAt`/
    `EMethodRef`), so `callMin = min`, which keeps its constraint, is a value under
    every verb.

  ⚠️ **This paragraph does NOT assert that the implementation's predicate is now
  exactly this clause's set, and G3 below is NOT thereby discharged.** #1139, #1150,
  #2554 and #2556 were closed one hole at a time; establishing set equality is a
  separate argument this document has not made, and its 🚨 has been wrong about "the
  hole that is live" three times. What has changed is that no hole in the predicate
  is currently known, and that the predicate is now consulted **unconditionally**.

- **G3 — Evaluation-timing neutrality, and exactly what it is contingent on.**
  Wrapping a bound expression `e` as `λd̄. e` moves `e`'s evaluation from binding time
  to each use. **For the value set G2 defines, that is unobservable**, and the
  argument is what makes G2 the *right* gate rather than a convenient one: every such
  value's evaluation performs no effect, cannot diverge or panic, and allocates
  nothing whose identity a program can observe — mutable-cell constructors are
  excluded from the value set at every position **precisely so that generalizing them
  stays sound**, which is the same exclusion this argument needs. Re-evaluating such
  a value per use can therefore change *allocation cost* and nothing else. Anything
  that could raise, diverge, or perform on evaluation is expansive, is not
  generalized, and is never wrapped.

  A reference that takes evidence meets the argument only as far as the instance it is
  read at does, and G2 (a) admits it whatever that instance is: `n` elaborates to
  `fromInt n`, and `fresh` to an instance's body. Two differences follow for a literal,
  both only for a binding that abstracts a dictionary, such as
  `p = (300, x => x + 1)`. A literal its type cannot hold (`300` at `U8`) panics when
  `p` is used, not when it is bound. And no prelude or stdlib `fromInt` allocates a
  cell, but a user impl whose `fromInt` does returns a fresh cell at each use of `p`. A
  nullary method differs in the same way. Neither shares a cell between two types.

  🚨 **This is a valid argument about G2's set, NOT a discharged theorem about the
  tree, and the difference is load-bearing because this clause is F-1's (#1082)
  gate.** The implementation's value predicate has **not been shown equal** to G2's
  set. It was demonstrably *unequal* until 2026-08-26: by the 🚨 above it classified
  *every alias-qualified application* as a constructor application, so
  `let m = H.new ()` over `stdlib/hash_map.mdk` generalized into a polymorphic mutable
  table (#1150 — `check` clean, `run` `E-NOT-A-FUNCTION`, native SEGFAULT), and
  wrapping *that* binding in `λd̄.` would additionally have re-allocated the cell per
  use, so neutrality did not hold for it either. #1150 is now fixed and **no hole in
  the predicate is currently known** — but that is the absence of a known
  counterexample, not the equality proof this clause needs, and the 🚨 above has twice
  had to be rewritten around a hole nobody had found yet. **An implementation may not
  cite G3 until its value predicate is shown to be G2's set:** either that argument is
  made, or the dict-abstraction of locals is restricted to a set independently shown
  to satisfy G2. Landing F-1 on an unproven predicate risks giving any surviving
  unsoundness a second, calling-convention-shaped channel. **F-1 landed under
  #1082 on exactly that unproven-predicate basis** (owner ruling, 2026-09-26: a
  3-engine eval/native/wasm green spike over the current value predicate, not an
  equality proof) — this paragraph's risk is therefore live, not hypothetical.

  ⚠️ **Why the argument has to be made at a local binder at all** — the top-level case
  looks like it never needed it, and the reason is *not* established. A top-level
  binding is gated by the same value predicate (`valueObstacle`,
  `compiler/types/tc_groups.mdk`), and once
  it is dict-abstracted its body is likewise re-entered per use, so "evaluated at most
  once per program" is a claim about **CAF memoization of a nullary top-level
  binding** — which this document has **not verified** and does not assert. Treat the
  top-level/local asymmetry as unestablished. What does not depend on it: a proposal
  to "generalize locals a little more eagerly than the value restriction allows" is
  not an ergonomic loosening of G2, it is a proposal to move evaluation, and it owes
  this argument again from scratch.

- **G4 — Predicate deferral across nested binders.** Let a local binding `b` sit
  inside an enclosing binder `E`. Partition the predicates `b`'s body infers by the
  variables they mention:
  - every variable is generalizable at `b` ⇒ the predicate is **`b`'s own**: `gen`
    abstracts it on `b`, and each use site of `b` discharges it by §3 in `E`'s scope;
  - some variable is free in `E`'s environment (it belongs to `E`, or to a binder
    outside `E`) ⇒ the predicate is **deferred outward**, unchanged, to the nearest
    enclosing binder that generalizes that variable; `b` abstracts nothing for it;
  - some variable is **rigid** (bound by `E`'s ascribed signature) ⇒ the predicate is
    discharged **in place** by `assum` against `E`'s own dictionary parameter (§3
    precedence), and abstracted nowhere.

  A predicate mixing the first two kinds is **`b`'s own** — abstracted on `b` — and
  its discharge at each use site is an ordinary §3 goal in `E`'s scope. That goal may
  succeed by `assum` (when it matches structurally: §3's matching is on rigid
  variables, never unification), succeed by `inst`, or **fail**, in which case the
  **use site** is rejected.

  🚨 **It is never discharged by monomorphising `b`, and that prohibition is
  normative.** The tempting shortcut for a local an implementation cannot yet
  dict-abstract is to decline generalization and let unification sort it out. That is
  unsound the moment two use sites instantiate the predicate's variable at two
  *distinct* types: monomorphising `b` unifies them, and when those are `E`'s own
  rigid signature variables it merges two variables the signature declared distinct —
  silently collapsing `E`'s dictionary parameters so one use runs on the other's
  evidence. #1052 is exactly that program (`useTwo : (Sized a, Sized b) => …` sharing
  one `where` helper: printed `2` where this clause says `3`, on both engines, exit
  0, no diagnostic). Under G4 the helper abstracts `Sized c` and the two uses
  discharge by `assum` against `E`'s two distinct dictionary parameters, which is the
  specified answer. **An implementation that cannot yet abstract locals must REJECT
  the multi-type use with a located diagnostic; declining to generalize is not an
  admissible approximation of this clause, it is a different and unsound rule.**

- **G5 — A variable no type mentions, joined to one that is.** A goal can have a
  variable of the binder's own that no member's type mentions: an interface
  parameter the method's type omits, `K a ?b` for `k : a -> String` under
  `interface K a b`, or the type of an intermediate value, `C a ?m` and `K ?m ?b`
  for `k (c x)`. After improvement, defaulting and determination, let `S` be the
  variables **every** member's scheme quantifies, and join two goals when both
  mention one open variable that no member's type mentions. The open variables of a
  set of joined goals are quantified by every member's scheme when some goal of the
  set mentions a variable of `S`, and each goal of the set enters the scheme's
  context. Each use then poses the set at variables of its own, and its choice of
  `S` is what determines them: `top x = k x` is `top : K a b => a -> String`, and
  `top (Box 1)` and `top (Box "s")` run the instances `k (Box 1)` and `k (Box "s")`
  would (`test/dict_fixtures/g5-omitted-param-top-level.mdk`,
  `test/dict_fixtures/g5-intermediate-type.mdk`). A use that leaves such a variable
  undetermined is ambiguous at the use
  (`test/dict_fixtures/g5-omitted-param-use-ambiguous.mdk`).

  A goal over the members' own variables alone can mention one that only some
  members' types do: in `ev n ks j = … tag ks j … od (n - 1) j` with
  `od n j = ev n [] j`, the goal `Tag ?k a` is on `ks`'s element type, which `od`'s
  type lacks. A member whose type mentions some variable of such a goal carries the
  goal, so its scheme quantifies the goal's other variables too, and those of the
  goals they join in turn: `od : (Num n, Tag k a) => n -> a -> String`. Each use of
  `od` poses the goal at a variable of its own
  (`test/dict_fixtures/g5-partner-variable-two-uses.mdk`), and one that leaves it to
  two instances is ambiguous at the use
  (`test/dict_fixtures/g5-partner-variable-use-ambiguous.mdk`). A variable of an
  enclosing binder is a constant here: it neither joins two members nor keeps a goal
  from joining them.

  A local group is held to the same rule. Its variable stays the members' where every
  member's type is joined to it by such goals, and none of the goals so joined mentions a
  variable of the group's own that is in no member's type; it is the enclosing boundary's
  otherwise (§6.3 D3)
  (`test/dict_fixtures/g5-partner-variable-local-group.mdk`,
  `test/dict_fixtures/g5-partner-variable-local-ambiguous.mdk`).

  A goal enters the context with all its positions. Its projection onto the first
  one (`J b` for `J b Bool c`), which the boundary poses to judge the receiver on its
  own, is no goal of the context: a use would need a dictionary for it that several
  instances can supply, or whose superinterfaces cannot be read
  (`test/dict_fixtures/g5-intermediate-type-whole-goal.mdk`).

  The rule is one for a top-level group, a local binding and a group of mutually
  recursive locals (`test/dict_fixtures/g5-omitted-param-recursive-group.mdk`).
  It does not reach:
  - a set no goal of which mentions a variable of `S`: no use could determine it, so
    it is ambiguous at the group's boundary
    (`test/dict_fixtures/g5-unjoined-variable-ambiguous.mdk`);
  - a set one of whose goals mentions a variable that only some members' types
    mention: the group shares one `λd̄.` prefix, and the other members' callers have
    nothing to supply at it (§6.3 D3 clause 2);
  - a variable that defaulted (§6.3 D3), which is no longer open. One D3 clause 3
    withholds is open, and is quantified as any other: `h b = debug (get b 0 + 1)`
    is `h : (Debug v, Get k Int v, Num v) => k -> String`
    (`test/dict_fixtures/g5-withheld-variable.mdk`);
  - a signed binding, whose context is the one it declares. A goal at an omitted
    parameter is not answered by a declared `K a b =>`
    ([#4121](https://github.com/MedakaLang/medaka/issues/4121)).

  Two such sets that differ only in their open variables are one set in the context:
  nothing outside a set mentions its open variables, so every use answers both
  alike, and one dictionary serves both. `f1 x = f0 x ++ f0 x` abstracts `K` once,
  not once for each call of `f0`
  (`test/dict_fixtures/g5-alike-goals-one-dictionary.mdk`). A row or an authority that is the
  goals' alone counts as such a variable (`EFFECTS-SEMANTICS.md` §6.9, "Goals that are one").

**Implementation note (`registerLocalScheme`, `compiler/types/tc_local_binding.mdk`).**
Local-scheme obligations are registered everywhere a local generalizes, not only
inside IMPL/DEFAULT bodies (#827/#838 I2). An earlier rigidity-body gate scoped
registration to the W3 channel because registering universally re-routed constraints
through the ambiguity machinery — an `Ord`-constrained `where`-helper's use tripped
`Ambiguous instance` instead of deferring, and a top-level `where` helper's orphaned
constraint (`f x = go x where go n = n + 1` typing `f : a -> a`, `f "abc"` panicking
at run) was the resulting S0. I2's uniform deferral (`undeterminedGoalExempt`,
`deferrableVarIds`) now defers a generalizable var into the enclosing scheme
instead of rejecting, so the gate is safe to leave open.

### 4.2 Obligation deferral: which predicates defer, and where a deferred one is discharged

§4's rules say *what* evidence a term needs. They do not say *when* an implementation
is allowed to postpone constructing it. An implementation records predicates on several
internal channels, and each of those channels had, until this clause, its own deferral
disposition — set by whichever defect was being fixed at the time. This subsection is
the one policy those channels must conform to.

⚠️ **These rules are `OD1`–`OD6`, not `D1`–`D6`. §6.3 already owns `D1`–`D4`** (defaulting
placement, substitution, taint, level discipline) and its own prose cites *"D1's
ordering"* bare. Two rule sets under one label in one document is a citation that
silently resolves to the wrong rule, so this set carries the `OD` (obligation-deferral)
prefix. Cite `OD`n and `§6.3 D`n; never a bare `D`n in this document.

**OD1–OD5 are consequences of §4 and §3.** **OD6 is not derived: it is stated here as
primitive.** An earlier draft justified it from "the single-front-end fact in §7" — but
§7 is the single-*evaluator* law and §7.1 is driver unimodality, and **neither says that
`check`, `run` and `build` must accept the same programs**. That was a new axiom
presented as a corollary, borrowing authority it did not have. The honest status is that
OD6 is an independent commitment of this specification, which the implementation's shared
front end makes *achievable* but does not by itself make *true*.

**Vocabulary.** A predicate `π` is **ground at a point** iff every argument of `π` has
a **constructed head** there: a type constructor or the function arrow.
An arrow is a constructed head like any other: arrow-headed instances exist (#1617), so
`Debug (Int -> Int)` is ground and is decided by `inst`, which may select an
`impl Debug (Int -> b)` and then owes that instance's `requires`. **Discharge** of `π`
is the §3 entailment decision — `assum`, `inst`, or reject. A **deferral** postpones
discharge past the point at which `π` was recorded.

⚠️ **"Ground" is a property of the heads, and the arrow is the head an implementation is
most likely to leave out.** The first implementation of OD1 (#1114) failed review on
`Debug (Int -> Int)`: its groundness test counted only named type constructors, so the
arrow goal, which the gate decided, was dropped by the filter. An implementation that
reads "constructed head" as "head with a declared name" drops exactly that population.

---

**OD1 — a predicate whose verdict is DECIDABLE where it is recorded is discharged
there.** If entailment can reach a verdict on `π` — accept or reject — at the end of the
inference of the binding, method body, or module that recorded it, that inference MUST
discharge it. No window, rollback, deduplication, or channel filter may discard it.

`π` is decidable at a point iff its verdict is **stable** there, i.e. no later
substitution can change it. Two populations qualify, and an implementation owes both:

- **ground** — every argument has a constructed head (a type constructor or an arrow).
  Grounding is monotone, so the verdict cannot move.
- **structurally refutable** — a stable argument head at which no instance of the
  interface heads, and no headless instance exists, so `inst` has no candidate now and
  none at any instantiation of the remaining arguments (#1578, `Conv (Wrap t) u` against
  a program whose only instance is `Conv Int Bool`). A goal that a member's scheme
  abstracts is not one: it is posed again at each use, where an importer's instances
  count too (§3 "Reject").

The arrow is not a case of the second population: it is a constructed head, in the first,
and an arrow-headed instance can match it. A vector that mixes a constructed head (an
arrow, or `Box Bool`) with a variable is decided where that variable is fixed, by the same
rule whatever the constructed head is. At a generalizing binder the variable can still
bind, so the vector is not decidable there and defers to its use (OD2). In an impl body
a variable of the instance head is rigid (§3 W3-inst), so the vector is decided at the
body: a given answers it, and otherwise it is rejected there, as an undeclared
prerequisite when only head variables are open and as `T-NO-IMPL` when it also mentions
a variable of the body's own and no instance unifies with it.

> *Rationale.* A decidable verdict does not change later, so postponing it is never
> necessary — and postponing it is the only mechanism by which two consumers of one
> front end can disagree (OD6).
>
> 🚨 **A narrowed decidability test is invisible to every test suite**, which is why the
> two populations are enumerated here rather than left to the implementation. A predicate
> a filter drops is one no channel reports; the result is *silence*, and silence is what
> a golden already records for every program the compiler accepts. Narrowing this test
> keeps every suite green. Whatever predicate implements OD1 must therefore be derived
> from the entailment engine's own decision structure — every arm that can reach a
> verdict before the groundness test — and not sampled from the cases someone had in
> mind.

**OD2 — a non-ground predicate defers to the binding that quantifies its variables.**
If `π` is not ground, it defers outward to the nearest enclosing binder that
generalizes its free variables (§4 `(gen)`, §4.1). Its discharge point is then **each
use site** of that binding: `(var)` instantiates `π` at the use's types and discharges
it there. Deferred predicates are part of the binding's **scheme**, so this holds
across a module boundary exactly as it does within one — see OD6(a).

  **When a predicate is unanswerable.** A predicate is *unanswerable in a context* when
  nothing in that context is one it could become: no given of the scope and no instance
  has its shape at any types, or each that has it writes an effect row the predicate's
  own can never be (§3 compares shapes; EFFECTS-SEMANTICS §6.9 holds the rows). A row
  that is still open can gain a label and never loses one, which is what makes the
  second answer final. Givens and instances count alike. Every check that refuses a
  predicate for having no answer asks this one question; a predicate that something
  could answer but nothing determines is ambiguous instead (OD3).

  **A local binding with such a predicate.** A use poses the predicate again in the
  context around the use (G1), so what the predicate can become depends on the top-level
  declaration the local binding is in:

  - Where that declaration is *written* (a binding with a signature, an instance's or a
    default's method, whose types the interface gives) or is a test or a property, its
    context is complete: it takes no further predicate, and another module's instance
    cannot reach its body. An unanswerable predicate is refused where it was posed,
    whether or not the local binding is used.
  - A top-level binding with **no** signature takes what its local bindings' uses leave
    open into its own inferred context (§4 `(gen)`). A module that imports it can have
    the instance, and a caller can have the given, so the predicate is left to the uses.
    If nothing uses the local binding, no scheme carries the predicate and no later
    module can answer it: it is refused where it was posed. A use inside the binding's
    own recursive group is not one.

  An annotation inside an unsigned binding does not complete the context, since a
  predicate over the enclosing binding's variables leaves it. A predicate that the
  binding's annotation states, or one around it, is asked of the uses as it is written.
  A predicate over bare variables is never unanswerable.

**OD3 — a non-ground predicate with no quantifying binder is ambiguous.** If no
enclosing binding generalizes `π`'s free variables, `π` has no discharge point at all
and MUST be rejected as ambiguous, save where OD4 applies.

  A goal of any arity reaches OD3 only after determination (§3) has had its say at
  the group's close. One unifying instance determines it: the goal is committed to
  that instance and its variables are bound to the instance's head. None, with every
  variable owned, is `T-NO-IMPL` on the whole goal when it is unanswerable (OD2), and
  `T-AMBIGUOUS-INSTANCE` when a given of the scope has its shape: nothing chose the
  given, but it could be the answer. Two or more with no stable
  minimum (§3, "Reject") is `T-AMBIGUOUS-INSTANCE`. There is no sole-impl default
  that accepts a goal without binding it.

**OD4 — the impl-channel exemption from OD3 is load-bearing, and is not a mode fork.**
Predicates arising from **interface-method occurrences** are recorded on a separate
channel from those arising from **instantiating a constrained binding**. On the
method-occurrence channel a non-ground predicate defers *unconditionally*: OD3 is NOT
applied to it in place. OD3 still governs that population, but out of band — the
genuinely unanchored variable is re-recorded onto the constrained-binding channel,
where OD3 runs.

> **Do not flatten this into one disposition.** Applying OD3 to the method-occurrence
> channel directly rejects benign non-ground occurrences — a bare receiver variable
> recorded outside any generalized-group window is in neither the deferrable set nor
> the out-of-band pass — which is an `Ambiguous instance` on essentially every program.
> The apparent alternative, widening the *deferrable-variable* set so OD2 absorbs them,
> is unsound: that set is shared with OD2 on the constrained-binding channel, and the
> genuinely ambiguous variable must stay out of it or OD3 would never fire at all.
> The split encodes two different facts about two different populations; it is not two
> modes of one judgment. [#863]

**OD5 — deduplication suppresses a REPORT, never a CHECK.** Two recorded predicates may
share a diagnostic-deduplication key and have **different verdicts**: a key is derived
from argument *head* constructors, while a matched conditional instance's `requires` is
checked *below* the head (§3), so `Debug (Color, Int)` and `Debug (Int, Int)` share the
key `Debug/__tuple2__` and disagree. A channel that skips the *check* on a key
collision therefore drops the failing sibling's rejection entirely. Deduplication is
admissible **only at emission**. [#863]

**OD6 — every consumer of the front end discharges the same set.** `check`, `run` and
`build` share one front end (§7.1) and MUST accept exactly the same programs. Stated
so it can be checked rather than asserted: *for every predicate `π` that any channel
records, `π` is ground at the same point under every consumer; hence by OD1 every
consumer discharges it, and by OD2/OD3 every consumer defers or rejects it identically.*
A construct that causes a channel to **record** `π` on one consumer's path and not
another's, or to **discard** it on one and not another, is a violation of this clause —
not a tuning knob, and not an acceptable approximation.

Two corollaries of OD6 are worth stating separately, because both were violated by
construction and neither is visible to a golden:

- **(a) Declared and inferred contexts defer identically, including across modules.**
  §4 draws no distinction **in how the context defers** — only in *where it comes from*,
  and that distinction is §4 `(gen-sig)`'s whole subject (#619): for a signed binding the
  scheme's context is the *declared* one `Q_sig`, for an unsigned binding it is the
  *inferred principal* context `P'` (`(gen)`).
  ⚠️ The two halves of that sentence must stay apart. **Sourcing is `(gen-sig)`'s
  declared-only ruling and is NOT relaxed by anything here**; a reading of this bullet
  that erases the sourcing distinction is one step from re-proposing the
  `Q_sig ∪ P'ᵢ` union `(gen-sig)` rejects. What OD6(a) says is only that *once* the
  context is determined, whichever rule determined it, the **scheme** carries it and
  `(var)` at each use site discharges it — identically, and identically across a module
  boundary. An implementation that sources a cross-module callee's predicates
  from a table populated only by **ascribed signatures** silently drops the unsigned
  binding's context at every importing call site — `check` greens, and whichever
  consumer *does* thread the evidence rejects or crashes. The store a consumer reads for
  a cross-module predicate must be the one that holds the binding's **scheme context**,
  under the same source-exact `(defining module, exported name)` key §8 requires of
  every cross-module table — never a bare name, and never a store whose population
  depends on which consumer is running.

- **(b) A window that exists to suppress OD3 must filter by DECIDABILITY, not discard
  wholesale — and not by groundness either.** An implementation that infers a body only
  to surface non-obligation errors, and rolls the obligation channel back afterwards to
  avoid OD3 false positives on that body's abstract variables, discards the body's
  **decidable** predicates along with its undecidable ones — a direct OD1 violation, and
  one that presents as `check` accepting what `build` rejects. The rollback must retain
  what OD1 requires and drop only what OD2/OD3 would have deferred.
  ⚠️ This corollary first shipped saying *"filter by groundness"*, and an implementation
  that did exactly that still violated OD1 on the arrow case, because its groundness test
  counted only named type constructors (OD1's vocabulary now counts the arrow).
  **Restating OD1's test in a corollary is how the
  two drift**; this bullet therefore names the property and defers to OD1 for its
  content rather than paraphrasing it.

---

## 5. Method dispatch, including return position

A class method `m : ∀ā_C. C ā_C ⇒ τ_m` is, at the core level, a **projection**:

```
            P ⊢ C T̄ ⇝ e
(method) ──────────────────────────────
            ⌜m at C T̄⌝  =  methods(e).m
```

The dispatch type is `C`'s parameter `ā_C := T̄`. Crucially, **`T̄` is fixed by
the instantiation of `C` at the use site (§4 `var`), regardless of where `ā_C`
appears in `τ_m`.** Three cases:

- **Argument position** (`ā_C` occurs in an argument of `τ_m`, e.g. `eq : a → a
  → Bool`): the dispatch type is recoverable from a runtime argument's head, so
  arg-tag dispatch is a *sound refinement* (see below).
- **Result position** (`ā_C` occurs only in the result, e.g. `pure : a → F a`
  with class on `F`, or a `fromInt : a` with class on the result `a`): there is
  **no argument** whose runtime tag reveals the instance. Dispatch is possible
  *only* because `e` was determined statically by `var`/entailment. This is the
  formal reason return-position dispatch must go through the dictionary and
  cannot be an evaluator-time argument inspection.
- **Phantom position** (`ā_C` absent from `τ_m`): same — only the static
  dictionary determines it.

**Arg-tag dispatch is an optimization, not a semantics.** Inspecting a runtime
value's constructor to select an impl is sound **iff** the class parameter
occurs in an argument position whose head constructor uniquely determines the
**most-specific matching instance** (§3), *and* that argument is evaluated.
Overlap narrows this side condition sharply: a head tag alone does not
separate overlapping instances below one constructor — a `List` tag cannot
distinguish the `List Int` instance from the `List a` instance — so for any
class with such overlap, arg-tag selection at that constructor is *unsound*,
not merely incomplete. It is a refinement of `(method)` valid under a side
condition. It is **never** the meaning of
dispatch and must never be the *only* mechanism, because result/phantom-position
methods have no such argument. A semantics that decides dispatch in the
evaluator is therefore wrong in general; §7 makes the evaluator dictionary-
directed and demotes arg-tag to an admissible optimization.

### 5.1 What a dictionary must contain, and where an undispatchable method is rejected

§3 `inst` fills `methods` from `I`'s impl and `(method)` projects out of it. Three
well-formedness rules follow. None was written down before; each is stated here, at
the clause whose meaning it protects.

- **M1 — Impl completeness.** For `I = (instance Q ⇒ C T̄)`, `I` must supply a body
  for every method of `C` for which `CE` records no default. `inst` builds
  `methods = φ(impl_C)`; a missing method leaves `methods(e).m` undefined, so
  `(method)` has nothing to project and the program has no meaning. The rejection
  belongs at the **impl declaration**: it is a property of `I` and `CE` alone,
  decidable with no use site in hand, and there is no goal to attribute it to.

- **M2 — No extraneous methods.** `I` may not supply a body under a name that is not
  a method of `C`. Such a body inhabits no method scheme, so §3 **W3** has nothing to
  check it against and `(method)` can never project it: it is code the type system
  has not looked at and the program cannot reach. Rejecting it is the only reading
  under which W3's *"the dictionary's method values must actually inhabit those
  schemes"* quantifies over the whole dictionary rather than over an implementation's
  choice of which entries to notice.

  **Why M2 must be its own clause and cannot be left to M1.** When the extraneous name
  is a near-miss for a method with **no** default, M1 already rejects the impl, so M2
  adds only a better message. When it is a near-miss for a method that **does** have a
  default, M1 is silent by construction — the default fills the slot, and without M2
  the misspelled body would be unreachable, never typechecked, and the program would
  run the default while its author believed it ran the override. That case is the
  whole reason the clause exists, and it is the one M1 structurally cannot see.

  ✅ **ENFORCED, at resolve rather than typecheck** — `checkMethodMember`
  (`compiler/frontend/resolve.mdk:1252`) → `MethodNotInInterface`,
  code `R-METHOD-NOT-IN-INTERFACE`; so M2 is a description of current behaviour, not a
  narrowing. See the §11 row for the one thing that *is* owed (the diagnostic's
  location) and for the keying assumption it rests on.

- **M3 — A phantom method is legal at the declaration; an undetermined *use* is not.**
  A method `m : ∀ā_C. C ā_C ⇒ τ_m` whose `τ_m` mentions no `a ∈ ā_C` (§5's *phantom
  position*) is a well-formed declaration. §5 already says what such a method means —
  *"only the static dictionary determines it"* — and §3/§4 already say when that
  dictionary exists, so no new rule is needed for the accept case. What is needed is
  the placement of the **reject**, and it is not new either: it is `var` failing to
  discharge `C ?ā` with `?ā` unconstrained, which is the rejection any undetermined
  predicate already gets. Concretely, with `interface Mk a where mk : Int -> a;
  phantom : Int`:
  - `phantom` used inside `f : Mk a => …` is **accepted**. `Mk a` is in scope over the
    signature's rigid `a`, `assum` discharges it (§3 precedence — no `inst`, no
    search, nothing undetermined), and `(method)` projects `methods(e).phantom`. At a
    call `f (Red 1)`, §4 `var` instantiates `a := Red` against the matching impl.
  - `println (phantom : Int)`, with no `Mk` in scope, is **rejected**. The annotation
    fixes `τ_m`, which §5 says is irrelevant here, and nothing fixes `ā_C`.

  ⚠️ **The rejection has TWO mechanisms, and citing only the first is incomplete.**
  Where every visible instance of `C` has a rigid head (the shape above — `impl Mk
  Red` and nothing more general), `match(IE, C ?ā)` is **empty**: matching is one-sided
  from head to goal (§3), and no substitution on a ground head produces a
  metavariable, so `inst` is inapplicable and the rejection is `var` failing to
  discharge, as stated. Where a **fully-general** `impl C a` is also visible, that is
  no longer true: `match(IE, C ?ā)` is non-empty with a unique `⊑`-minimum, so `inst`
  would fire and pick it — and the program would be *accepted* with `?ā` still
  undetermined, which is meaningless rather than wrong-but-defined. In that case the
  rejection comes from **§6.2 T4**: a goal still not closed at quiescence is
  ambiguous, and is rejected there. The verdict is the same either way; the mechanism
  is not, and an implementation that only implements the first will accept the second
  shape.

  An implementation **MAY** warn at the declaration that a phantom method is usable
  only under an ambient assumption. **Acceptance is per use site.**

  ⚠️ **The parallel with §6.1 choice-point 2 goes only part of the way, and the part
  it does not go is the load-bearing one.** There, the declaration-time condition (a)
  *implies* the per-goal condition (c) — **with one exception, recorded at §6.1.2's
  own ⚠️: α-equal heads satisfy (a) and (b) while failing (c), so the implication is
  (a) ⇒ (c) *only for instance sets carrying no duplicate heads*. Read that exception
  as narrowing what follows, not as licensing it** — outside it, a declaration-time
  rejection is merely *early*, never wrong. Here it does not hold at all: *"this method
  mentions no class
  parameter"* and *"this use's class parameter is undetermined"* are **logically
  independent**. A phantom method has determined uses (the first bullet above), and a
  non-phantom method has undetermined ones. So a declaration-time *rejection* is not
  a conservative approximation of M3; it is a strictly broader and different rule,
  and every program in the difference is one this document resolves. That difference
  is tracked as **#1134** and pinned as
  `test/dict_fixtures/s5-phantom-determined-use-rejected.mdk`; its ambiguous sibling
  `…-ambiguous-use-rejected.mdk` is conformant on the verdict and stays conformant
  under M3, with the caveat in its header now settled rather than open.

  ✅ **Which of #1134's two directions this clause takes, so nobody has to re-derive
  it.** Both fixtures' headers enumerate two opposite resolutions and note that only
  one reaches them automatically. M3 takes the first: **§5 keeps licensing phantom
  dispatch, so the checker narrows to reject only the undetermined use.** Therefore
  `s5-phantom-determined-use-rejected.mdk` goes **red** the day that lands — which is
  the drain working — and is re-pinned to ACCEPT with value `7`. The second direction
  (forbid phantom methods in §5), under which nothing goes red and both rows need
  relabelling by hand, is **not taken**, and that contingency in the fixtures' headers
  can be struck rather than carried forward.

---

## 6. Coherence

**Definition (coherence).** Elaboration is *coherent* if the meaning of a
source program is independent of the elaboration derivation: whenever
`P | Γ ⊢ e ⇝ e₁ : τ` and `P | Γ ⊢ e ⇝ e₂ : τ`, then `e₁ ≡ e₂` (observationally
equivalent in the core). Equivalently, every predicate has a *unique* evidence
value up to `≡`.

Coherence is the property the recurring bugs violate. It is guaranteed by the
following conditions; the implementation must enforce them or reject the
program.

- **C1 — At most one most-specific instance.** For every goal `C τ̄` **that reaches
  `inst`** — every predicate the elaboration poses that (i) §3's precedence leaves
  undischarged by `assum`/`super`, (ii) §4 `gen`/`gen-rec`/`gen-sig` does **not**
  abstract into the enclosing binding's context as a dict parameter, and (iii) is
  **closed at the point `inst` is applied to it** (§6.2 T3) — the matching set
  `match(IE, C τ̄)` (§3) has **at most one** `⊑`-minimal element — equivalently (the
  set is finite), and whenever it is non-empty, a `⊑`-minimum: one matching instance
  at least as specific as every other. **An EMPTY matching set is not a C1
  violation.** It is `inst` inapplicability (§3) — the missing-instance rejection,
  a different verdict reached for a different reason. C1 governs *which* of several
  instances answers a goal, never *whether* one exists; read otherwise, every
  program with a missing instance "violates C1", which is not what any part of this
  document means (see §5.1's phantom-method rejection, which turns on `match(IE, C
  ?ā)` being empty and attributes the verdict to `var`/T4, not here). Overlap — more
  than one matching head — is permitted *iff* this holds. Two `⊑`-incomparable
  matching instances with no matching instance `⊑`-below both make the goal
  **ambiguous overlap**, and the program is rejected; so are α-equal duplicate heads
  (mutually `⊑`, hence **two** `⊑`-minimal elements, not one). This is the retained
  coherence guarantee: most-specific-wins is a total tie-break, not a licence to
  pick. (The **original** C1 — *at most one matching instance*, a different condition
  from this one's *at most one `⊑`-minimal* instance — is the special case where
  every matching set is a singleton, which is why the relaxation is conservative over
  previously legal programs.)

  ⚠️ **Read "at most one" strictly throughout, and do not restore "unique" from the
  older wording.** This clause bounds the winner from **above only**. It says nothing
  about a winner *existing* — that is `inst`'s applicability, a separate question with
  a separate verdict — so C1 alone no longer delivers **totality** of entailment. Every
  clause that leaned on it for totality is corrected to say so: §3's **well-formedness**
  paragraph, §3's **`min⊑` restatement**, §3's **resolution-determinism** sentence,
  §3's **`inst` note**, and the **coherence theorem** below. ⚠️ **That list is named
  rather than counted on purpose** — an earlier draft of this ⚠️ said *"the three
  places"* and was wrong the moment a fourth was found, which is what a count in a
  document like this always does. Re-derive it rather than trust it: sweep for `C1` by
  name, then again for the unnamed restatements (`unique`, `total`, `at most one`,
  `minim*`), which is where the misses were.
  The clause title was *"Unique most-specific instance"* until this revision; that
  word was doing existence-work and at-most-one-work at once, which is exactly the
  conflation this repair removes.

  ⚠️ **The quantifier is the goals `inst` DECIDES, not the ground goals.** C1 read
  *"for any ground `C τ̄`"* until this revision. The strongest reading of that wording
  is not idle and very nearly closes the gap on its own, so it is worth stating before
  it is set aside: quantify over **every** ground predicate, and read the condition as
  *no ambiguous overlap* among the instances matching it. That is satisfiable, and it
  is **decidable** despite the infinite quantifier — for each `⊑`-incomparable pair
  whose heads unify with mgu `θ`, ask whether some declared head is α-equal to `θ`'s
  common instance, which is precisely §6.1.2's `Pair`-triple test. It also subsumes the
  rigid goals: a rigid variable behaves as a fresh constant under one-sided matching,
  so a rigid goal's matching set coincides with that of a ground predicate, and
  quantifying over *all* ground predicates catches it.

  **What defeats that reading is §6.1.2's own commitment — *"acceptance is
  per-goal."*** Quantified over every ground predicate, the condition rejects a program
  declaring `C (Pair Int a)` and `C (Pair a Int)` and nothing else, *even if no goal in
  the program ever reaches `C (Pair Int Int)`*. Condition (c) — the semantics this
  document adopts — accepts exactly that program. So C1 is not a condition on the
  instance environment in the abstract; it is a condition at the goals a program
  **poses**, and it must name that class correctly. The goals a program poses are not
  all ground: §3's precedence paragraph is explicit that given `S a` in scope the goal
  `S (List a)` is *not* an assumption, so `assum` stays silent and `inst` commits;
  §6.1.3 is explicit that the commitment is **final**. A rigid goal is put to `min⊑`
  and answered by it, so it is a goal at which the tie-break must be total. That class
  — the goals `inst` decides that are not ground — is what the old wording left outside
  the condition, and it is the whole of what this revision adds. §3's determinism
  paragraph already cites C1 with the corrected quantifier — **"wherever `inst`
  fires"** — so this is C1 stating what the rest of the document already attributes to
  it.

  ⚠️ **That sentence is also a cautionary case, and it is worth naming because this
  revision nearly repeated it.** It read *"which §6 C1 **requires to exist uniquely**
  wherever `inst` fires"*, and an earlier draft of this paragraph quoted it in full,
  approvingly, as evidence for the quantifier. Its second half attributes **existence**
  to C1 and restores the very word the ⚠️ above says not to restore — so one sentence
  was at once the best support for the requantification and a casualty of the
  at-most-one repair. It is corrected in §3. **When a sentence is cited as support, the
  half not being quoted is exactly the half to check.**

  **The class is the CLOSED goals** — §6.2 **T3**: `inst` may fire only on a goal
  every variable of which is either quantified by the scheme just produced or already
  ground — that neither §3's precedence discharges nor §4's `gen` abstracts. That is
  the ground goals **plus** the rigid-variable ones.

  ⚠️ **Exit (ii) is not decoration, and a gloss that omits it over-includes by a whole
  class.** A residual predicate over a **generalizable** variable is deferred by `gen`
  and becomes a dict parameter (§4's `P'`; §6.1.3's *second* sentence says so outright) —
  it is never posed to `inst` as an open choice, and C1 has nothing to say about it.
  `gen` reduces such a predicate through an instance first only in the case §6.1.3
  states, where every other unifying instance head is ⊒ the matching one; there the
  matching instance is the matching set's minimum at every instantiation, so the
  reduction raises no C1 question either. Without exit (ii)
  a reader gets the opposite: an *inferred* binding whose residual predicate is
  `C (T a Int Int)`, against `⊑`-incomparable `C (T a b Int)` and `C (T a Int b)`, would
  be rejected **at its definition with no goal having reached `inst`** — the same fault
  this clause rejects the commitment-site reading for, one exit over. (Exit (iii)'s
  *"at the point `inst` is applied to it"* is load-bearing for the same case and is why
  it is spelled that way: T3 indexes closedness to the scheme just produced, but the
  question C1 asks is about the goal `inst` is handed, so the two must be read at the
  same instant.) ⚠️ Do not read **T6**'s spelling of the closed class — *"every goal of
  every generalized binding, and every ground goal"* — as C1's quantifier. T6 is
  characterizing **closedness**, which is a strictly larger class: it includes the
  goals `gen` abstracts, and exit (ii) removes those.

  Closedness is *part of the quantifier*, not a gloss on it, and the alternative
  reading — "every goal at which an implementation in fact commits" — is rejected
  here, for two reasons.

  It would **forbid a legal program.** Under §6.2 **T4** a *non-closed* goal — say
  `D (T ?z Int Int)` with `?z` determined by a later group — is **deferred, not
  decided**, and is resolved exactly once at quiescence. At the moment it is posed it
  is undischarged by `assum`/`super` and its matching set may well have no minimum;
  a C1 quantified over commitment sites would reject it, while T4 and T6 say it is
  well-formed and that deferral is the whole point. And it would make C1's extent
  **implementation-relative**: *"does program P satisfy C1?"* would have no answer
  without knowing where some particular — possibly buggy — implementation happened to
  commit. Every other condition in this section is a property of programs, and the
  coherence theorem below reads C1 as one. An implementation that commits at a
  non-closed goal is violating **T3**; C1 is not the
  clause that catches it, and stretching C1 to cover it would cost C1 its status as a
  property of the program.

  "Reaches" is deliberate in the other direction as well: the class is *not* delimited
  by `inst` **succeeding**. `inst`'s own minimality premise makes the rule inapplicable
  where no minimum exists, so a condition quantified over the goals at which `inst`
  succeeds would be vacuous — it would assert a minimum exists exactly where one was
  already found. For the **`assum`** leg, whether a goal reaches `inst` is settled
  before any matching set is compared: `assum` is a lookup in `P`. The **`super`** leg
  is not settled that cheaply — its premise `P ⊢ C T̄ ⇝ e` is an arbitrary entailment
  that may itself need `inst` — so "decided in advance" is a claim about `assum` only,
  and is stated as one. No soundness consequence follows: C2 is what requires the two
  answers to agree.

  Making C1's *scope* a function of the ambient `P` — precedence is — is not §6.1.1's
  rejected alternative, which makes the *winner* a function of `P`. Selection at a goal
  that reaches `inst` remains a function of `(IE, π)` and nothing else, exactly as C3
  requires. **C2 needs one clause more than C3 does**, and the site must be named
  carefully. C2's obligation is *not* discharged at the instance **head**: §3 `inst`
  fills `supers.D` by entailment **at the construction goal's instantiation**, and
  §6.1.4 calls pre-resolving supers against the general head at declaration *"the
  tempting-but-wrong implementation"* — so no `D T̄` goal at the declared head is ever
  posed to `inst`, and C1 owes it nothing. Where C2 genuinely gains is §6.1.4's
  **rigid construction goal**: when a general `C`-instance is constructed at a goal
  whose variables are rigid, its `supers.D` is resolved at *that* goal, and §6.1.4
  asserts the result agrees with what top-level resolution at the same goal would
  produce. That agreement needs at most one winner **at a rigid goal** — which the old
  quantifier did not supply and this one does. So the `P`-dependence reaches C2 too,
  and it is a gain rather than a loss: under the old wording that goal had **no** C1
  backing at all.

  ⚠️ **The requantification is a TWO-WAY move, and BOTH directions are live.** The new
  class is not a superset of the old one, so no reader may lean on "strictly wider" —
  and the half that leaves is **not** inert, which an earlier draft of this paragraph
  wrongly claimed.

  **What leaves is an acceptance WIDENING, deliberate and in (c)'s direction.** Take
  `impl D (Pair Int a)` and `impl D (Pair a Int)` — `⊑`-incomparable, no third
  instance below both — together with

  ```
  f : D (Pair Int Int) => Pair Int Int -> Int
  f p = dv p
  ```

  and **no caller**. `f`'s body poses the *ground* goal `D (Pair Int Int)`, which
  `assum` discharges from `f`'s own context, so it never reaches `inst`. Under the old
  ground quantifier that predicate was in C1's scope, had two `⊑`-minimal elements, and
  the program was **rejected**; under this one it is **accepted**. That is the correct
  verdict under per-goal semantics — no evidence for the predicate is ever constructed
  in this program, so no coherence question arises — but it *is* a widening, and the
  honest statement of it is: **unobservable in any program that actually constructs the
  evidence** (a caller re-poses the predicate where `inst` decides it, and C1 binds
  there), not "inert".

  **What arrives — the rigid goals — is the narrowing half**, and it changes no
  program's status under **this document**: §3 `inst` was already inapplicable at any
  goal, ground or rigid, whose matching set has no `⊑`-minimum, so a program posing one
  was already unelaborable. What changes there is the **obligation** on an
  implementation, which is audited clause by clause (§11): ambiguous overlap at a rigid
  goal owes a diagnostic, the check may not be gated on groundness, and such a goal may
  not be answered from a fallback. §11's C1 row records why the present
  declaration-time site does not discharge this half, and what currently stands in
  for it.

  That the change is not merely editorial is best seen in **two clauses elsewhere in
  this section that cited a C1 which did not reach them**:
  **§6.1.4**'s parenthetical asserts that at a *rigid-variable* construction goal the
  super-dict agrees with what top-level resolution at that same goal would produce,
  which needs at most one winner **at that rigid goal**; and **C2**'s pinning of *which*
  `D`-dict fills `supers.D` inherits that same goal (see the C2 paragraph above — the
  site is the construction goal, not the declared head). ⚠️ Note the claim is exactly
  *"cited a C1 that did not reach them"* and not *"true only under the corrected
  quantifier"* — an earlier draft said the latter, which does presupposition-failure
  work rather than truth-value work, since §3 `inst`'s minimality premise already
  forecloses the bad case under either quantifier. The weaker claim is the true one and
  is sufficient. ⚠️ The **coherence theorem**'s sketch is *not* a third witness, though an
  earlier draft of this paragraph offered it as one: its *"total on the goals
  elaboration poses"* is repaired below for the at-most-one reading, not for the
  quantifier, and citing a sentence this same revision had to fix would have been
  circular.

- **C2 — Superclass consistency (an invariant, largely implied by C1+C3+C4).**
  For every instance `Q ⇒ C T̄` and every `D ā_C ∈ super(C)`, the evidence in
  `supers.D` must be `≡` to resolving `D T̄` independently via §3 — the nested
  superclass dict equals the canonical `D`-dict. Since `supers.D` *is* built by
  that same resolution under one global `IE`, C2 follows from deterministic
  resolution (C3) over unique most-specific matches (C1, C4); it is the invariant to check,
  not an independent obligation. The **transitive (diamond) form** is the part
  worth stating outright: if `C` reaches a base class `B` along two superclass
  paths (via `D` and via `E`), both must yield `≡` `B`-evidence — again
  guaranteed by C1+C3, but the first thing a flat or path-sensitive
  representation breaks. Under overlap, C2 additionally pins **which**
  `D`-dict: `supers.D` must be the evidence of the *most-specific*
  `D`-instance at the construction goal's instantiation — which is exactly
  what §3 builds, since `supers` is filled by entailment at construction, not
  pre-baked against the (possibly general) instance head at its declaration.
  A super-projection that reaches a general `D`-dict while an independent
  top-level goal `D τ̄` resolves to a specific one is a C2 violation even
  though both are `D`-evidence; no genuine most-specific/C2 conflict remains
  once supers are resolved per construction goal (§6.1, point 4).
- **C3 — Resolution determinism.** Entailment (§3) returns the same evidence
  regardless of search order; with C1 holding, `inst` is deterministic — the
  `⊑`-minimum is unique, so most-specific selection cannot reintroduce order
  sensitivity. Where more than one rule could fire, determinism does **not**
  rest on the rules agreeing: §3's **precedence** (`assum`/`super` before
  `inst`) makes the choice, so entailment is a function of the goal *and the
  scope* `P`, never of search order. `assum` and `super` both discharge a goal
  with evidence resolved at the **construction site's** instantiation; C2 is
  what pins that evidence to be the most-specific one *there*. Neither is
  required to equal what an independent `inst` would build at a **rigid**
  use-site goal — and where they differ, the in-scope evidence wins (§3). That
  is exactly what makes §2's uniformity of nested resolution realisable, and it
  is not an incoherence: coherence quantifies over derivations of the **same**
  judgment, and a rigid use-site goal and the construction goal its evidence was
  built at are different judgments (§6.1.3).
- **C4 — One answer per closed goal.** Two modules resolving the same closed
  predicate produce the same evidence — otherwise C1/C2 hold only locally and
  coherence fails across module boundaries. Each module consults the instances
  of its own import closure (§8 I5); the orphan rule (§8 I5.1) is what makes
  those sets agree on every instance that can match a closed goal.

**Uniform resolution (corollary of C1+C3+C4 and the single judgment).** There
is exactly one entailment judgment (§3), and *every* resolution position
consults it: a top-level goal, a `var`-site residual predicate (§4), a method
dispatch whether the class parameter sits in argument, result, or phantom
position (§5), a nested instance-context (`requires`) obligation (§3 `inst`),
and a superclass projection target (C2). All of them therefore resolve a
given goal to the same — most-specific — evidence. This corollary is worth
stating because it is what #203 violated: an implementation with several
resolution code paths must make **all** of them perform `min⊑` selection; a
path that agrees with the others on non-overlapping instance sets but falls
back to first-match (or declaration order, or crashes) under overlap is
exactly the defect class of §10.

**Coherence theorem (target).** If C1–C4 hold, elaboration is coherent.
(Argument sketch under overlap: W1+W2+C1 make entailment a **single-valued
partial** function of `(IE, CE, P, π)` on the goals elaboration poses — `assum` is keyed
by `P`, `super` by the already-unique sub-derivation, and `inst` by the
`⊑`-minimum, which is unique where it exists and which no search order can vary
(C3). C4 fixes one global `IE`, so "the" minimum is the same at every site. Two
derivations of the same judgment thus produce `≡` evidence pointwise, and
elaborated terms differ at most in the derivation path, not the evidence — the
same argument as the non-overlapping theorem with "the unique match" replaced by
"the unique minimum".)

⚠️ **Coherence is what this theorem claims; TOTALITY is not, and the earlier
wording ("make entailment total on the goals elaboration poses") over-claimed.**
C1 bounds the winner from above only, so a goal with an **empty** matching set
leaves entailment undefined — the missing-instance rejection, which is a *failed
elaboration*, not an incoherent one. Coherence quantifies over derivations of the
same judgment; a judgment with **zero** derivations satisfies it vacuously. So
the theorem is unaffected by the at-most-one reading, and only its sketch's
choice of word was wrong.

### 6.1 Design choice-points in the overlap regime (owner-visible)

Most-specific-wins has principled variants. This spec commits to the choices
below; each is **flagged** because a defensible alternative exists and moving
to it later is a semantics change, not a bug fix.

1. **Specificity compares heads only, not contexts.** `⊑` (§3) ignores the
   instance contexts `Q` — this matches the motivating intuition
   (`impl Foo Int ⊏ impl Foo a`) and GHC's `OVERLAPPING` regime.
   *Alternative:* treat a more-constrained instance as more specific
   (`Eq a ⇒ C (List a)` beating `C (List a)`). **Rejected here:** the winner
   would then depend on what is *provable* at the goal site, making selection
   a function of the ambient `P` rather than of `(IE, π)` — the same ground
   goal could resolve differently under different contexts, which forfeits C3
   and reintroduces path-sensitivity, the exact disease this revision cures.
   Consequence to accept knowingly: two instances with α-equal heads and
   different contexts are *ambiguous*, never ranked. **Recommended: head-only
   (as specified).**

2. **Per-goal unique minimum, not total order, not global comparability.**
   Three candidate coherence conditions, strongest first:
   - (a) *global comparability*: any two instances of a class whose heads
     unify must be `⊑`-comparable — checkable once at declaration time,
     earliest errors; implies (b);
   - (b) *per-goal total order*: at every goal that reaches `inst` the matching
     set is totally ordered by `⊑` — **pairwise `⊑`-comparability**, i.e. a
     total *preorder*, since §3 makes `⊑` a preorder on instances and only a
     partial order on heads *up to renaming*; implies (c) ⚠️ **except at
     α-equal heads — see the hole recorded below**;
   - (c) *per-goal unique minimum*: at every goal that reaches `inst` the
     matching set has **at most one** `⊑`-minimal element — a unique minimum
     whenever it is non-empty — which is what C1 states.
   (c) is exactly what `inst`-determinism requires — no more. The separating
   case: `C (Pair Int a)`, `C (Pair a Int)`, `C (Pair Int Int)` all declared.
   At the goal `C (Pair Int Int)` the first two are incomparable, but the
   third is `⊑` both — (c) accepts with an unambiguous winner; (a)/(b)
   reject. **Recommended: (c) as the semantics** (it is also GHC's condition),
   with the check performed at each `inst` application during elaboration —
   still fully static, never at run time. An implementation MAY additionally
   warn at declaration time on (a)-violations as an early diagnostic, but
   acceptance is per-goal. This one warns only when no instance at the pair's
   common instance is in scope wherever both are: with one, as in the triple
   above, no goal can find the pair ambiguous. Note the task-level intuition "overlap is allowed
   iff totally ordered by specificity at each ground goal" is condition (b)
   **under C1's old quantifier**: stronger than needed at the goals it does
   cover — the difference showing on instance sets like the `Pair` triple
   above — and silent at every rigid goal, which is the half §6 C1's ⚠️
   repairs.

   "Goal that reaches `inst`" is C1's quantifier and carries C1's meaning: the
   **closed** goals — the ground ones **and** the rigid-variable ones. Both (b)
   and (c) are per-*goal* conditions, so both inherit it; (a) is quantified over
   declared instance **pairs**, not over goals, so its own statement is unchanged.

   ⚠️ **But the ladder has a hole exactly where C1 has its explicit carve-out, and
   no migration may lean on the chain across it.** Two **α-equal** heads are
   mutually `⊑`. They therefore satisfy (a) (they are `⊑`-comparable) *and* (b) (a
   two-element set, pairwise comparable, is totally preordered) — while C1 rejects
   them outright, because mutual `⊑` gives **two** `⊑`-minimal elements, not one.
   **So the broken link is (b) ⇒ (c), not (a) ⇒ (b)**, and the composite that fails
   is the one a migration would actually want: **(a) ⇏ (c)**, hence **(a) does not
   subsume C1.**

   That placement depends on reading (b)'s "totally ordered" as *pairwise
   comparable*, which is why the bullet now says so outright. It is the only reading
   available: §3 makes `⊑` a **preorder** on instances — antisymmetric on heads only
   *up to renaming*, and α-equal heads are exactly the case where the quotient
   matters — so an antisymmetric reading of (b) would not be a condition on the
   matching set of *instances* at all. Under the antisymmetric reading (b) fails
   too, and the hole moves to (a) ⇒ (b); **the ladder is broken somewhere either
   way, and (a) ⇏ (c) is the invariant conclusion.**

   An implementation MAY close the hole by demanding *strict* specificity in one
   direction rather than mere comparability, and §11's C1 row records that this one
   does — but that is the implementation being stronger than (a), not (a) being
   strong enough. **Do not derive C1's rigid half from (a) at the level of this
   document.** §5.1's *"(a) implies (c), so a declaration-time rejection is merely
   early"* carries this exception explicitly.

   What *was* true, and was a fact about the tree rather than a theorem about (a):
   the strengthened declaration-time check rejected every `⊑`-incomparable
   overlapping pair before any goal was posed. **As of 2026-08-01 the tree has taken
   this bullet's licence:** that pair is now a declaration-time **warning**
   (`W-INCOMPARABLE-IMPLS`) and acceptance is per-goal, decided by `min⊑` — so C1's
   rigid half is live. The *extra* strength survives the change and must: a
   **mutually-`⊑`** pair is still a hard error, since it satisfies (a) while failing
   C1, which is the hole this ⚠️ records. §11's C1 row carries the probes. One
   incomparable pair is also still a hard error: two instances in modules neither
   of which imports the other (§8 I5.4), because per-goal acceptance needs a
   module that has both in scope.

3. **Non-ground goals: selection commits at the elaboration site
   (specialization is not retroactive).** `inst` fires on the goal *as it
   stands where it is resolved*. A goal over **generalizable** variables is
   deferred by §4 `gen` (abstracted as a dict parameter) — standard, and it
   preserves the caller's ability to supply most-specific evidence.
   **When `gen` reduces such a goal first (R-STABLE, 2026-10-10).** A goal over
   generalizable variables whose head is concrete (`Tag (Wrap a)`) may be reduced
   at the generalizing binder through the instance it matches, so that instance's
   context, not the goal, enters `P'` (`impl Tag (Wrap a) requires Show2 a` turns
   it into `Show2 a`). It is reduced **only when every other instance head that
   unifies with it** — the generalizable variables free, every other variable
   rigid — **is ⊒ the matching one**, **and the same holds of each super goal its
   construction selects an instance for** (`D τ̄` for every super `D` of `C`,
   transitively, that the matched instance's context does not answer, whatever its
   arguments are; point 4, §3 R-SUPER-CARRY):
   then every instantiation of those variables still selects the matching instance
   and the same super instances, and reducing early changes no use's answer.
   Otherwise the goal enters `P'` **as written**, and each use selects at its
   own instantiation, its supers included: with `impl Tag (Wrap Bool)` declared
   beside that general instance, `nest x = tagOf (Wrap x)` has scheme `Tag (Wrap a) ⇒ a → String`, and
   `nest True` selects `impl Tag (Wrap Bool)` (#1579). This is GHC's overlap rule.
   A blanket `impl Tag a` beside the general instance does not block the
   reduction: it is ⊒ `Tag (Wrap a)`. The super half (#4023): with
   `impl Sub (Box a)`, `impl Sup (Box a)` and `impl Sup (Box (Two a)) requires Show2 a`,
   the goal `Sub (Box a)` matches one instance, but its super goal `Sup (Box a)`
   unifies with `impl Sup (Box (Two a))`, which is not ⊒ `impl Sup (Box a)`; so
   `g x = useSup (Box x)` has scheme `Sub (Box a) ⇒ a → String`, and `g (Two True)`
   builds the super at `Box (Two Bool)`, as `useSup (Box (Two True))` does. Likewise a
   program `impl Eq (List Color)` keeps `h x = useEqViaOrd [x] [x]` at
   `Ord (List a) ⇒ a → Bool` (`test/dict_fixtures/requires-super-selection-*.mdk`).
   A super goal the matched instance's context answers, itself or through its
   supers, is built from that context (`assum` before `inst`) and selects no
   instance; the context's own goals are reduced under this same test. So with
   `impl Sub (Box a) requires Sup (Box a)` beside `impl Sup (Box Int)` and
   `impl Sup (Box Bool)`, `g x = useSup (Box x)` has scheme `Sup (Box a) ⇒ a → String`
   (`requires-super-selection-context-answers.mdk`). Whether a super goal selects is
   decided by what answers it, not by its shape: one the context does not answer is
   a selection and is tested, whether its arguments are constructed, arrows (#4043)
   or variables alone (#4044). So with `impl C (Box a) b`, `impl D a` and
   `impl D Int`, where `D` is a super of `C` at its second argument and
   `useC : C a b ⇒ a → b → String`, the super goal
   `D a` of `C (Box Bool) a` is answered by the blanket `impl D a` at the binder and
   by `impl D Int` at a use at `Int`, and `g y = useC (Box True) y` has scheme
   `C (Box Bool) a ⇒ a → String`. The same holds of an arrow argument:
   `impl Sup2 (Int -> b)` beside `impl Sup2 (a -> b)` keeps the goal
   `Conv (Box Int) τ`, `τ` the type of the function a binder passes on, in that
   binder's scheme.
   A goal over a **rigid** variable is not generalizable: a signed binder and an
   impl body hold their variables rigid. Such a goal — e.g. `Default (List a)`
   inside `f : ∀a. Default a ⇒ …` — matches only the general instance and is
   discharged there, once, when `f` is elaborated, together with the super
   instances its construction selects
   (`requires-super-selection-signed-commits.mdk`,
   `requires-super-selection-impl-head-commits.mdk`,
   `requires-super-selection-signed-caller.mdk`). If `f` is later used at
   `a := Int`, `f`'s body still runs the general instance's evidence (closed
   over the caller's `Default Int` dict); it is **not** retroactively
   re-resolved to `Default (List Int)`. So a ground predicate can receive
   different evidence at two *different* judgments — one where it was ground
   at resolution time, one arising by instantiating an already-elaborated
   polymorphic binding. This does **not** violate §6 coherence (which
   quantifies over derivations of the *same* judgment) and is the standard
   price of specialization under separate elaboration — GHC behaves
   identically — but it is real and observable, and this spec states it
   loudly rather than letting it be discovered.
   *Alternatives:* (i) reject `inst` at any non-ground goal that a strictly
   more specific instance *unifies* with (a substitution-stability
   requirement) — restores "one evidence per ground predicate, globally" but
   rejects most of the generic code that motivates the general instance at
   all, since such code is precisely "use `C (List a)` at unknown `a`";
   (ii) monomorphize/re-elaborate per instantiation — whole-program
   compilation, incompatible with §8's separate, identity-keyed elaboration.
   **Recommended: commit-at-elaboration-site (as specified). FLAG:** this is
   the one place most-specific-wins is weaker than it may look from the
   surface; the owner should confirm this trade explicitly.

4. **Superclasses and diamonds under overlap — no conflict, one obligation.**
   Could most-specific selection fight C2? Only if sub-evidence were resolved
   at a different goal than top-level evidence. The rule that prevents it:
   supers and instance contexts are discharged **at the construction goal's
   instantiation** (§3 `inst`, §2 "uniformity"), so a general `C`-instance
   constructed at a ground goal carries the *specific* `D`-super-dict for
   that ground type, and both arms of a superclass diamond resolve `B` through
   the same judgment at the same types, yielding `≡` evidence (C1+C3). The
   tempting-but-wrong implementation is pre-resolving a polymorphic
   instance's supers once, against its general head, at declaration — that
   turns every ground construction into a C2 violation under overlap. (At a
   *rigid-variable* construction goal the super-dict is the general one, by
   point 3 — consistently with what top-level resolution at that same goal
   would produce, so uniformity is preserved there too.)
   The declaration check §3 W-super is **entailment**, not that pre-resolution: it
   asks whether `Q` entails the context of the super instance the head selects with
   its variables rigid, and builds nothing. Super dictionaries are still resolved at
   the construction goal. So a goal can select a more specific super instance
   than the one the declaration saw, whose context W-super never checked
   (`impl Sup (Box (Two a)) requires Show2 a` beside `impl Sup (Box a)` and
   `impl Sub (Box a)`, at `Sub (Box (Two x))`). That context is carried to the
   binder that reduces the goal (§3 R-SUPER-CARRY): at a ground goal it is checked
   beside the goal and rejected there
   (`test/dict_fixtures/requires-super-overlap-context-rejected.mdk`); a generalizing
   or local binder quantifies it, and a signed or impl-body binder must declare it
   (`test/dict_fixtures/requires-super-carried-*.mdk`). And a generalizing binder
   reduces the goal only when every instantiation selects the same super instances
   (point 3's R-STABLE, its super half): otherwise the goal is kept as written and
   each use builds its supers at its own instantiation
   (`test/dict_fixtures/requires-super-selection-*.mdk`).

5. **Program impls are compared with the prelude's impls.** `IE` contains the
   prelude's instances, and C1 applies to them like any others: a program impl
   α-equal to a prelude impl (`impl Display String`, `impl Mappable List`,
   `impl Eq (Array a)`) leaves a goal with two `⊑`-minimal elements and is a hard
   `T-CONFLICTING-IMPL` at the program's impl on every verb. The prelude cannot be
   edited, so the remedy is a newtype carrying the program's impl. A program impl
   strictly more specific than a prelude impl is coherent and wins
   (`test/dict_fixtures/s6-1-prelude-more-specific-impl-wins.mdk`); the rejects are
   `test/dict_fixtures/s6-1-prelude-*-impl-rejected.mdk`. Pairs of prelude impls are
   never reported.

### 6.2 Scheduling, and when `inst` may commit

§3 requires selection to be a function of `(IE, CE, P, π)` and of nothing else —
*"never of search order, declaration order, or resolution position"*. An
implementation that elaborates a program in pieces therefore owes a statement of
**when** each piece's goals are decided: a commitment taken before a goal's type is
final is a commitment taken at a different `π` than the one the program means, and
"which piece I was in when I committed" is precisely a resolution position. This
subsection is that schedule. It fixes the semantics; how many passes realize it is
an implementation matter.

- **T1 — Binding groups.** Bindings are partitioned into **groups**. A group is a
  strongly-connected component of the reference graph over the bindings of **one
  module**: a mutually-recursive set is one group (`gen-rec` gives it one shared
  `λd̄.` prefix over the whole group); a non-recursive binding is a group of one.
  Groups are elaborated in a topological order of that graph, dependencies first, and
  modules in the loader's own dependency-first order — so the whole graph's group
  order is the concatenation. That order exists, and no group can reference a later
  group: within a module, a reference from an earlier group to a later one would put
  both in the same SCC; across modules, an import cycle is rejected by the loader, so
  **no group ever spans two modules**.

  ⚠️ **The node set is every binding whose body is inferred, not just the ones that
  look like a dependency graph's nodes.** `impl` method bodies, class default bodies,
  and any other body the elaborator visits are bindings under T1, and a schedule that
  enumerates only top-level function definitions has silently left them unscheduled —
  which reads as "they work" for exactly as long as something else happens to infer
  them at a point where the schedule's guarantees happen to hold.

- **T2 — What a later group may observe of an earlier one.** A later group observes
  an earlier group's **scheme**: its quantifiers, its principal context (`P'` for
  `gen`, `Q_sig` for `gen-sig`), and the arity and order of its dictionary parameters
  (§8 I1). It observes **nothing else** — not which instance any goal inside the
  earlier group resolved to, not any evidence value, not any route. This is what
  makes `var` at a use site a *fresh* application of §3 (§8 I3) rather than a lookup
  of somebody else's answer, and it is why two use sites of one binding may legally
  receive different evidence.

  One consequence must be stated rather than left to be discovered: for a
  **non-generalized** (value-restricted) binding the "scheme" a later group observes
  is a monotype containing **live metavariables**, physically shared with the
  observer. A later group **of the same module** can therefore *ground* an earlier group's
  type. That is not a leak — it is the ordinary meaning of a monomorphic binding — but it
  is exactly the channel T3 and T4 exist to regulate. The channel closes with the module:
  a type variable still open there in the type or context of an exported binding is
  `T-EXPORT-OPEN-TYPE` (`HM-CORE-SEMANTICS.md` §1, clause 6), so no importer observes one.
  A private binding may keep one, which only the module's test sibling can still ground.

- **T3 — Generalization is final per group; `inst` is not.** `gen`/`gen-rec`/`gen-sig`
  fire when a group finishes, and the scheme they produce is final. `inst` is
  different. It may fire on a goal only when that goal is **closed**: every variable
  in `π` is either quantified by the scheme just produced (so no later unification
  can reach it) or already ground. The goals of a **non-generalized** binding are not
  closed at their group's end, by T2's last paragraph — so committing them there
  would make instance selection a function of where a group boundary happened to
  fall, which §3 forbids in as many words.
  A goal over a variable the scheme just produced quantifies is closed but is not
  decided by `inst` there: it enters the scheme's `P'`. `gen` reduces it through the
  instance it matches, and puts that instance's context in `P'` instead, exactly when
  every other instance head that unifies with it is ⊒ the matching one (§6.1.3);
  otherwise `P'` holds the goal as written and each use decides it at its own
  instantiation. A goal over a rigid (declared) variable commits where it stands
  (§6.1.3).

- **T4 — Quiescence.** Route resolution, `inst` commitment for goals not closed at
  their group's end, and numeric-literal defaulting for the same (§6.3) run as
  **post-passes at the quiescence of the module the goal arose in** — after every
  group of that module has been inferred, in one pass, in one written order. At
  quiescence every metavariable that anything in the module can determine has been
  determined, so the goal `inst` sees is the goal the module means. A goal still not
  closed at quiescence is undetermined by its module, and it is
  **rejected as ambiguous** — never committed to a default instance, never left
  to an engine to pick, and never left for a later module to determine (T5). A *default instance* here means one of several: a goal of
  any arity with exactly one unifying instance is determined, not defaulted
  (§3, "Determination by the one unifying instance").

  Note what quiescence is *not* waiting for. `IE` and `CE` are assembled once, before
  any body is elaborated, and do not grow during elaboration (§8 I2), and a goal is
  answered from the closure of the module it arose in whenever it is answered (§8
  I5) — so the only thing that changes between a group's end and quiescence is
  **the goal**. If the candidate set could still grow, deferring would be a second,
  independent order-dependence rather than a cure for the first.

  🚨 **Normative migration constraint: T4 MUST NOT be implemented before I5.** This is
  not advice about ordering work, it is a condition on T4's soundness. While candidacy
  is still assembled incrementally — the topological-prefix behaviour §11's I5 row
  records — deferring some goals to quiescence puts **two different candidate sets in
  one program**: a closed goal commits at its group's end against the prefix visible
  *then*, while a deferred goal resolves against the whole accumulation. Two goals in
  the same program would then be answered from different instance environments, which
  is a C4 violation outright and a C3 violation in effect — and, unlike the
  order-dependence T4 exists to cure, this one would be **created by the deferral
  itself**. An implementation that lands T4 first has made the problem worse in the
  name of fixing it.

- **T5 — The module boundary freezes.** When a module closes, any of its goals
  still carrying a free metavariable is rejected as ambiguous, so commitment is only
  ever taken on a closed goal and a later module never determines an earlier
  module's goal. `cell = Ref None` with `shown u = display !cell` is accepted when
  the same module grounds `cell` (`cell := Some 1`) and rejected when only an importing
  module does (`test/dict_fixtures/s6-2-t5-later-module-does-not-determine`). Where an
  exported binding holds the goal's variable, that binding's `T-EXPORT-OPEN-TYPE` is the
  one report, and the goals on the variable are not reported again
  (`test/dict_fixtures/s6-2-t5-later-module-grounds-no-impl`,
  `test/dict_fixtures/s6-2-t5-later-module-grounds-literal`); otherwise the goal is
  `T-AMBIGUOUS-INSTANCE`.

  This clause read the other way until 2026-11-17: quiescence was the whole graph's
  and the module-boundary freeze was the rejected alternative, on the grounds that it
  narrows the language and makes module partitioning significant. Two things
  settled it. The elaboration of a module must be a function of the module and its
  imports, or a module cannot be elaborated once and reused in another program
  (T6); and §8 I5 already makes the module the unit that decides which instances a
  goal sees, so partitioning is significant to instance resolution with or without
  this clause. OCaml rejects a non-generalized variable left at the end of a
  compilation unit, and Haskell settles a restricted binding's type within its
  module. The fixture above was already rejected before the clause changed; whether
  every shape is, is §11's T3/T4 row.

- **T6 — What T5 buys.** The elaboration of a module is a function of the module and
  its imports: its instance environment is its import closure (§8 I5) and its goals
  are closed or rejected when it closes (T5). A module can therefore be elaborated
  once and the result reused in every program that loads it. Every *closed* goal —
  which is every goal of every generalized binding, and every ground goal — commits
  where it stands, at its own elaboration site, per §6.1.3.

  ⚠️ **T4 is not retroactive re-elaboration, and that distinction is the whole of why
  it is compatible with §6.1.3.** §6.1.3 refuses to *re-resolve* a goal already
  discharged at a rigid or generalizable variable, when a later instantiation would
  make a more specific instance match. T4 re-resolves nothing: a non-closed goal is
  discharged **exactly once**, at the one type its module gives it, later than a
  naive schedule would have. Reading T4 as licence to revisit a settled commitment
  reinstates alternative (ii) and is not what it says.

- **T4 implemented: one rule for an open goal (R-SC3, 2026-10-08).** A goal still
  open at quiescence that two or more instances can reach, with no stable minimum
  (one that matches the goal as it stands and is ⊑ every other candidate), is
  `T-AMBIGUOUS-INSTANCE` on every verb, located at the goal. It applies however the
  goal was posed, by a constrained call or by a method occurrence, and wherever it is
  met. A `requires` prerequisite of the instance an open goal selects is a goal of the
  same boundary, posed at its parent's site: `[] == []` selects `impl Eq (List a)
  requires Eq a`, and its prerequisite `Eq ?a`, which nothing binds and two or more
  instances reach, is `T-AMBIGUOUS-INSTANCE` at the `==`
  (`test/dict_fixtures/undetermined-nested-requires-goal.mdk`,
  `test/dict_fixtures/undetermined-nested-requires-goal-deep.mdk`). A prerequisite is
  judged, never determined: its open siblings refute no candidate, so a commit through
  it could choose an instance no sibling is met by. When the one instance an open
  goal reaches unifies with it without matching it as it stands (`B ?a` under
  `impl B (List b)`), its prerequisites are posed under that unifier, uncommitted:
  `C ?b` stands for the element of `?a`, so it is posed only when every goal
  variable the unifier binds is one this boundary judges. A goal whose variable a
  scheme quantifies leaves them to its caller, which poses them on its own
  variables. A goal on a live variable is walked at quiescence with its own verdict:
  `fa !cell` under `impl A (Option a) requires B a`, with `cell = Ref None` grounded
  by a later `cell := Some [True]`, selects `C Bool`, while a `cell` nothing grounds
  leaves `C ?b` ambiguous (`test/dict_fixtures/undetermined-nested-prerequisite-none.mdk`,
  `test/run_check_agreement_fixtures/accept_3941_nested_prerequisite_live_grounded.mdk`).
  The no-unique-minimum arm of `pickMostSpecificEntry` (`reportOverlapForIface`)
  rejects an open goal exactly as it rejects a closed one: every candidate there
  MATCHES the goal, and a match survives every later binding of the goal's
  variables, so the goal is as ambiguous at quiescence as at the selector. A boundary
  judges a goal only when it has a variable nothing outside the boundary can bind —
  not held rigid, not quantified by a scheme, and not in the type of a non-generalized
  member (T2's live metavariables, which a later group may still ground); a goal on
  such a member's variable waits for quiescence. Nothing commits by declaration order.
  The open half of the `s6-2-t{3,4}` pair (`test/dict_fixtures/s6-2-t4-open-goal-deferred.mdk`)
  is rejected at its goal, like its closed sibling.

### 6.3 Defaulting for numeric literals

An integer literal elaborates as a `Num`-constrained value, so a program with no
other constraint on a literal's type poses a goal `Num ?a` with `?a` undetermined.
Rejecting every such program is unusable, so the language **defaults** the variable.
Defaulting is a *solving* step, not an inference step, and it owes three statements:
where it sits, which variables it may touch, and what it is not allowed to do.

- **D1 — Placement.** Defaulting is the **third step of the settle sequence** at the
  boundary it runs at. At a top-level group's close (§3 "When") the group's goals are
  improved and determined first, so a goal whose one instance fixes a variable leaves
  nothing to default there; then the candidates D3 admits are defaulted; then
  improvement and determination run once more over the goals defaulting changed. A
  method body's close (§3 "Inside a method body") runs the same sequence over the
  body's goals, the instance head's and the declared signature's variables held
  rigid: improvement and determination, then body-local defaulting of the `Num`
  roots that neither the head nor a declared method dictionary carries, then
  improvement and determination once more. A candidate D3 clause 3 withholds is
  left to that last improvement and determination. A
  local `let` or `where` component runs the same sequence at its own close, before its
  goals reach the enclosing group's. Which variables each boundary may touch is D3's: at a top-level group and
  a local `let`, a variable of a member's type that a goal connects to an argument is
  withheld (D3 clause 2), and at a local `let` an enclosing binder's variable counts
  as an argument; a `where` component defaults nothing itself: a variable inside an
  arrow of a member's type is the member's, and every other one is handed to the
  enclosing boundary (D3).
  Defaulting therefore runs:
  * **after** the boundary's bodies are inferred — nothing later can constrain the
    variable *through the body*;
  * **before** generalization at that boundary — a defaulted variable must not be
    quantified, or the choice becomes per-use rather than per-literal;
  * **before** any check that rejects on an undetermined variable: the ambiguity
    rejection of §6.2 T4, and the obligation checks of §4 `var`.

  The third is normative, not tidiness. Run in the other order, a program whose only
  problem is an undefaulted literal is reported as an *interface ambiguity* — a
  diagnostic about a rule the program did not break, pointing at machinery the author
  never used.

  ⚠️ **"The boundary it runs at" is plural, and reconciling that with §6.2 T4 is part
  of the rule, not a loose end.** A candidate variable the boundary **closes** — one
  it is about to quantify, or one nothing outside it can reach — is defaulted **at
  that boundary**, before it generalizes. A candidate variable that survives its
  boundary as a live metavariable (§6.2 T2's non-generalized case) has not had its
  last chance yet: something later may still ground it, and defaulting early would
  pre-empt a determination the program actually makes. It is therefore defaulted **at
  quiescence** (T4), under this same D1 ordering relative to the checks that run
  there. Read either half alone and D1 and T4 look like two different placements. They
  are one rule — *default at the last point that can still determine the variable* —
  applied at the two points where "last" can fall.

- **D2 — Defaulting never discharges.** Defaulting **substitutes**: it makes `?a`
  ground, and does nothing else. Every predicate on that variable — including `Num`
  itself — is afterwards checked exactly as it would have been had the program
  written the type out. A defaulted variable carrying a predicate the default does
  not satisfy yields a **rejected** program, never a silently accepted one. An
  implementation that treats a defaulted variable's obligations as already discharged
  has turned a convenience into a soundness hole.

- **D3 — Which variables (the taint rule).** A variable is a defaulting **candidate**
  iff
  1. some predicate on it is `Num`, **and**
  2. **no channel that outlives the boundary can determine it.**

  Clause 2 is the substantive half, and it must be stated **by channel**, not by
  syntactic position, because the available channels differ by binder kind. The
  channels are: an **argument** the caller supplies, closed under connection (below);
  the binding's own **result**, when the binding's type is a *declared* scheme
  somebody else instantiates, or when signed members of its recursive group that use it
  are still to be inferred (`HM-CORE-SEMANTICS.md` §5), a channel that closes with the
  group (`settleAwaited`;
  `test/dict_fixtures/recursive-group-awaited-value-defaults.mdk`); and a
  **dictionary** — an abstracted `d̄` (§4 `gen`), the method dictionary of an
  `impl`-method body, or the matcher `φ` of the instance head that body is checked at
  (§3 `inst`) — each of which lets a caller or a construction goal choose the
  variable.

  **The argument channel is closed under connection.** It reaches every variable in an
  argument position of a member's type, and every variable of a member's type that the
  boundary's goals connect to one, where two variables are connected when one goal
  mentions both, transitively. At a mutually recursive group an argument position of one
  member is a channel only for a variable that the type of **every** member mentions:
  the group shares one `λd̄.` prefix (§4 `gen-rec`), and a member whose own type lacks the
  variable has no caller that could supply a dictionary at it. In
  `wideR n = nar 0; nar n = let k = (x => wideR x) in 1`, `nar`'s argument is in no type
  `wideR` has, so the literal defaults and `nar : Int -> Int`; in
  `down x n = x + 1 :: up x (n - 1)` beside such an `up`, `x` is in both types and stays
  the caller's (`test/dict_fixtures/d3-group-variable-missing-from-member.mdk`). A `where`
  component reads its members the same way. `dbl b = get b + get b` poses `Get b e` and `Num e`; `e`
  is in `dbl`'s type and `Get b e` connects it to the argument `b`, so the caller's `b`
  determines it and it is not a candidate: `dbl : (Get a b, Num b) => a -> b`, and
  `dbl (Box 1.5)` fixes `e := Float` through the one instance `Get (Box a) a`
  (`test/dict_fixtures/connect-result-top-level.mdk`; the block-`let`, `let … in` and
  `where` spellings are `test/dict_fixtures/connect-result-block-let.mdk`,
  `test/dict_fixtures/connect-result-let-in.mdk` and
  `test/dict_fixtures/connect-result-where.mdk`). A variable in no member's type has
  no channel even when a goal connects it to an argument, and is a candidate:
  `f x = ix x 0` poses `Ix a k` and `Num k`, and `k` defaults
  (`test/dict_fixtures/connect-outside-type-defaults.mdk`,
  `test/dict_fixtures/connect-outside-type-rejected.mdk`). At a local `let` or `where`
  component the free environment is part of the argument channel: a variable of an
  enclosing binder seeds the connection as an argument does, since that binder's
  boundary, and its callers, still determine it. In `g v = let s = v[0] + v[1]` the
  element `e` of `Index c k e` is in `s`'s type and connected to `v`'s `c`, so the
  `let` leaves it to `g`; `g : (Index a Int b, Num b) => a -> b`, the scheme of the
  `let`-free body (`test/dict_fixtures/default-guard-let-tied-to-enclosing-arg.mdk`).
  A variable the goals of a local `let` or `where` component mention and no type of its
  members does (the keys here) is no scheme's and no caller's, so the binding hands it
  to the enclosing boundary, a `Num` that a constrained callee's use poses included
  (`test/dict_fixtures/where-literal-through-constrained-callee.mdk`), which
  determines before it defaults: `hit = input[pos] == 13` over `Bytes` compares at
  `U8` in either spelling
  (`test/dict_fixtures/determine-bytes-index-literal-let.mdk`,
  `test/dict_fixtures/determine-bytes-index-literal-where.mdk`). Inside an impl body the
  enclosing boundary is the method body
  (`test/dict_fixtures/default-guard-let-in-body-ownership-gap.mdk`). A `where`
  component hands over as well a numeral its values hold outside any function: in
  `scale = 100`, or beside the function in `p = (100, x => x)`, the numeral keeps one
  type, which a sibling or the enclosing body fixes and the enclosing boundary
  otherwise defaults, while the rest of the value generalizes
  (`test/dict_fixtures/g2-literal-is-a-value.mdk`,
  `test/dict_fixtures/d3-where-value-numeral-shared-rejected.mdk`). A recursive `where`
  component also hands over a variable that some member's type has, another's lacks and
  a goal of any interface mentions, unless the goals join it to every member's type
  (§4.1 G5): a member they do not join it to has no use that could supply the
  dictionary, so the enclosing boundary determines, defaults or rejects it
  (`test/dict_fixtures/where-group-partial-variable-determined.mdk`,
  `test/dict_fixtures/where-group-partial-variable-ambiguous.mdk`). One no goal mentions
  takes no dictionary and generalizes
  (`test/dict_fixtures/where-group-partial-variable-unconstrained.mdk`). Connection excludes a
  variable from defaulting only. Improvement and determination (§3) still treat it as
  the boundary's own, so the one instance whose head unifies with a goal may bind it
  there (`wrap y = pick [y] []` still generalizes to `a -> List a`).

  🚨 **Clause 2's dictionary channel is evaluated as the channels stand BEFORE
  generalization, and that is a resolution of a circularity, not a refinement.** At a
  binding whose type is *inferred*, whether it abstracts a `d̄` at all is an **output**
  of `gen` — which D1 orders *after* the test that would consult it. Read naively,
  clause 2 asks a question whose answer does not exist yet. The rule is therefore:
  **only a `d̄` that exists independently of this boundary's generalization decision is
  a channel** — a `gen-sig` binding's declared `d̄_sig`, an `impl`-method body's method
  dictionary, the matcher `φ` of the instance head it is checked at. A dictionary
  parameter that generalization *would* mint for this very binding is **not** a
  channel, because the whole point of defaulting is to decide, first, whether there is
  anything left to generalize over.

  Two consequences fall out. The first is the direct application of that resolution,
  and it is a **flagged design choice only in which direction the circularity is cut**:
  * **At a binding whose type is inferred and about to be generalized, result position
    is NOT a determination channel.** `let n = 1` grounds; it does not generalize to
    `∀a. Num a ⇒ a`. This is a deliberate monomorphism-for-`Num` restriction — the
    same trade Haskell's monomorphism restriction and `default` declaration make.
    *Alternative:* generalize, and let each use choose. **Rejected here**, because it
    makes the representation of the literal `1`, and hence which `Num` impl runs, a
    property of the *use site* rather than of the literal — the very
    position-dependence this rule exists to remove.
    ⚠️ **Cross-reference §4.1 G4, which reads as a contradiction of this bullet and is
    not one.** G4 says a local binding's own predicates are abstracted on it and
    discharged per use site — which for `let n = 1` would mean a `Num` dictionary
    parameter and a per-use choice, exactly what this bullet forbids. They reconcile
    **only through D1's ordering**: defaulting runs *before* generalization, so by the
    time G4's partition is computed there is no `Num` predicate left on that variable
    to abstract. Without D1's ordering the two clauses genuinely conflict, and the
    conflict becomes reachable the moment locals are dict-abstracted at all (§11 G1 —
    landed under #1082). #1082 landed under D1's ordering, not alongside it: defaulting
    still runs before `registerLocalAbs` abstracts a local's residual predicates, so
    `let n = 1` still grounds and never mints a spurious `Num` dictionary parameter.
  * **At an `impl`-method body, result position IS a determination channel**, because
    both the method's declared scheme and the instance head are instantiated by
    somebody else. `empty : a` at `impl Monoid (Acc b)` has its `b` chosen by the goal
    `Monoid (Acc Float)`; grounding it inside the impl would monomorphise a variable
    the construction site had already fixed.

  ⚠️ These two are not in tension, and the difference is **not** "result position
  behaves differently in two places". In the first case the variable belongs to a
  type this binder is about to **quantify**; in the second it belongs to a scheme
  somebody else **instantiates**. It is one rule — *no surviving channel* — read
  against two different sets of channels.

  The instance-head arm is enforced for numeric obligations by root identity, not by
  protecting every root merely because an impl head exists. An impl body intersects
  its `Num`-constrained roots with the roots carried by the head and its declared
  method dictionaries. A surviving head root must then be justified by the impl's own
  `requires` clause; `empty = MkAcc 0` under `impl Monoid (Acc b)` is rejected with a
  source diagnostic until the impl declares `requires Num b`. Roots outside that
  intersection remain body-local and default normally. This is the numeric case of
  §3 W3-inst, which states the rule for every predicate on a head variable and for
  pinning one.

  **Clause 3 — joint consistency at defaulting.** A candidate `v` is grounded to its
  default only if every goal `g` of the boundary's window that is in scope passes.
  `g` is in scope when its arity is two or more, it mentions `v`, and it mentioned
  at least two distinct variables when the boundary began defaulting; that set is
  taken once per boundary, so the outcome does not depend on the order candidates
  are visited in. `g` passes when, after `v := Int`, some instance head unifies with
  it or a given does, the boundary's rigid set held rigid and the instance's
  variables fresh; or when it was already unsatisfiable before the substitution,
  since withholding `v` could not help it. The rigid set is only what the boundary
  must hold for every instantiation: a top-level group's declared signature
  variables (an argument-position variable is the caller's to choose, so for
  satisfiability it is not held); an impl or default method body's head and
  declared-signature variables; and, at a local `let` or `where` component, every
  goal variable of an enclosing binder. A candidate clause 3 withholds stays open
  for the improvement and determination that follow (D1); it is never tried at
  another default type, since that would turn an ambiguity into a value chosen by
  the order of defaults. In `report v = debug (v[0] + v[1])` at
  `impl Report (Array a)`, beside a second instance `Index (Array a) Float a`, the
  key defaults to `Int`, and grounding the element `e` would leave
  `Index (Array a) Int Int`, which no head unifies with while `a` is held; so `e`
  is withheld, and the second determination fixes `e = a`
  (`test/dict_fixtures/body-settle-3809-float-key.mdk`). A goal on a withheld
  variable that determination still leaves open is rejected (§3 "Reject"), unless
  the group's schemes quantify the variable (§4.1 G5). The clause runs at the four boundaries that default: a top-level group, a local `let`,
  a method body, and a closed `test` or property body. A
  `test` or property body settles as a method body does (`settleClosedBody`):
  improvement and determination, defaulting under this clause, improvement and
  determination once more, then the verdict on what stays open. A variable below
  the body's level (a property parameter, a value-restricted outer binding) is
  held rigid there and judged by the binder it belongs to.

- **D4 — Scope, and the level discipline.** Defaulting, and the ambiguity check that
  follows it, are scoped to the variables the boundary **owns**. A variable belonging
  to an inner binder that has already generalized and been checked must not be
  defaulted or reported here — its obligation merely leaks into this boundary's
  window. A variable belonging to an **enclosing** binder must not be defaulted here
  either, since that binder still has channels open. Expressing "belongs to this
  boundary" requires the boundary to have a **level** — the ordinary Hindley–Milner
  binding level, entered before its bodies and exited before defaulting — because
  "this boundary's obligations" and "this boundary's variables" are different sets
  and only the level distinguishes them. A boundary with no level discipline can
  state the first half of D4 and not the second, and therefore cannot host the
  ambiguity check at all. **#564** records that prerequisite for the `impl`-method
  body boundary, and #564 closes against this clause.

---

## 7. Core operational semantics and the single-evaluator law

The core language is the source minus predicates, plus: dictionary records
(§2), evidence abstraction `λ(d:π). e'` and application `e' e`, field
projection `methods(e).m` / `supers(e).D`. Dictionaries are
**ordinary values**; there is nothing class-specific in the core's evaluation
rules.

```
(proj)   methods(DictC{…, m ↦ v, …}).m  ⟶  v
(papp)   (λ(d:π). e') V                  ⟶  e'[d ↦ V]
```

**The single-evaluator law.** *All dispatch is resolved during elaboration
(§3–§5). The core evaluator makes no dispatch decision; it only constructs,
projects, and applies dictionary values.* Consequently:

- Any concrete evaluator (a tree-walker, a native code emitter) is a *refinement
  of one core semantics*. Two evaluators may differ in representation and speed
  but must agree, value-for-value, on every elaborated core program.
- A dispatch decision taken at evaluation time (e.g. selecting an impl by
  inspecting a runtime tag *instead of* projecting a statically-built
  dictionary) is admissible **only** as an optimization that provably refines
  `(method)` under §5's side condition, and must be applied **identically** by
  every evaluator. A fork in which one evaluator threads dictionaries and
  another decides by argument tag is, by this law, two different semantics — a
  spec violation, even if they happen to agree on tested programs.

Most-specific selection is part of elaboration, hence inside this law:
`min⊑` (§3) is computed once, statically, and its result is frozen into the
elaborated core. No evaluator, backend, or optimization level may re-derive,
re-order, or approximate it — an overlapping-instance program on which the
engines disagree (as in #203, where the tree-walker, the Core-IR interpreter,
and native at different opt levels each did something different) is by this
law a spec violation of exactly the same kind as an eval-vs-emit dispatch
fork, regardless of which engine happens to print the intended value.

**A method defined without parameters** (`tick = counter ()`), supplied or
inherited, is a function of its dictionary and of nothing else, as a constrained
nullary binding is (`docs/spec/language-design.md` I6). Each evaluation of an
occurrence runs the body once, and the value it returns is an ordinary value:

- an argument or a monomorphic `let` right-hand side is evaluated once, so
  `map tick xs` runs the body once, however long `xs` is;
- the head of an application is evaluated by that application, so `tick 1` runs the
  body at each call, after the arguments;
- a `let` or a top-level name that abstracts a dictionary (`let f = tick` with no
  annotation) runs the body at each use (§4.1 G3);
- a top-level value (`each = map tick`) runs it when the value initialises (I1).

No instance keeps a shared cell for such a method, whether or not it has a `requires`.
An evaluator that evaluates an occurrence once more, once less, or later than this
breaks the law when the body allocates a cell, panics or performs an effect
(`test/engine_fixtures/nullary_method_per_occurrence.mdk`,
`test/engine_fixtures/nullary_method_per_occurrence_xmod.mdk`).

This law is the formal statement of the unification the implementation has been
moving toward: elaboration is the *only* place dispatch is decided, and the
evaluators are interchangeable refinements.

### 7.1 Driver unimodality: a single file is a 1-module graph

The single-evaluator law fixes that dispatch is decided **in elaboration** and
nowhere else. It is silent on how many *elaborations* there are, and that silence has
been read as licence for two — a whole-program "flat" path for a single file, and a
per-module path for a graph. It is not.

- **U1 — The unit of elaboration is a module graph.** A single source file is the
  module graph with exactly one node, its import set being empty. The prelude is a
  node like any other (`SHADOW-SEMANTICS.md` S1: *"the PRELUDE IS A MODULE"*, whose
  own bodies are therefore not in the user's shadow scope). There is no smaller unit
  of elaboration and no second mode.

- **U2 — No clause may be conditioned on the number of modules.** Every rule in this
  document holds of a 1-node graph by holding of graphs; none of them may be
  restated, relaxed, or re-ordered for the degenerate case. Any observable difference
  between elaborating a program as a single file and elaborating it as the 1-node
  graph containing it is a **defect**, not a configuration — by §7 the two *are* two
  elaborations, and two elaborations that can disagree about a dispatch decision are
  two semantics, which is the same violation as an eval-vs-emit fork.

  The two rules that make the degenerate case non-trivial, and that a flat path
  therefore has to re-derive rather than inherit, are worth naming: **§6.2 T1**'s
  group order is over one unit either way, but **C4/§8 I5**'s instance environment and
  **SHADOW S1**'s per-module shadow scoping both quantify over *modules*, and a path
  that flattens the prelude into the user's program has erased the boundary both of
  them are stated against.

**The place someone will push back, and what U2 actually says about it.** The doctest
runner splits on whether the file under test has imports (`driveAll`,
`compiler/tools/test_cmd.mdk`, on `hasUseDecls`), and the split is deliberate
and documented. It is **not** a second elaboration mode — the no-import file goes
through the degenerate 1-module list `[(rootId, decls)]`, and every arm reaches
`elaborateModules` (the doctest arm via the wrapper `elaborateOneFacts`). So U2 is
not violated by the split *as a driver choice*. What the split carries is a residual
**flatten**: the prelude is concatenated into the user's declaration list rather than
being a node of the graph, which is why the no-import arm must first compute
`livePrelude` (the tools verbs and the typed emit oracles use the whole core; only the oracle entries that evaluate one flat declaration list still drop shadowed core names, via `eval.dropShadowed`) and why it
needs a guard on the file's module id (`livePreludeOf`, `compiler/tools/test_trees.mdk`)
to avoid double-declaring everything when the file under test *is* the prelude. Under **U1** the prelude is a node like any other,
so a genuine 2-node graph needs neither the pre-drop nor the guard — SHADOW S1's
per-module scoping already answers the question they exist to work around. **Those two
are defects of the flatten, not legitimate 1-module behaviour**, and U2 is what makes
that judgement rather than leaving it to taste.

**A module's name does not depend on how it was reached.** One file has one id in every
load: as a single test target (`singleRootId`, `compiler/tools/test_trees.mdk`), as the
entry of a graph load (`mintEntry`, `compiler/driver/module_mint.mdk`) and as another module's
import (`mintImported`), so a declaration carries one identity across a `medaka test
<dir>` process. The id depends on the file's realpath and the roots and dependencies of
its project, never on which module imported it or how the import was spelled. A file
whose realpath leaves every root (a symlinked directory) is the one exception, named by
its path below the root it is spelled under. Plain `moduleIdOfPath` (the first root) is
not that id: it diverges whenever the target sits below its own `medaka.toml`.

⚠️ **U1/U2 are clauses, not a description of the current state, and that difference
has already misled.** `archive/design/DRIVER-COLLAPSE-PLAN.md` records U1 as its own
governing invariant (*"the degenerate 1-module case automatically satisfies the flat
path's invariants"*) and carries the status **IMPLEMENTED**. It is not implemented: a
second mode is live, and its consumers are live production paths rather than
remnants (see the §11 row). U1 is what that plan was trying to state; its status line
is **superseded by this clause** and must not be read as evidence that U1 holds.

---

## 8. Identity, arity, and cross-module elaboration

Dictionary discipline is a property of **bindings**, and bindings have
module-qualified identity.

- **I1 — Evidence abstraction is keyed by binding identity.** The dictionary
  parameters a generalized binding abstracts (§4 `gen`) — their count, order,
  and predicates — are part of *that binding's* elaborated type, identified by
  its module-qualified name, never by its bare name. Two distinct bindings that
  share a surface name (different modules) have independent dictionary arities.
  Conflating them (keying arity by bare name) forces phantom dictionary
  parameters onto an unconstrained binding, whose use sites then under- or
  over-apply — a coherence and a type-preservation break at once.

- **I2 — One instance environment, read through the module's scope.** `IE`
  and `CE` are assembled once, across the whole import graph, before entailment
  runs, and do not grow during elaboration. A module reads `IE` through its
  import closure (I5). Instance lookup in `inst` uses qualified instance
  identity; method projection uses the resolved class. Import scoping of *names*
  does not change the *identity* of the evidence a predicate resolves to.

- **I3 — Evidence travels, it is not re-derived.** When a constrained binding
  crosses a module boundary, its callers discharge its residual predicates from
  *their* ambient `P` (§4 `var`); the binding itself does not re-resolve them.
  This keeps a single derivation per predicate-occurrence and preserves C2/C3
  across modules.

- **I4 — Identity is module-qualified in every namespace, and a collision surfaces at
  the USE site.** I1 states this for value bindings; it is a property of every
  declaration, and the rest of this document depends on the general form. Every
  declaration — **top-level** value binding, type constructor, type alias, data
  constructor, record and each of its fields, interface, and interface method — has an
  identity `(originModule, name)`, assigned once where it is declared. (A **local**
  binder needs an identity too, and `(originModule, name)` is not one for it: two
  `where` helpers spelled `g` in one module are distinct. Local binder identity is
  §4.1 G1's, and I4 does not attempt to give it.) Every occurrence is
  resolved to one such identity **before** entailment or elaboration runs, and all
  downstream keying is on the identity: dictionary arity and order (I1), instance
  lookup (I2), method schemes, record-field ownership, interface parameter kinds, and
  every cross-module table. A key that is a bare `String` name is, by this clause,
  not a key.

  Two modules **may** declare the same name. That is legal at both declarations, and
  it is never the declarations that are rejected — this is the Haskell/Rust model, and
  the reject-at-declaration alternative is not adopted. What is rejected is a **use
  site** at which the scoping rules yield no unique identity.

  Three qualifications, each of which changes the rule rather than decorating it:
  1. **Ambiguity is the *failure of the scoping rules* to produce a unique identity —
     not the mere existence of two.** Where scoping already selects (a same-module
     declaration over an import; the shadowing order of
     [`SHADOW-SEMANTICS.md`](SHADOW-SEMANTICS.md) S1–S9), there is no ambiguity and no
     diagnostic. Stated without this qualification, the rule would make every
     prelude-shadowing program ambiguous and would contradict SHADOW outright.
  2. **It applies only to occurrences resolved BY NAME.** A record-field selection
     `r.f` is resolved by the *type* of `r`, not by the spelling `f`, so two records
     in scope sharing a field name are not an ambiguous use — where the field's owner
     is determined, so is the field's identity. Record *construction* and record
     *patterns* name the record, and are ambiguous exactly when that name is.
  3. **Aliases stay transparent.** A `type` alias has an identity, used to resolve the
     occurrence; the type that occurrence *denotes* is the expansion, carrying the
     expansion's identities. Two distinct alias identities with the same expansion
     denote the same type. I4 is about resolution, not about type equality, and does
     not turn an alias into a nominal type.
     An instance head and context and an interface method's declared type, its context
     included, are read as their expansions, so an alias in any of them changes no
     instance, no prerequisite and no interface argument, in whichever module the
     instance or the method is used
     (`test/dict_fixtures/alias-in-instance-context/main.mdk`).

  🚧 **Open: effect labels.** Whether two same-named `effect` declarations in
  different modules are one capability or two is **not settled by this clause**, and
  is deliberately left open rather than decided in passing: the answer is a
  capability-semantics question (`EFFECTS-SEMANTICS.md` §7 — a label is a name in the
  host's grant vocabulary, and a manifest names labels) and not a dictionary one.
  Until it is settled, an implementation must not infer from I4 that effect labels are
  module-qualified.

- **I5 — Instance candidacy is the import closure.** For a goal `C τ̄` arising at
  a site in module `m`, `match(IE, C τ̄)` (§3) ranges over the instances declared
  in `reach(m)`: `m` itself, the prelude, and every module `m` imports,
  transitively. An instance's visibility annotation governs nothing here, and
  neither does the member list of an import: `import map` with no members binds
  no names and still puts `map` in `reach(m)`. Every question asked of `IE` on
  behalf of `m` reads this one set: the `⊑`-minimum for a goal, the `requires`
  and super goals of the selected instance, whether another head unifies
  (§6.1.3 R-STABLE), the one matching or unifying instance (§3 improvement and
  determination), and whether a super's instance exists at an `impl`
  declaration.

  Instance selection in a module is therefore a function of the module and its
  imports. Adding a module that `m` does not import cannot change which instance
  a goal of `m` selects, whether `m`'s goals are satisfiable, or the context
  inferred for one of its bindings. (§6.2 T6 records the one other way a module
  can depend on its importers: a goal T4 defers because nothing in `m`
  determines it. Such a goal is still answered from `reach(m)`.)

  - **I5.1 — The orphan rule.** `impl C t1 … tn` may be declared only in a module
    that declares `C` or declares a type constructor occurring anywhere in
    `t1 … tn` (after alias expansion). A type the compiler provides counts as
    declared in the prelude, except the sized integers and `Array`, which are the
    standard library's as a whole: a stdlib module may declare an impl for one
    (they sit in `u8` … `i64` and `array`) and a user module may not. Any other
    impl is rejected at its declaration (`T-ORPHAN-IMPL`). The rule is stated for users in
    `docs/spec/language-design.md` ("No Orphan Instances").
  - **I5.2 — Why the closure is enough (C4).** Let `G = C τ̄` be a closed goal
    arising in `m` and let instance `J`, declared in module `n`, match it. Every
    type constructor of `J`'s head occurs in `τ̄`, and `J`'s interface is `C`. By
    I5.1, `n` declares `C` or one of those constructors. A module can state a
    type only from declarations in its import closure, and can state `C` only by
    importing it, so `n ∈ reach(m)`. Every instance that matches `G` is in scope
    wherever `G` can be stated, so two modules that solve `G` select the same
    instance. The argument repeats for the selected instance's `requires` and
    super goals, which are closed goals over subterms of `τ̄`.

    The sized integers and `Array` are outside this argument. I5.1 lets any
    stdlib module declare an impl on one, so a matching instance can sit in a
    stdlib module that is not in `reach(m)`. The goal then has no instance
    (I5.3.3). A specific instance in one stdlib module below a general one in
    another would make a goal select by its imports; the stdlib declares no such
    pair, and a user module cannot declare either half.
  - **I5.3 — Where the scope is observable.** A goal that is not closed can
    unify with an instance whose head mentions a type declared downstream. Such
    an instance is outside the closure of the module the goal arises in, and
    does not count there:
    1. *R-STABLE at a generalizing binder.* A library binder's goal
       `Pretty (List a)` is reduced through `impl Pretty (List a)` although an
       importer declares `impl Pretty (List Color)`. The unsigned binder commits
       exactly as its signed twin does (§6.1.3); a goal `Pretty (List Color)`
       arising in the importer selects the importer's instance.
    2. *Determination and improvement.* A library goal `Conv Int ?b` with one
       unifying instance in the library's closure is determined by it; an
       importer's `impl Conv Int Color` neither makes it ambiguous nor changes
       it.
    3. *A compiler-provided type named without its home.* `U8` can be written in
       a module that does not import `u8`; a goal on it there has no instance,
       whatever the rest of the program imports.
  - **I5.4 — What stays whole-graph.** Two instances in modules that do not
    import each other can overlap without either being more specific
    (`impl C (Result TA b)` beside `impl C (Result a TB)`). The incomparability
    warning of §6.1 is a statement about the program and is computed over every
    instance in the loaded graph. A closed goal that both match is ambiguous by
    C1 in every module where it arises, since by I5.2 both instances are in scope
    there. A goal that is not closed commits by I5.3.1: `fa y = c (Result TA y)`
    in the first module reduces through the first instance and its twin `fb` in
    the second module through the second, so `fa TB` and `fb TA` would answer
    `C (Result TA TB)` differently in one program, and no goal site in either
    module sees the overlap. **Such a pair is therefore rejected, not warned
    about: two instances that overlap without either being more specific, in
    modules neither of which imports the other, are a `T-CONFLICTING-IMPL` error
    of the program that loads both**, whether or not any goal meets them. When
    one of the two modules imports the other, the pair stays the §6.1 warning:
    both instances are in the importing module's scope, and a closed goal
    matching both is reported there. This is the one legality rule that reads the
    whole program: each module checks alone, and the error belongs to the program
    that combines them. Conformance:
    `test/dict_fixtures/i5-scope-incomparable-overlap-unrelated-modules` (rejected)
    and `test/dict_fixtures/i5-scope-incomparable-overlap-importing-module`
    (accepted with the warning).

  I5 is about instances. Whether a bare name is a shadow is name scoping and is
  decided by `SHADOW-SEMANTICS.md` S1 over what the occurrence's module can
  name; the instance set S2 consults is the one this clause defines.

- **I6 — Heads that no declaration produced, and the empty origin.** I4 assigns an
  identity `(originModule, name)` to every *declaration*. Three heads this
  implementation constructs have **no declaration behind them**, and I4 as written is
  silent on all three. The silence is not harmless: it is precisely where the
  mechanical reading of I4 — *"stamp every type-constructor head with the module being
  elaborated"* — yields a wrong answer, and the three fail in three different
  directions. I6 pins them so that an implementation of I4 does not have to guess.

  1. **I6.1 — A head fabricated from a TYPE-PARAMETER name denotes a rigid type
     variable and carries NO I4 identity.** Where a signature elaborator meets a
     type-parameter spelling it cannot bind, this implementation reifies it as a
     nullary type constructor. Normatively that head denotes a **rigid type
     variable**, which is not a declaration: it MUST NOT be assigned an
     `(originModule, name)`; it MUST NOT compare equal to the identity of any
     declaration, including one whose surface spelling it happens to share; and it
     MUST NOT be usable as a key in any table I4 requires to be identity-keyed.
     Whether two such heads are the *same* variable is a question about **binders**,
     not about modules — same binder ⇒ same variable, different binders ⇒ different —
     and that is §4.1 **G1**'s local-binder identity, which I4 already declines to
     give. ⚠️ **The failure this rules out is of a different kind from the one I4
     rules out.** I4's *"a bare `String` name is not a key"* is about keying a
     declaration by a name that two modules may share. Here there is **no declaration
     to be right about**: a bare-spelling key promotes a type variable into a type
     constructor. Two reachable collisions follow — with an unrelated variable of the
     same spelling in another scope entirely, and with a **reserved internal tag**.
     ⚠️ **Collision with a user-declared type is a third case and it is NOT claimed
     here**: a type variable and a type constructor occupy disjoint surface
     spellings, so the two populations cannot meet *by source spelling* — the same
     input-side argument I6.2 (b) rests on. The clause is not weakened by that: the
     first two collisions are enough, and an implementation that cannot tell a
     fabricated head from a declared one has not implemented I4 however carefully it
     qualifies the declared ones.

  2. **I6.2 — A BUILTIN head has exactly ONE identity, shared by every module.**
     **Two conjuncts, checked in different places.** An implementation can satisfy
     one and not the other, so no verdict on I6.2 is meaningful unless it says
     *which*:
     - **(a) One type.** The tuple type constructors are part of the language, not
       declarations of any module: `(Int, Int)` written in two modules is **one
       type**, and `impl Bimappable (,)` in the prelude applies to every module's
       tuples. A builtin head's origin is a **reserved origin, distinct from every
       module identity**, and in particular it is *not* the module in which the
       occurrence is written.
     - **(b) Unforgeable.** No source file may produce a head carrying that reserved
       origin, other than through the surface syntax the language assigns to the
       builtin. **(b) is the soundness-bearing conjunct**: (a) only says that two
       writings of the builtin agree; (b) is what stops anything *else* joining
       them. A reserved origin that user text can name is not reserved.

     The representation of the reserved origin is A-1's to choose; the property is
     not.

     🚨 **(a) is the conjunct a mechanical I4 implementation breaks first, and it
     breaks it silently.** Stamping every type-constructor head with the module under
     elaboration makes two modules' `(Int, Int)` two distinct types, un-does the
     prelude's tuple instances for every module but the prelude, and produces
     no diagnostic that names tuples. Today (a) holds — for the very reason
     I4 fails, namely that the head is a bare program-global string with no origin at
     all. **It is therefore carried, not enforced**, and A-1 must preserve it
     deliberately rather than expect to inherit it.

     ⚠️ **A round-trip guard is a MITIGATION of (b)'s failure mode, never evidence
     for (b).** The internal spelling has *two meanings depending on which side of
     the pipeline it is on*: as a type-constructor payload it names the builtin;
     written back into source it re-parses as a type **variable**. The tree records
     the consequence itself — emitting the raw name would produce text that
     *"re-parses as a type VARIABLE and corrupts the impl head"*
     (`compiler/tools/printer.mdk:337`). One spelling, two meanings, and A-1 is
     about to make that spelling load-bearing. Evidence for (b) has to come from
     the **input** side (what a source file can construct), not from the output
     side (what the printer declines to emit).

  3. **I6.3 — The empty module id is NOT an identity, and must not become one.**
     Every declaration's origin is a **non-empty** module id. There is no "belongs to
     no module" case to encode: the prelude is a module (`SHADOW-SEMANTICS.md` S1,
     *"the PRELUDE IS A MODULE"*), and **a single file is the 1-node graph containing
     it** (§7.1 **U1**), so it has an origin like every other node. Where a
     population's origin is genuinely undecided today — the extern catalogue is
     parsed and threaded alongside the prelude rather than resolved as a named node —
     that is a gap for I4's implementation to close by **giving** it an origin, not a
     licence to leave the component empty. Consequently an identity whose module
     component is empty is **not well-formed**, and neither available reading of an
     empty component is licensed:
     - as an **identity**, `""` makes every declaration that carries it collide with
       every other one — the exact last-write-wins loss I4 exists to forbid, now
       concentrated on the builtin/prelude/single-file population;
     - as a **wildcard** that compares equal to anything, it makes two distinct
       declarations indistinguishable at a coherence or dispatch decision, which is a
       C1/C2 break rather than a naming one.

     Where an implementation writes `""` today it means *"origin not recorded"* — a
     **sentinel, not a value** — and the two are not interchangeable. An
     implementation of I4 must make the absent case **unrepresentable**: a **total,
     non-optional origin that every producer supplies**, which U1 says always
     exists.

     ⚠️ **An `Option`-shaped origin does NOT satisfy this, and must not be read into
     it.** It makes the absent case *representable, as `None`* — typed and explicit,
     which is a weaker and different property than absent — and it reinstates the
     prohibited behaviour verbatim: a cross-module predicate over `Some a` and
     `None` still has to decide, per call site, which of the two readings above
     applies. `None` meaning "origin not recorded" is `""` with a nicer type. If a
     producer cannot supply an origin, that is a **defect in the producer** — U1
     says every declaration sits in a module — not a licence to widen the type.

  **Corollary (I6.1 ∧ I6.3) — a rigid type variable must not be carried by the
  type-CONSTRUCTOR node at all.** Neither clause states this on its own; together
  they force it, and since it is a constraint on the *representation* rather than a
  matter of taste, it is stated here rather than left for an implementer to collide
  with. I6.1 says a fabricated head carries **no** identity. I6.3 says an identity's
  origin may not be absent, and that the absent case must be unrepresentable. If a
  rigid variable is still carried by the same node that carries a declared type
  constructor, then it *is* a head whose origin is absent — exactly the state I6.3
  forbids representing. The only resolution satisfying both is that a rigid variable
  is **a distinct constructor**, so that "carries no identity" is a structural fact
  about the node rather than an empty field on it. ⚠️ **This is the one place where
  two I6 clauses jointly pin the representation harder than either does alone**, and
  it lands on the first question A-1 has to answer. An implementation that keeps
  rigid variables in the type-constructor node can satisfy I6.1 or I6.3 but not
  both, and the conflict will surface as a per-call-site decision about an empty
  origin — which is the defect I6.3 exists to forbid.

- **I7 — An OPERATOR's class, and a numeric literal's class, are fixed by the language
  definition. They are not resolved by name, and no user declaration can capture
  them.** I4 gives an identity to every declaration and rules on occurrences; I6 rules
  on heads with no declaration behind them. A third population is governed by neither:
  the predicates this implementation **synthesizes** at an operator or a literal. `1 +
  1` demands `Num`, `x == y` demands `Eq`, `x < y` demands `Ord`, `xs ++ ys` demands
  `Semigroup` — and at none of those sites did the programmer write a class name.
  There is **no occurrence to resolve**, so I4's machinery does not reach them, and
  the mechanical reading (*"look the spelling up in whatever interface table is in
  scope"*) is the wrong answer rather than an under-specified one.

  **The rule.** For each operator and for the numeric literal, the class its
  synthesized predicate names is a **fixed constant of the language**, denoting the
  **prelude's** declaration of that class and carrying that declaration's I4 identity
  `(originModule = the prelude module, name)`. It is the same class in every module of
  every graph. An implementation MUST NOT determine it by looking up the class
  spelling in a table that any non-prelude declaration can write to, and MUST NOT
  determine it by resolving the operator to a method name and reading that method's
  class.

  The bindings are part of the language definition, not of any user's scope:

  | Surface | Synthesized predicate | Prelude method the elaboration uses |
  |---|---|---|
  | `+` `-` `*` `/` `%`, unary `-` | `Num τ` | `add` / `sub` / `mul` / `div` / `rem` / `negate` |
  | `==` `/=` | `Eq τ` | `eq` |
  | `<` `>` `<=` `>=` | `Ord τ` | `compare` and its derived methods |
  | `++` | `Semigroup τ` | `append` |
  | integer literal `n` | `Num τ` | `fromInt` |

  The `%` operator uses `rem`. For Int it is the remainder after division
  truncating toward zero; a nonzero result has the dividend's sign. For Float
  it retains the floating remainder behavior of `fmod`. Each custom Num
  implementation supplies `rem`; it has no generic default.

  Four qualifications, each of which changes the rule rather than decorating it:

  1. **This is an instance of I4's qualification 2, not an exception to I4.** That
     qualification already says the ambiguity rule *"applies only to occurrences
     resolved BY NAME"*, and gives `r.f` as the case where the spelling is not the
     resolution key. An operator is the stronger form of the same fact: the spelling
     is not merely not the key, **it is not present**. I7 therefore does not weaken
     I4's *"two modules may declare the same name"* — it says what the synthesized
     predicate denotes when neither module's name was written down.

  2. **A user MAY declare an interface spelled `Num`, `Eq`, `Ord` or `Semigroup`, and
     it is never rejected for that.** I4 states that the reject-at-declaration
     alternative is not adopted, and I7 does not reintroduce it by the back door. Such
     a declaration is an ordinary interface with its own I4 identity; users may
     `impl` it and call its methods by name. What it does **not** do is capture an
     operator: `1 + 1` in that same module still demands the *prelude's* `Num`. A
     program that wants the user's class must name it — by calling its methods, or by
     writing it in a signature — which is an occurrence resolved by name and therefore
     governed by I4 in the ordinary way.

  3. **The identity must be DERIVED from the prelude's own declarations, never
     invented.** The prelude is a module (§7.1 U1; `SHADOW-SEMANTICS.md` S1), its
     `interface` declarations carry I4 identities like any other, and those
     declarations are in hand wherever the operator predicates are synthesized. The
     implementation MUST read the identity off them. It MUST NOT fabricate an ambient
     module id for the prelude — that is the I6.3 failure in a different namespace,
     and it is unnecessary here because a real declaration exists to read.

  4. **Absent the prelude, there are no built-in classes and the operators impose no
     class constraint.** A driver elaborating without the prelude (a bare-HM
     configuration) has no `Num`/`Eq`/`Ord`/`Semigroup` declaration to denote, so the
     synthesized predicates are not merely undischarged — they are **not
     synthesized**. The gate an implementation tests before synthesizing MUST be *"is
     the PRELUDE's class present"*, answered from the prelude's declarations. It MUST
     NOT be *"is some interface named `Num` registered"*, which a user declaration can
     satisfy: that gate makes a user's class both the trigger for the obligation and,
     under a name-keyed lookup, its referent — the capture this clause forbids,
     reached through the gate instead of through the payload.

  ⚠️ **The failure this rules out is REACHABLE TODAY, and it is silent.** The
  numeric-literal path is the one place this implementation already anchors a built-in
  class by name — it elaborates a literal to a `fromInt` occurrence and resolves
  `fromInt` in the **user's term scope** — so any binding spelled `fromInt` re-anchors
  every numeric literal in the module. Measured on `adb789ca`: a file whose only
  addition is a top-level `fromInt : Int -> Float` typechecks at exit 0 and then
  `println (1 + 1)` prints **`2.0`** under the interpreter and **`2`** from the
  compiled binary — two engines, two answers, no diagnostic, on a program the
  implementation accepts. The binding need not be an interface method (a plain
  function does it), need not collide with any interface *name*, and need not be
  top-level (a `let` binder does it). This is why qualification 1 is stated as
  "not present" rather than "not the key": an implementation that anchors an
  operator's class by resolving *any* name — the class's or its method's — has
  already lost, and the literal path is the proof.

  ⚠️ **Do not read I7 as licence to skip the dictionary.** I7 fixes *which class* an
  operator demands; §5 still fixes how the demand is discharged. An operator whose
  predicate is satisfied by a user instance must dispatch through that instance's
  dictionary exactly as a method call does. An implementation that records the
  predicate, accepts the program, and then evaluates the operator by a primitive that
  only understands built-in representations satisfies I7's identity requirement while
  violating §5 and §9's type preservation — accepting a program it cannot run. That
  is a distinct defect from the one I7 rules out, and closing I7 does not close it.

- **I8 — Widening a SPELLING filter is not the same move as deciding a declaration BY
  spelling.** `methodScopeAt`'s member filter (`compiler/types/
  typecheck.mdk`) was widened to admit an INTERFACE-name import (`import zmodI.{IZ,
  zf}` witnesses `IZ`, not just a method name) because SHADOW-SEMANTICS S2-DECL clause
  (c) admits a declaration `I` in module `M` iff `I` is nameable in `M` — an
  interface-name question the member filter's method-name-only test could not see,
  which fell through to a bare-name last-write-wins floor decided by module-processing
  order. Widening the FIRST conjunct (the member filter, inherently a spelling
  question — an import member list is a list of spellings) is safe only because the
  SECOND, identity, conjunct (`depExportsMethodIdent`) is unchanged and still pins
  which declaration is witnessed: a same-named interface in another module still fails
  it, because its `Ident` does not appear in the importing module's export row.
  Deciding a declaration by a bare interface-name compare IN the identity conjunct
  (rather than widening candidacy in the spelling conjunct) is the distinct, unsafe
  move I4 already rules out — interface names are not globally unique — and is what a
  prior implementation attempt did, producing a same-name-collision defect.

  The floor a widened member filter falls back to is not always harmless: whether a
  fallback to "0 or ≥2 candidates → floor" is safe depends on which admission rung is
  falling back. A rung whose "exactly one candidate" case is the CORRECT answer must
  not treat "back to two candidates" as equivalent to "never admitted a candidate at
  all" — collapsing those is a silent wrong-declaration defect, not a conservative
  fallback, on any ladder with more than one admission rung.

---

## 9. Soundness statements (targets for a later proof/audit)

- **Type preservation.** If `P | Γ ⊢ e ⇝ e' : τ`, then in the core,
  `⌜Γ⌝, (d:π for π∈P) ⊢ e' : ⌜τ⌝`. Elaboration maps a well-typed qualified
  program to a well-typed core program with dictionaries explicit.
- **Semantic adequacy.** `e'` computes the value the source program denotes
  under its intended class semantics; method calls reduce to the impl selected
  by the statically-determined, most-specific instance (§3).
- **Coherence.** Under C1–C4, the elaboration is unique up to `≡` (§6), so
  "the value the source denotes" is well-defined.
- **Evaluator interchangeability.** Under the single-evaluator law (§7), any two
  refining evaluators agree on every elaborated program.
- **Signature authority (§4 `gen-sig`, #619).** For a binding with an ascribed
  signature, its principal context is the declared `Q_sig`, and elaboration abstracts
  exactly `Q_sig`. The body's inferred context `P'ᵢ` is admitted **iff** `Q_sig ⊩ P'ᵢ`
  (`requires`-closed entailment, §3); otherwise the program is rejected. Equivalently:
  a well-typed signed binding never has a scheme context that differs from — is neither
  a superset nor a subset of — the predicates it wrote, so no caller discharges a
  predicate the author did not declare, and none is silently dropped that the body
  genuinely needs. The entailment side condition is **vector-valued** on multi-parameter
  predicates: `Q_sig = {Ix a b, Ix c d}` does **not** entail an inferred joint `Ix a d`
  (each argument appears in `Q_sig`, but the predicate does not), so that binding is
  rejected rather than widened — the per-argument reading would be unsound.

---

## 10. How to read the recurring defects against this spec

> ### ⚙️ This spec now EXECUTES: three gates over `test/dict_fixtures` (#616)
>
> Until 2026-07-30 nothing mechanically checked the implementation against this
> document — the conformance reviewer was the sole enforcement mechanism, which is
> how it accumulated four independent divergences in a single day
> (#607/#609/#610/#614) with every gate green. The corpus is
> `test/dict_fixtures/`, **one fixture per clause**, each carrying its
> **hand-derived spec answer in its own header comment** before any observed
> value. The gate drives `check`/`run`/`build` per fixture and asserts the
> **verdict**, the **printed value** (§7 is a claim about values, so exit codes
> alone cannot see it), the **diagnostic code** for rejections, the **displayed
> scheme** (#607/#610 both printed the right value with the constraint silently
> dropped), and pinned patterns over the **emitted LLVM IR** (dict-param arity and
> which impl a site actually resolved to — a dead dict slot is invisible from
> behaviour).
>
> ⚠️ **It pins CURRENT BEHAVIOUR, not this spec.** Divergences are pinned with the
> issue number annotated, so the gate doubles as the conformance ledger and goes
> **red the day a fix lands** — which is the signal to re-pin the row.
> `test/dict_fixtures/README.md` carries the live ledger and an explicit
> **NOT YET COVERED** punch-list; read both before concluding a clause is
> enforced. Whichever clause you are editing here, check whether it has a row
> in `test/diff_compiler_dict_semantics_test.mdk` (the verdict/value/code
> table, scheme lines, per-verb warnings, diagnostic spans),
> `test/diff_compiler_dict_semantics_ir_test.mdk` (emitted IR), or
> `test/diff_compiler_dict_semantics_permute_test.mdk` (declaration-order
> permutation), and add one to whichever fits if it does not.
>
> **Building it found two S0s that no existing gate could see**, both `verified`
> and both pinned as ledger rows: **#1127** (§6.1.4/C2 — a dictionary reached by
> *superclass projection* selects the general instance on the native build:
> `check` 0, `run` correct, binary wrong) and **#1128** (§3/§10 — a fully-general
> `impl C a` beside a concrete impl at a parametric head: every call resolves to
> the concrete impl, *both engines*, exit 0). Each ships with a one-token
> discriminating control in the same corpus. The other ledger rows are #323, #614
> /#311, and phantom-position rejection.
>
> ⚠️ **The phantom row's own framing has since been corrected, and the correction is
> worth keeping.** An earlier revision of this notice read *"which is **not** a bug to
> file but the spec paragraph owed as #1107 (d)"* — a false dichotomy. It is **both**:
> #1107 (d) owed the spec paragraph (now **§5.1 M3**), and the over-rejection M3
> identifies is a behavioural defect filed separately as **#1134**. The pair of
> fixtures pins them apart: `s5-phantom-ambiguous-use-rejected` is conformant on the
> verdict, `s5-phantom-determined-use-rejected` is not, and only the second can drain
> — on #1134, never on #1107, which changes no behaviour.
>
> ⚠️ **§11 below and this gate answer different questions — do not substitute one
> for the other.** §11 maps each clause to its **source site** and keying
> assumption (what the code *is*); the gate observes **behaviour** on programs the
> compiler's own source never exercises (what the code *does*). §11 is what
> located #614/#311 and #1113 by reading; #1127 and #1128 were invisible to
> reading and only fell out of running. A clause wants both rows.

**Audit completed 2026-06-21 — see [`archive/DICT-CONFORMANCE-AUDIT.md`](../../archive/DICT-CONFORMANCE-AUDIT.md) (archived); all D1–D10 divergences closed.** (That audit predates the
overlap extension of §3/§6; D1–D10 concerned the non-overlapping regime. The
overlap regime's conformance target is the 2026-07-16 revision, driver #203.)
The lens below remains useful for diagnosing future regressions.

Each known trouble area maps to a
specific clause; that mapping is the audit's starting point.

- **Return-position dispatch** → §5: dispatch must come from the static
  dictionary; an evaluator that can only inspect arguments cannot do
  result/phantom position. Suspect any path where dispatch is argument-directed.
- **Nested / element dictionaries** → §2 + §3 `inst`: evidence is a tree —
  superclass sub-dicts in `supers`, instance-context evidence captured in method
  closures; a flat impl-key discards the captured context and cannot reconstruct
  it. Suspect flattening.
- **Mutually-recursive constrained bindings** → §4 `gen-rec`: recursive uses must
  reuse the group's dict params, not re-resolve. Suspect a recursive call site
  that re-enters entailment instead of passing `d₁…dₘ`.
- **Superclass (`requires`) entailment** → §3 `super` + C2: superclass access is
  projection of a field that must equal the canonical dict. Suspect re-resolution
  at the use site.
- **Cross-module same-name collision** → §8 I1, and its general form **I4**:
  dictionary arity keyed by bare name instead of binding identity. Suspect any
  bare-name arity table — and, per I4, any bare-name table at all: an interface's
  required-method list, a method scheme, a record's field owners, an interface
  parameter's kind. The failure is last-write-wins and therefore silent.
- **An impl whose reach depends on load order** → §8 **I5** + C4: candidacy decided
  by what happened to be loaded before a module rather than by what the module
  imports. Suspect any instance universe that is *accumulated* in load order rather
  than assembled once and read through the module's import closure.
- **A local helper that dispatches to the wrong impl** → §4.1 **G4**: a `let`/`where`
  binding that forwards a dictionary but abstracts none. Suspect any generalization
  site that answers "this local forwards a dict" by declining to generalize.
- **Eval-vs-emit dispatch fork** → §7 single-evaluator law: dispatch decided in
  an evaluator rather than in elaboration. Suspect any evaluator-time impl
  selection that is not a uniformly-applied, side-condition-guarded refinement
  of `(method)`.
- **Most-specific divergence (overlapping instances, #203)** → §3 `inst` +
  §6 C1 + uniform resolution: with overlap now *specified*, the defect class
  is no longer "overlap exists" — it is **a resolution path that fails to
  select the `⊑`-minimal matching instance** the spec mandates: a nested
  `requires` obligation discharged to the general instance, a super-projection
  built against the declaration head instead of the construction goal, or an
  engine that crashes/diverges where another selects correctly. Suspect any
  resolution code path that stops at the *first* matching instance, iterates
  `IE` in declaration order, keys instances by class-plus-head-constructor
  alone (which cannot separate `List Int` from `List a`), or resolves
  nested/super obligations through a different lookup than top-level goals.
- **Impl fixes a caller-owned method variable (#814 vein)** → §3 W3: an impl or
  default body checked with *flexible* method-scheme variables can pin a type
  variable the caller instantiates freshly at every `var` — a type-soundness
  crash when pinned to a mismatched concrete type, silent effect laundering when
  pinned to an effect-bearing type. Suspect any impl/default body-checking path
  that unifies the body against the method type with fresh metavariables and
  never verifies the scheme's non-head quantifiers survived as distinct,
  unconstrained variables.

---

## 11. Per-clause enforcement table (clause → site → keying assumption)

Seeded from [`archive/design/TYPECHECK-ARCHITECTURE.md`](../../archive/design/TYPECHECK-ARCHITECTURE.md)
§4 (every subsystem row there already cites its governing clause) and re-verified
directly against source at `c4ef6dbe` (this document's `$BASE`; line numbers drift —
re-derive with `grep -n '^<symbol>' <file>` rather than trusting them). Follows
[`SHADOW-SEMANTICS.md`](SHADOW-SEMANTICS.md) §3's form. A clause with no located
site is marked **UNIMPLEMENTED** rather than skipped — per this document's own §0
non-derivation principle, that is a finding, not a formatting gap.

The rows for **§4.1, §5.1, §6.2, §6.3, §7.1 and §8 I4/I5** were added with those
clauses (#1107) and verified against source at `128da26c`. Every one of them is
UNIMPLEMENTED, PARTIAL, or DIVERGENT — which is expected and is the point: those
clauses were written *because* behaviour existed with no governing rule, so the rows
record where the behaviour and the rule now differ rather than pretending the clauses
were already in force.

The **§8 I7** rows were added with clause I7 (2026-08-10) and verified against source
at `adb789ca`. Unlike every batch above them, their verdicts are **first-hand
behavioural measurements on a binary built from that commit**, not source reading:
each 🔴 cell names the program, the three verbs, and the exit codes it was derived
from. Where a row says a divergence is *unreachable today*, it also names **what makes
it unreachable and when that expires** — in every case the prelude flatten that §7.1
**U1** removes — because "unreachable" without that is a verdict with a hidden premise,
which is what §0's non-derivation principle forbids recording.

Three of those I7 rows were **re-derived at `5c3d3dd8`** when the gate half landed
(#1480 moved the payload, #1539 the gate): **I7 qual. 4** is now ✅, **I7 (operators)**
stays 🟡 for the flattened-arm identity alone, and **I7 (literals)** stays 🔴 because
only its *guard* moved — its `fromInt` anchoring, which is the actual divergence, did
not. ⚠️ The 🟡 and the 🔴 are the point: a conformance table that upgraded all three
because one fix landed would be claiming conformance the code does not have.

The **§8 I6** rows were added with clause I6 (2026-08-01) and verified against source
at `fa07eaa7`. Several are marked 🟡 rather than ✅ on purpose: the property *is* true
of the tree today, but it is true **because of the very name-collapse I4 rejects**, so
an implementation of I4 that does not preserve it deliberately will break it silently.
A row that reads "holds" without recording *what makes it hold* would retire exactly
the question I6 exists to ask.

⚠️ **I6's rows are ONE PER CONJUNCT, and that is a deliberate departure from the
one-row-per-clause shape above.** The first cut of these rows gave I6.2 a single
🟡 HOLDS verdict, having checked only its conjunct (a) — a paraphrase naming one
half, evidence for one half, one verdict apparently covering both. **(b) was the
soundness-bearing half and was the unchecked one.** A multi-conjunct clause in a
single cell hides exactly that: the cell is ~3 000 characters and renders as one
unwrapped line in a diff, so the gap between "what the clause asserts" and "what the
evidence reaches" is invisible to review. Where a clause below has more than one
independently-checkable assertion, give each its own row and its own verdict —
including the case where the honest verdict is UNVERIFIED.

⚠️ **Where a row claims "no site exists", read the *derivation* in it, not the
verdict.** **Three** such claims made here were **wrong on the first pass** and are
corrected above (§5.1 **M2**; the record-field half of §8 **I4**; §8 **I6.1**). All
three failed the same way: the search used the *implementation's* vocabulary rather
than the spec's — the W2 lesson, applied — but was **scoped to `typecheck.mdk`**, and
in every case the check lives elsewhere: at the **resolve stage** for M2, under a name
none of the search terms covered for I4, and — for **I6.1** — at the resolve stage
again, where `checkType:341-345` tests a `TyCon` and `checkType:346` is a separate
`TyVar` arm, so the `Ty` AST separates the two populations that the claim said
*"there is no predicate anywhere"* to separate. ⚠️ **I6.1 was added by the same change
that added this paragraph** (2026-08-01), which is the point rather than an
embarrassment: a paragraph cataloguing a failure mode has to catch its own newest
instance, or it is an example of the thing it warns about. A negative result scoped to
one file is not a negative result, and neither is one scoped to one stage.
⚠️ **Wrong SCOPE and wrong PATTERN are two species with one symptom, and only the
first is described above.** A regex that cannot match the shape it is looking for
returns empty exactly like a search in the wrong place: a `TyCon` applied as an
ARGUMENT is written `(TyCon name None)`, with the paren *before* the constructor, so a
pattern anchored on `TyCon` followed by an open paren matches none of them — and an
empty grep is a claim, not a proof, in either species. §4.1 **G1** was once such a
"no site" claim, stated over the *name-minting* function rather than over the pass
that was expected to call it; #1082 gave it a site (`registerLocalAbs`, the G1 row
below), so it no longer illustrates the trap — read the G1 row for the current state,
not this paragraph.

| Clause | Stage / site | What it enforces | **Keying assumption** |
|---|---|---|---|
| §2 evidence representation (word + requires + supers) | `compiler/eval/eval.mdk:168` `VDict String (List (Value e)) (List (Value e))` (word, reqs, supers); `compiler/frontend/ast.mdk:1125` `RKey String (List Route) (List Route)` (word, reqs, supers) | the runtime/IR shape of evidence — one dict per instance, carrying both its required sub-evidence and its own resolved superclass evidence as real fields, not a flat trailing slot | ✅ LANDED (#993/#679, un-widening the arity): a dict is `[word | req_1..n | super_1..m]`. Supers are a field of the route/value itself, resolved once at construction (`inst`, row below) and never re-derived; a super is read back by PROJECTING that field (`RProj`, §3 `super` row below), not by re-entailing. The former flat-appended-slot layout (`expandSupersTable`) is deleted |
| §3 `assum` | `givenFor`, `compiler/types/tc_solve_givens.mdk`, asked by `entailAssum`, `compiler/types/tc_solve_entail.mdk` | an in-scope `=>` dict is used directly, never rebuilt | keyed on the whole predicate (`slotStates`: the interface's declaration and every argument) over the givens of the goal's scope chain |
| §3 `super` | A registered predicate's supers push `ProjectedGiven binder path` (`registerSlotPredGivens`, `compiler/types/tc_solve_givens.mdk`), read back by `givenFor` as `SuperclassEvidence parent path` and lowered by `givenEntryRoute`; at the call site the super is emitted as `RProj route path` (`compiler/frontend/ast.mdk:1125`), a projection into the constructed dictionary's own `supers` field | superclass access as evidence-DAG projection: a given's super is never a fresh given, only `SuperclassEvidence`'s parent-binder-plus-path answered from the projecting given's own evidence, materialized at runtime by indexing that dictionary's `supers` list | ✅ LANDED (owner ruling D4, 2026-09-26, un-widening #679/#993): the dict-VALUE representation now carries its supers as a real field (`VDict word reqs supers`), so `RProj` projects that field directly — no second `entail`, no appended dictionary slot. `LegacySuperclassAlias` (a super registered as its own given) and the flat-slot layout (`expandSupersTable`/`expandSupersVecs`) are both deleted |
| §3 specificity `⊑` / `min⊑` | `pickMostSpecificEntry` → `findMostSpecificEntry`; `tySubsumesV`; `matchStep`; `ieSelectRowByIface` (all `compiler/types/tc_mono.mdk`, `compiler/types/tc_solve_entail.mdk` — **symbol names only**, for the non-monotone-drift reason the C1 row below gives at length) | the unique most-specific matching instance | ✅ **The no-unique-minimum arm is a HARD REJECT since #1155 / F-3c (2026-08-01)** — `reportAmbiguousOverlap` pushes a located `T-AMBIGUOUS-INSTANCE` naming the goal and every competing impl head. This cell read *"it falls back to the head of the list (the pre-existing first-match behaviour) rather than signalling ambiguity"*, which is now true only of the residue below. ⚠️ **The residue is real and deliberate: the reject is gated on the goal being CLOSED** (`goalsClosed` — ground, or every free variable quantified by an enclosing scheme, i.e. §6.2 T3's class), because T4 defers a goal still carrying an unbound metavariable rather than deciding it. At a NON-closed goal the arm still silently returns the head of the list. Closing that is T4's work, not the selector's — and it is currently **unreachable**, see the C1 row and `test/MUST-FAIL-NOT-PINNABLE.txt` (#1155). ⚠️ The arm still RETURNS the first match after reporting: the program is rejected by the sticky-error channel, so no route moves and the rejected program's emitted IR is unchanged |
| §3 `inst` | `entailInst`, `compiler/types/tc_solve_entail.mdk`, via `keyForSite` → `pickMostSpecificEntry` | fresh dictionary construction at the `min⊑` instance, recursively discharging its own context | goal keyed by `ifaceParamMonos`'s **full param-mono vector** (the #609 fix, code comment 11971-11978) — shares ONE binding between the method route and its own `requires`-context routes so both arms pick the same impl (closes the C2 "same-impl" hazard) |
| §3 precedence (`assum`/`super` before `inst`) | `entail`, `compiler/types/tc_solve_entail.mdk` | in-scope evidence wins over instance construction | tries `entailAssum` first, falls to `entailInst` only on `None` |
| §3 **W1** (superclass acyclic) | `ifaceDfsCycle`, pushing `T-CYCLIC-SUPERINTERFACE` (`compiler/types/tc_module.mdk`) | rejects a cyclic `requires` chain | DFS keyed on **bare interface name** (`String`), not module-qualified — not independently re-verified for a same-named-interface cross-module collision here |
| §3 **W2** (instance-context termination) | `ReqWalk` / `reqWalkEnter` beside `monoSizes` (`compiler/types/tc_walks.mdk` for `ReqWalk`, `compiler/types/tc_solve_entail.mdk` for `reqWalkEnter`, `compiler/types/tc_mono.mdk` for `monoSizes`), the one measure every `requires` walk calls: `residualPredsOf` (generalizing binder), `goalResiduals` (W3-inst, and every written context), `superContextLeaves` (W-super, at the impl declaration), `checkNestedReqs` (the end-of-body obligation checker's nested `requires`, and through `superGoalsEntered` each super instance's `requires`), `nestedRequireGoals` (a boundary's prerequisites) and the route walk `argImplRequiresRoutesForRow` (reached through `routeOfD` → `entail` (EKNestedTop) and `argImplReqRoutes` → `argReqRoute`) | a step to a strictly smaller goal vector (`monoSizes`) is free; any other step spends one unit of `requiresNonShrinkingFuel` (32); a goal equal to one on the walk's path (`sameIfaceDecl` + `monoVecSameGiven`) is a cycle; each walk's `WalkMemo` follows a goal reached along many paths once, keyed on the whole goal and the fuel left after entering it, and records no subtree that met an error or a cut (#1924); the recorded residuals (`wmSolved`) compare goals with `walkGoalSame`, which also compares effect rows and authorities, and record a solve only when no variable it minted appears in its result; the judged, followed and route tables (`wmJudged`, `wmFollowed`, `wmRoutes`) compare them up to the variables the walk itself minted (`walkMonosRenamed`), as an instance head's row variable is on each path; `nestedRequireGoals` first walks without reporting (`wmStopped`) and re-walks with reporting when any seed's walk stopped (#3996) | ✅ **CONFORMANT (R-W2, 2026-10-10).** W2 is the dynamic rule §3 states. The solving walks report through `reqWalkReported`: `T-REQUIRES-CYCLE` or `T-REQUIRES-DEPTH` at the goal's site, on every verb. The route walk shares the measure and enters each super of a goal beside it (`superRoutesAt`); the solving walks follow the same super goals the same way (`superGoalsEntered`), so the route walk's cut (`requiresRouteWalkCut`) is reached only on a program a solving walk already rejected, and on any other it is a compiler panic, never a silent `[]` (#1910). Until the obligation checker followed supers, a cycle reached only through a super instance's `requires` (`impl Sup (Box a) requires Sup (Box a)` under `interface Sub a requires Sup a`) passed every solving walk and hit that panic. `monoSize` counts an effect row as one node: under-counting a child only makes a step look shrinking (free), and the size stays a natural number, so the measure is still well-founded. History: the route walk's flat `depth >= 32` cutoff truncated valid ground chains (#1576/#1836); the solving walks' flat 32-step fuel false-rejected shrinking chains (#3802); the end-of-body obligation checker had no bound at all and overflowed the compiler's stack on a self-naming or growing context (#1575, #3801, #2120) |
| §3 **W3** (method-scheme fidelity / rigidity) | `checkMethodRigidityCore`, `checkMethodEffVarRigidity`, `checkImplEffVarRigidity` (all `compiler/types/tc_effects.mdk`, `compiler/types/tc_global.mdk`) | an impl/default body may not pin a non-head quantified variable (type *or* effect) to a concrete shape | run by the one method-body driver `inferMethodBody` for both kinds (`MethodBodyKind`); a default body's rigidity reads the same instantiation as its body |
| §3 **W3-inst** (instance-head rigidity) | `checkImplHeadRigidity`, `checkImplHeadPrerequisites` (`compiler/types/tc_global.mdk`) | an impl body may not pin or identify a head variable, and every predicate it leaves on one is entailed by the impl's `requires` (with superinterfaces), the method's `=>` context or the head itself | impl bodies only, at the same boundary as W3, before body-local defaulting; a pin is reported by the body that introduced it; a goal an instance answers only by fixing a head variable is reported whatever other variables it mentions (#3798, #3817) |
| §3 **W-super** (the declaration entails its supers' instance contexts) | `checkImplSuperContexts` beside `checkSuperImpls` (`compiler/types/tc_global.mdk`) | for each direct super `D` of an impl's interface, the context of the instance `D` selects at the impl head (head variables rigid) is entailed by the impl's `requires` with their superinterfaces | every impl declaration, whether or not a use reduces it; a residual over head variables is `T-IMPL-MISSING-REQUIRES` at the impl, a ground one no instance matches `T-NO-IMPL` at the impl; no impl row covering the super itself, and no given of the `requires` answering it, is `T-MISSING-SUPER-IMPL` at the impl at any head (`checkImplSuperContexts`, over the graph-wide rows, with the head variables rigid and rows and authorities compared, `superRowExists`); a more specific super instance a goal selects has its context carried to the binder that reduces the goal (R-SUPER-CARRY, `superGoalsEntered`, §6.1.4 point 4) (#3995, #4010), and a generalizing binder reduces the goal only when that super selection is stable (`residualSelectionStable`, §6.1.3) (#4023) |
| §4 `var` | `instantiate:3630`; per-residual entailment via `entail:11892`; obligation discharge `checkCallObligationsU:13793`/`checkOneCallObligation:13814` | instantiation + per-predicate entailment at each use | — |
| §4 `gen` | `generalize`; check-path registration `registerInferredConstraints`/`setDictEligible` | abstracts a dict param per deferred predicate | arity becomes part of the binding's elaborated type — see I1 below for the cross-module keying hazard this creates. A concrete-headed residual is reduced by `residualPredsOf` only when `residualSelectionStable` holds (every other unifying head ⊒ the matching one, for the goal and for each super goal of `superGoalClosure` that the matched instance's context does not answer (`goalAnsweredBy`), whatever its arguments are, `goalSelectionStable`, §6.1.3, R-STABLE); otherwise it is deferred as written (`test/dict_fixtures/r-stable-overlap-goal-quantified.mdk`, #1579; the super half `test/dict_fixtures/requires-super-selection-*.mdk`, #4023; arrow and all-variable super goals, #4043 and #4044, the super-goal judgment matrix in `compiler/types/typecheck_impl_heads_test.mdk`). The signed path (`checkWrittenContext`) reduces the goal where it stands, its variables rigid. An unsigned binding's parameters are exactly the predicates its goals leave over, each whole (`inferredPredicateSlots`); a goal an instance answers leaves none (`test/engine_fixtures/answered_goal_leaves_nothing.mdk`) |
| §4 `gen-rec` | `processTopGroups` → `processSCCs` → `processSCC` (`compiler/types/tc_module.mdk`) | one shared `λd̄.` prefix over a mutually-recursive group; recursive occurrences reuse it rather than re-entailing | — |
| §4 `gen-sig` (#619) | `checkWrittenContext` (`compiler/types/tc_written_context.mdk`), which also holds an impl method's and a default's body to its context | `Q_sig ⊩ P'ᵢ` — inferred body context must be entailed by the declared one, not merged | — |
| §4.1 **G1** (uniform dict abstraction at a local binder) | **CONFORMANT (#1082).** `openLocalScopeIf`/`registerLocalAbs` (`compiler/types/tc_local_binding.mdk` and `compiler/types/tc_solve_check.mdk` respectively) mint a scope and abstract one dictionary parameter per predicate for every candidate local, keyed by that binder's OWN scope identity, never the bare name; `localAbsCandidate` (`compiler/types/tc_mark.mdk`) and the value restriction's `isNonexpansive` (`compiler/types/tc_groups.mdk`) ask one predicate of form, `isSyntacticValue` (`compiler/types/tc_occurrence.mdk`), and differ only in how a constructor head is recognized; what generalizes (`valueObstacle`) is never more than that, so every local that generalizes can take dictionary parameters. Every use site is an `EDictAt`/`pushLocalDictApp` (`:14814-14820`) applying that binder's own params, per G1's `var` clause | — | the all-or-nothing pin (`pinLocalIfDictForwarded`, `MEDAKA_ARGTAG_UNPIN`, `T-LOCAL-CONSTRAINED-MONO`) that used to decline generalization for a dict-forwarding local is DELETED tree-wide (owner ruling D1, 2026-09-26, on a 3-engine green spike over eval/native/wasm); `let` and `where` share `localAbsCandidate`'s one candidacy test, so the two spellings' behavioural fork this row used to report no longer has a mechanism to fork on |
| §4.1 **G2** (value-restriction gate) | 🟡 **NO KNOWN HOLE — the gate exists; its predicate has not been SHOWN equal to G2's set.** `genBindingRestricted` is gated on `valueObstacle` (`localIsValue`, `memberVerdicts`) at the local and the top-level generalization sites, and a recursive local `let` on `isNonexpansive`, whose right-hand side is a lambda; re-derive with `grep -n 'genBindingRestricted\|localIsValue\|memberVerdicts\|isNonexpansive' compiler/types/*.mdk` | a binding generalizes only at a syntactic value | 🟡 **#1150 (CLOSED, fixed 2026-08-26): the constructor-application arm's HEAD test is now an actual constructor lookup.** `isCtorAppSpine (EVar name) = isDeclaredCtorHead env name`, over `isDeclaredCtorHead env name = name /= "Ref" && ctorHeadShaped name && isSome (lookupCtor env name)`. The lookup is the authority and `ctorHeadShaped` survives only as a fast path in front of it, where it can narrow but never widen; `Ref` stays excluded by name as defense-in-depth (it is an extern, never passed to `addCtor`, so the lookup already rejects it). Soundness of the lookup rests on the ctor map having exactly two writers, both constructor-only: `addCtor` (sole call site inside `addVariants`, reached only from `registerVariants` under `registerData`'s `DData`/`DNewtype` arms) and the hand-seeded prelude `True`/`False` in `builtinCtors`. **What #1150 was:** the head test read character 0 only, a module alias MUST be uppercase (`aliasNameFor`, `compiler/frontend/parser.mdk` — lowercase is a hard parse error), and an alias-qualified value desugars to a FLAT `EVar` carrying the dotted name (`rewriteAliasQual`, `compiler/frontend/desugar.mdk`, via `qualifiedLocal`, `compiler/frontend/ast.mdk`), so `ctorHeadIsUpper "H.new"` read `'H'` and returned True — **every alias-qualified application in the language was classified as a constructor application**, and `import hash_map as H` + `let m = H.new ()` yielded a polymorphic mutable table: `check` exit 0 with zero diagnostics, `run` `E-NOT-A-FUNCTION`, built binary **SEGFAULT** (exit 139). It is now rejected identically by `check`, `run` and `build`. ⚠️ **This row's reason has changed twice and its verdict once.** It cited **#1139** (the arm folded over the spine's FINAL argument only) until 2026-07-31, then **#1150**, and both are now CLOSED. The "future uppercase mutable-cell extern" hazard the source comment used to warn about is retired **by construction** rather than by audit: an extern is never passed to `addCtor`, so no extern — uppercase or not — can pass the head test. 🚨 **The verdict is 🟡, not 🟢, deliberately: two holes were found here one after the other, each invisible until someone constructed the program that exposed it. "No known counterexample" is not the set-equality argument this row would need to go green, and G3 may not be cited as discharged on it** |
| §4.1 **G4** (predicate deferral; monomorphising is NOT an approximation) | **CONFORMANT.** With the pin deleted, a local generalized over a residual predicate abstracts it and each use site solves its own instance — no site conjoins the value test with a forwarding-declines-generalization guard any more | — | **#1052 is CLOSED** (PR #2023, superseded by the pin's deletion under #1082): its `where` spelling no longer merges two distinct rigid signature variables, because there is no monomorphising pin left to do the merging. `test/dict_fixtures/g4-where-multi-type.mdk` and `g4-let-multi-type.mdk` pin both spellings' now-identical accepting answer (`3`); `g4-multi-type-control.mdk` pins the one-dictionary-shared control (`2`); `g4-ground-type-local-two-types.mdk` (#2032) pins an unannotated local forwarding to the prelude's `Debug`, used at two ground types with no enclosing polymorphic signature |
| §4.2 **OD1** (a decidable predicate is discharged where it is recorded) | 🟡 **ENFORCED, AFTER A REFUTED FIRST ATTEMPT — read the history, it is the whole content of this row.** Two sites must agree: (a) the gate, `checkOneCallObligation`, which decides a goal at its `allConcreteHeads` arm, where an arrow is a constructed head (`headTyconMono`); (b) the rollback filter `uOblIsDecidableNow` (#1114), which decides what the parametric-impl-body window in `inferUserImplBodies` re-pushes, and is `isNonEmptyL args && allConcreteHeads args`. Re-derive with `grep -n 'allConcreteHeads\|uOblIsDecidableNow' compiler/types/typecheck.mdk` | a predicate entailment can decide now is decided now, by no channel's leave | 🚨 **This row read `✅ ENFORCED` when #1114 first landed and that was WRONG, on a claim that (a) and (b) "share `allConcreteHeads` verbatim".** They did share it, and sharing it was the defect: `allConcreteHeads` then read `headTyconNameMono`, which enumerates `TCon`/`TRigid` only, so a **fully concrete `Debug (Int -> Int)`** was non-concrete to it while the gate decided and rejected it in a separate arrow arm one step earlier. The window dropped it, OD4's exemption meant no ambiguity fired, and the predicate vanished with no verdict from any channel — #792's exact three-verdict signature, reached by changing one argument's type. First corrected by mirroring the gate's arrow arm in the filter; the arrow arm is now gone from both, because `allConcreteHeads` reads `headTyconMono`, which counts an arrow as constructed. Enumerating `Mono`'s heads (`TVar`/`TCon`/`TRigid`/`TFun`/`TEff` after `TApp`-peeling) shows the set is closed: a vector all of whose heads are `TCon`/`TRigid`/`TFun` is decided by both, and one with a `TVar` or `TEff` head by neither. A vector mixing a constructed head with a `TVar` head is therefore decided by neither (a) nor (b): at a generalizing binder it defers to its use (OD2); in an impl body, where that variable is a rigid instance-head variable, (c) W3-inst's undeclared-prerequisite check decides it, because `goalResiduals` keeps every goal that fails `allConcreteHeads` as a residual instead of leaving it to the gate. ⚠️ **The keying assumption is therefore a maintenance obligation, not a property:** any arm added to `checkOneCallObligation` above its `allConcreteHeads` test must be mirrored in `uOblIsDecidableNow`, and **no gate can catch the omission** — a dropped predicate produces silence, which every golden already records for an accepted program |
| §4.2 **OD2** (a non-ground predicate defers to the binding that quantifies its variables) | ✅ **ENFORCED** on the constrained-binding channel: `undeterminedGoalExempt` defers when every free var of the predicate is in `deferrableVarIds`, which `registerSchemeObligations` fills from the POST-generalization `schemeIds` at each group close. The use-site half is `instantiateVarTrackedWithSubst`, which re-instantiates the binding's stored predicates through the call's substitution | a forwarded predicate is re-checked at each concrete use rather than at the definition | ⚠️ **The store consulted at the use site is chosen by whether the binding is same-module or cross-module, and the two are different tables.** Same-module: `schemeObligationsRef`, keyed `(name, binding-id)` (#837). Cross-module: `declaredCrossModuleObls`'s three lookups — `qualConstraintFor` (module-qualified), `qualSchemeOblsFor` (#1114 — read key is a BARE LOCAL NAME; what makes it safe is that its table is IMPORT-SCOPED, rebuilt per module from that module's own `DUse` decls, so a name is reachable only from a module whose own import names the module defining it. Calling this "module-qualified" — as this row first did — loses exactly the distinction #1326 turns on), `coreSchemeObligationsRef` (bare NAME, prelude-only). D2 holds identically across a module boundary only for as long as those stay in step; the third is bare-name and survives only because prelude names are deliberately excluded from `currentImportDefinersRef`, so nothing else can key it |
| §4.2 **OD3** (a non-ground predicate with no quantifying binder is ambiguous) | ✅ **ENFORCED at every arity by one candidate set.** `goalCandidates` unifies every instance head of the goal's interface (data, tuple, arrow, qualified and variable heads alike) with the whole goal, the boundary's unowned variables held rigid; `rowCountsFor` drops a qualified head only against a goal whose first position is not a variable. `determineByUniqueInstance` commits a goal to its one candidate at the group's close, binding its variables. What stays open gets `reportUndeterminedGoal`'s verdict at the boundary (`rejectUndeterminedVectors`, `rejectWithheldAmbiguity`) and again when the module's call obligations are checked (`checkUndeterminedObligations`): no candidate is `T-NO-IMPL`, or `T-AMBIGUOUS-INSTANCE` when a given could be it (`reportUnreachedGoal`), two or more with no stable minimum is `T-AMBIGUOUS-INSTANCE`. `undeterminedGoalExempt` skips `Num` (literal defaulting, a spelling test), a closed goal, a poisoned variable, a goal a scheme quantifies (OD2), a forwarded enclosing dict and a goal a given answers. A call to a binding whose declared constraint's variable is absent from its type poses its goal at a fresh variable (`pinUnboundIds`). A `requires` prerequisite of the instance a boundary goal selects is a goal of the same boundary at its parent's site (`nestedRequireGoals`, followed down a shrinking chain); it is judged by the same verdict, and `determineGoals` commits it to its one candidate under §3's "Through a prerequisite" | a predicate with no discharge point is rejected rather than silently resolved | a goal posed by an interface method's own occurrence gets the whole verdict at its boundary too (§6.2 "T4 implemented"; `rejectUndeterminedVectors` reads the group's method-occurrence obligations) |
| §4.2 **OD4** (the impl-channel exemption; do not flatten) | ✅ **ENFORCED, and by ONE parameter rather than two checkers** — the payoff of #838 I4. `checkCallObligations`/`checkCallObligationsU` take `deferNonGround`; the method-occurrence channel passes `True` (`perRun.value.implObls.items.value` (`perRun` since replaced by `ModuleCtx` as a parameter), handed over directly — the `implOblToU` bridge that used to project it was retired with #991, since `implObls` is now `Windowed UObligation` already), the constrained-binding channel `False`. Both call sites sit in `checkBodyImpl`, one per driver arm | D3 is not applied in place to method occurrences; it reaches them out of band, via `registerAmbiguousConstraints` → `PCallSlot` → the other channel | 🚨 **The exemption is keyed on the CHANNEL, and the two candidate alternatives are both wrong in recorded ways.** Applying D3 to the method channel directly rejects a bare receiver var recorded outside any generalized-group window — in neither `deferrableVarIds` nor the RETPOS pass — producing `Ambiguous instance for Traversable` on `main = 0`. Widening `deferrableVarIds` instead is unsound: it is shared with D2 on the other channel, so the genuinely ambiguous RETPOS var would defer too and D3 would never fire. A later unification of the channels must reproduce this split as a fact about populations, not delete it as a mode fork [#863] |
| §4.2 **OD5** (dedup suppresses a REPORT, never a CHECK) | ✅ **ENFORCED on both channels — #1330 fixed, #1925 removed the dead plumbing that fix left behind.** `checkCallObligationsU` no longer skips `checkOneCallObligation` on a dedup-key collision (#1330); the `dedup` flag, the `seen` accumulator, and the `oblDedupKey`/`oblKeyParts` helpers that computed a per-position key to feed it were left unread by the check once that fix landed, and were deleted outright in #1925 — `checkCallObligationsU`/`checkCallObligations` no longer take a `dedup` parameter at all, and every recorded predicate on both channels unconditionally reaches `checkOneCallObligation`. Deduplication happens only where OD5 says it may: at emission, via `pushTypeErrorOnceAt`'s exact-message-text dedup (`:6961`) | two predicates with one key and two verdicts both reach a verdict | Measured on this build: `data Color = Red` plus `main = let _ = println (Red, 3)` / `println (1, 2)` — **five lines, no imports** — now gives `check` **exit 1**, `run` **exit 1**, `build` **exit 1**, each naming `No impl of Display for Color` exactly once (not twice, despite the colliding key); the line-swapped variant also rejects with exactly one diagnostic. There is no per-position dedup key computed in the call-obligation check any more — deduplication of the emitted diagnostics lives entirely in `pushTypeErrorOnceAt`'s (unchanged) text-based dedup [#1330, #1925], except `T-AMBIGUOUS-INSTANCE`, whose short message names only the interface and which therefore folds on its span (`pushAmbiguityAt`) |
| §4.2 **OD6** (every consumer discharges the same set) | 🟡 **ENFORCED for every shape this sprint's slices touched; one known, pinned residual remains — not "zero residuals remain."** Drained by #1114: the parametric-impl-body window discarding decidable predicates (#792) in BOTH its named-constructor (`debug Bar`) and arrow (`debug bumper`, `bumper : Int -> Int`) forms, both ground; and the cross-module store holding only DECLARED contexts (#845) both DIRECTLY and through an `export import` re-export hop. All four are pinned in `test/run_check_agreement_fixtures/`, which asserts check == run == build by exit code AND forbids rejection-by-panic. The three residuals once measured here have since drained too: **#1330** (the OD5 row above — dedup no longer skips the check) and **#1326** (two modules exporting the same bare name, one constrained and one not, both imported into one scope — `check`, `run` and `build` now agree under BOTH import orderings, draining its `run`-only face with it), regression-guarded by `test/import_order_fixtures/1326-samename-sibling-constraint-misattributed-import-order/`. A fourth residual, **#1937**, was surfaced during the structured-predicate-carry sprint (2026-08) and is **HALF closed, not fully closed**: a STRUCTURED declared context (e.g. `f : Conv (Wrap a) b => Wrap a -> b -> String`) was silently erased from the scheme at generalization (`f : Wrap a -> b -> String`), so `check` recorded no obligation for the call while the impl selected at the use site was whichever one the erased argument's absence left reachable — an OD6(a) violation, not #1330/#1326's shape. The single-module/declared-context face is fixed by carrying the obligation's structured argument through substitution (`substOblArgs`/`declaredOblArgOk`/`residualOblArgs`/`xmodOblArgId`/`tyVarArgNames`) instead of dropping it to an ids-only payload; the scheme now carries the context (`check` prints the `Conv Wrap Int Bool =>` predicate, modulo #1952's unparenthesised-application printer defect), regression-guarded by `test/dict_fixtures/s-structured-carry-declared-context-kept.mdk` and `-rejected.mdk`. Its **cross-module routing face is still open**, re-filed as **#1956**. A fifth, distinct residual was found and REFUSED (not fixed) during this sprint's fix round: **S1-3** — a cross-module structured declared context reached only through an imported constrained function (`Tag (Wrap Bool)`, #1812) gives `check` exit 0 but `run`/`build` exit 1. A narrow gate that would close the check-vs-build divergence was built and measured (`reports/FIX-1-review-regressions.md` §6.1c): it trades today's honest, unlocated reject for a **located lie** (`No impl of Tag for Bool`, when `impl Tag (Wrap Bool)` is ten lines above the call) — worse than the status quo, so it was not landed. Pinned by `test/must_fail_fixtures/1867-xmod-run-build-still-reject` (a pre-existing pin, not new to this sprint). The #1812 alias-import pin that stood beside it has DRAINED: the diagnostics output selection now runs `renameAliasedMethods`, so `check` derives the same verdict `run`/`build` derive, and that verdict is now ACCEPT (an alias binds no bare name, so the program prints 99): the row moved to `test/run_check_agreement_fixtures/accept_1812_alias_import_order.mdk` and `accept_1812_alias_first_then_explicit.mdk`. S1-3's own cross-module structured-context face is unaffected by that and remains open. Next prerequisite: thread the constrained function's obligation-argument VECTOR across the module boundary (#1867/#1560) so the importer's goal recovers the full predicate rather than an ids-only shadow. | `check`, `run` and `build` accept exactly the same programs, for every shape this sprint enforced; cross-module structured declared context (S1-3/#1812, and #1937's routing face/#1956) is a known, pinned exception, not yet enforced | Measured on this build: #1326's fixture, both import orderings, `check` exit 0, `run` exit 0 printing `ok / 5`, `build` exit 0 producing the same output — no divergence between the three consumers. #1330's five-line repro (OD5 row) now gives `check` exit 1, matching `run`/`build`. S1-3's `xm2/main.mdk`: `check` exit 0 printing `main : Unit`, `run` exit 1 and `build` exit 1, both citing #1812 (`reports/FIX-1-review-regressions.md` §6.1) |
| §5 method dispatch (arg/result/phantom position) | `inferMethodAt:4619`; `resolveSites:10057` (return-position); `argDispatchIndices:2746`/`prePassDictArg:9742` (arg-position) | dispatch type is fixed by `var`'s instantiation regardless of `ā_C`'s position in `τ_m` | — |
| §5 arg-tag dispatch = optimization, not semantics | (i) `narrowMethod`/`methodAtNarrow:1048-1069` narrows by a STATICALLY-computed `Route` key, not a runtime inspection. (ii) The genuine runtime-argument-inspection fallback is `applyOpt (VMulti vs) arg = collectPartials [] (filterByTag vs arg) arg:870` → `filterByTag:888-891` → `runtimeTypeTag:384-397` → `matchesTag:1088-1090` (all `compiler/eval/eval.mdk`) — reached whenever a VMulti (unnarrowed method candidates) is applied to a runtime argument | (i) is sound by construction (the key was already the `min⊑` winner at typecheck time — this is NOT arg-tag dispatch in §5's sense at all, despite the name). (ii) IS §5's arg-tag dispatch, and its side condition is **not verified**: `runtimeTypeTag` discriminates at **bare head-tycon granularity only** (`VList _ => Some "List"`, `:391`) — it cannot distinguish `List Int` from `List a`, nor (per the sharper counterexample below) `T Int` from `T Bool` | 🔴 **Already tracked, more precisely than this row first put it: #1113** (OPEN, part of this same target-architecture arc). #1113's own text corrects the "no overlap below the head" framing this row started from: *"`impl C (T Int)` / `impl C (T Bool)` don't overlap and the tag `T` determines nothing; multi-param interfaces likewise"* — so even NON-overlapping instances differing past the head are mis-discriminated by `runtimeTypeTag`'s granularity. #1113's own stated target fix ("computed once post-K from the global IE, frozen into the elaboration output... never re-derived") confirms today's `filterByTag` is exactly the ad-hoc mechanism it plans to retire |
| §5.1 **M1** (impl completeness) | `checkImplCompleteness:10862` (whole-program scan) **and** `checkImplCompletenessMap:10922` (the multi-module keyed twin), pushing `T-INCOMPLETE-IMPL` via `pushIncompleteImpl:10868`; required set from `requiredMethodNames:10908` (methods whose merged `IfaceMethod` carries no default) | every non-defaulted interface method has a body in the impl, so `methods(e).m` is total | ⚠️ two implementations of one judgment (the scan and the map), kept in step by hand — the map's comment (`:10920-10921`) states its keying assumption outright: *"Interface names are globally unique, so the map's last-write-wins carries the same required-method list the scan's first-match returned."* **§8 I4 makes that premise false**, and the failure is silent in the last-write-wins direction: two same-named interfaces in one graph, one required-method list. Error location is `firstImplMethodLoc:10892` — the first present method body, `None` for a wholly-empty impl |
| §5.1 **M2** (no extraneous methods) | ✅ **ENFORCED — at RESOLVE, not typecheck.** `checkImplDecl:1227` → `checkImplIface:1241` → `checkMethodMember:1252`, which rejects any `ImplMethod` whose name is absent from `ifaceMethodsOf iface env.ifaceMethods` with `MethodNotInInterface` (`resolve.mdk:119`), rendered at `ppResError:1912`, code `R-METHOD-NOT-IN-INTERFACE` (`resErrorCode:1955`). Runs on **both** env paths — `ifaceMethods` is populated at `resolve.mdk:1428` (single-file: prelude ++ user) and `:2472` (multi-module: ++ imported) — so it fires on `check`, `run` and `build`. Typecheck's own arm is **inert**: `inferImplMethod:14396`'s `None` arm (`:14398`) is `()`, so the extraneous body is never inferred; the guarantee comes entirely from resolve | an impl body under a name the interface does not declare is rejected before typecheck ever sees it | ⚠️ **keyed on the BARE interface name**, and `ifaceMethodsOf:1246` is a **first-match** assoc over `pIfaces ++ uIfaces ++ impIfaceMethods`. Two interfaces sharing a name in one graph resolve to the *first* list, which can both spuriously reject a legitimate method of the second and spuriously accept an extraneous name that happens to be in the first — §8 I4's hazard on this exact check (structural reading; not reproduced here, no binary). ⚠️ **Quality residual, not a soundness one:** the error is constructed with `None` for its location (`:1257`) and so prints `<unknown location>`, even though `checkImplMethod:1237` has `firstExprLoc body` in hand two lines away — an unfilled slot, `compiler/ERROR-QUALITY.md` dimension. **Scope note:** M2 is a rule about the *name* only; a body under a **correct** name with the wrong arity or type is W3's business (`inferImplMethod`'s unification), not M2's, and this row does not claim otherwise |
| §5.1 **M3** (phantom methods: reject the undetermined USE, not the declaration) | 🔴 **DIVERGENT.** `checkPhantomMethods:10995` → `phantomMethodMsgs:11001` → `phantomMethodMsg:11007`, pushing `T-PHANTOM-METHOD`, run from `runFinalChecks:11052` | rejects a method whose declared type mentions none of the interface's parameters | 🔴 keyed on the **`DInterface` declaration alone** — `phantomMethodMsgs` matches `DInterface` and nothing else, so the rule fires with **zero impls and zero uses in the program** and can never see whether a use is determined. This is #1134's over-rejection, stated structurally rather than behaviourally. ⚠️ a second, separable defect in the same site: the diagnostic is pushed with `pushTypeError:2932`, which attributed to `currentLoc.value` — the *live* location at the end of the run, not the declaration — so the caret landed wherever inference last was (on #1134's repro, the impl body). That was before the lexical rule (arch-p2-6e, since replaced: a location is the span of the innermost enclosing construct, a scoped value); the location then was not a deliberate attribution |
| §6 **C1** (at most one most-specific instance) | `cohScan`/`cohScanInner`/`cohClassify`/`cohStrictlyMoreSpecific`/`cohMutuallySubsumes`, invoked from `checkCoherence` (`compiler/types/tc_global.mdk`) — **symbol names only, deliberately.** This row's line numbers were captured at `c4ef6dbe` and had drifted by the time it was next read, which is the failure this table's preamble warns about. ⚠️ **A number was not merely stale, it was UNRECOVERABLE by re-measurement: drift here is NON-MONOTONE.** Two agents re-derived this row's drift honestly, in different trees, and got answers an order of magnitude apart — a large deletion upstream in `typecheck.mdk` pulls every citation below it back *toward* its captured value, so "how stale is this citation" has no single answer and a recorded delta is worth less than no delta at all. Re-derive each symbol with `grep -n '^<symbol>' compiler/types/tc_global.mdk`, as this table's preamble already instructs | rejects ambiguous overlap at declaration time | ✅ **THE §6.1 (a)-VS-(c) DIVERGENCE (#614, #311) IS CLOSED as of F-3d, 2026-08-01 — but by DEMOTION, not deletion, and the difference is load-bearing for anyone re-deriving this cell.** Until then `cohConflictWith` scanned **all declared pairs** and rejected on any `⊑`-incomparable pair — §6.1 choice-point 2's condition **(a) global comparability** — where the spec commits to **(c) per-goal unique minimum**, so the spec's own `Pair` counterexample (`C (Pair Int a)`, `C (Pair a Int)`, `C (Pair Int Int)` — accepted under (c)) was rejected. `cohClassify` now **splits** that arm: a `⊑`-**incomparable** pair is a `W-INCOMPARABLE-IMPLS` **warning** (exactly the *"MAY additionally warn at declaration time on (a)-violations … but acceptance is per-goal"* §6.1.2 licenses), and acceptance passes to the goal-site `min⊑` reject. The `Pair` triple now compiles and prints `3` (`test/dict_fixtures/s6-1c-per-goal-unique-min-accepted.mdk`). ⚠️ **A MUTUALLY-`⊑` (α-equal) pair is still a hard `T-CONFLICTING-IMPL`, and that is not a residual over-rejection to be tidied away later** — it is this cell's own last ⚠️ made operational. α-equal heads **satisfy (a)**, so they were never (a)'s to demote; they violate **C1** outright (two `⊑`-minimal elements), and the goal-site reject **cannot** see them, because `entryCovers` is `tyHeadEqV \|\| tyStrictlyMoreSpecificV` so two equal heads cover each other and `findMostSpecificEntry` returns `Some`. Demoting that class with the rest would have accepted a program the spec rejects, ordered by declaration, with nothing left to report it. The one genuine residual is that this site is still **goal-blind**, so it warns/rejects on a declared pair even where no goal poses it. ⚠️ **The widening has its own price, accepted knowingly under #311's owner decision and tracked at #1183, and it is a conformance LOSS against §6.2 sitting beside a conformance GAIN against §6.1 — do not read the two as one verdict.** At a **non-closed** goal F-3c's goal-site *arm* is correctly silent: T4 defers such a goal rather than deciding it, so a reject there would be caused by our own early commitment. But T4's verdict on the *program* is not "accept" — it says the goal is decided at quiescence and, if still not closed there, **"rejected as ambiguous — never committed to a default instance, and never left to an engine to pick"**. That divergence is closed: since R-SC3 (§6.2 T4) `test/dict_fixtures/s6-2-t4-open-goal-deferred.mdk` is rejected at its goal on every verb, whatever the `impl`-block order. 🔴 **The cited site is GOAL-BLIND, so it does not EXERCISE this clause as reworded — it SUBSTITUTES for it, and only by being stronger than it** (stronger than the spec-level (a) too — see the last ⚠️ in this cell). `checkCoherence` folds over declared impls and never sees a goal, rigid or ground, so C1's rigid half (the ⚠️ in §6 C1) is covered here by accident of that strength, not by anything that would survive (a)'s relaxation. **The rigid half is live, and both halves of that were probed on a worktree build at `c88859c0`, not inferred.** (i) `min⊑` really does run and decide at a rigid goal: against `impl D (P a b)` + `impl D (P a Int)`, the binding `g : P x Int -> Int` / `g p = dv p` emits `call @mdk_impl_D__P_a_Int___dv` as the whole of `g`'s body (`medaka build --keep-ir`) — the strictly-more-specific of the two instances matching the rigid goal `D (P x Int)`, with both impls emitted in the module, so the choice is the typechecker's and not DCE's; `run` and the built binary both print `2`. (ii) (a) is what keeps that goal out of the ambiguous case: add a third impl and make the pair incomparable — `impl D (T a b Int)` / `impl D (T a Int b)` / `impl D (T Int Int Int)` — and the program is rejected at the *second declaration*, *"Overlapping impls of D: T a Int b and T c d Int can match the same type. Make them disjoint, or wrap one type in a newtype"*, even though its **only** `D` goal is the rigid `D (T x Int Int)` inside `g : T x Int Int -> Int`. Relax (a) to (c) (**F-3d** of #311) and the per-goal site inheriting the clause is the §3 `min⊑` row's `pickMostSpecificEntry` — ✅ **whose no-unique-minimum arm is a hard `T-AMBIGUOUS-INSTANCE` since #1155 / F-3c (2026-08-01), so that site is now ready to inherit it.** This cell said the arm "returns the head of the candidate list"; it still does *return* that entry, but it also rejects. F-3c supplies the rigid half of C1's requantification that this cell records as covered only "by accident of [(a)'s] strength": `test/dict_fixtures/s6-c1-rigid-goal-no-minimum.mdk` is a program (a) structurally cannot see — one user impl, incomparable with a PRELUDE impl, which the per-module sweep reports only as a warning — which now rejects at the goal, and its `-no-call-discriminator` sibling poses NO ground goal at all. ⚠️ **What F-3d must supply is the other half: the reject is gated on the goal being CLOSED (§6.2 T3), and today that gate changes no VERDICT** — every program reaching it is rejected by (a) anyway, at the declaration. It is nonetheless **reachable and pinned**, by `test/dict_fixtures/s6-2-t3-closed-goal-reported.mdk` + `…-t4-open-goal-deferred.mdk` (one token apart; the open half asserts the ambiguity code is ABSENT, since verdict/exit/stdout are identical across the pair). ⚠️ F-3c first shipped the claim that the gate was *unreachable*, arguing from this very cell that (a) keeps a ⊑-incomparable pair with a shared bare-variable argument away from the selector. That inference is **false**: a declaration-time rejection is not an early exit — errors accumulate — so both impls are registered and the goal reaches `min⊑` regardless. Relaxing (a) is what makes the open half a legal program rather than what makes it constructible. ⚠️ **That §3 row's forward reference to "why this path is believed unreachable" resolves here, and the answer is that it is NOT unreachable — the belief holds only for the goals whose candidate set really is `match(IE, π)`.** (a) compares only pairs whose heads unify, so it never sees two **disjoint** impls that a *deformed* candidate set delivers to the selector together; issue **#1154** (OPEN, S0) is that path, reproduced first-hand here rather than relayed — `111` with its two `Ix` impls in one order, `222` with them swapped, `check --json` reporting `"diagnostics":[]` and exit 0 both ways. (Its context predicate `Ix a Char` is *written* at the rigid impl-head variable `a`; whether the selector is reached at `a` or at its ground instantiation was **not** established here, and this row does not claim it — the deformation, not the rigidity, is what defeats (a) in that case.) ⚠️ **The site is also STRONGER than the (a) §6.1.2 states, which matters to anyone deriving one from the other.** (a) asks only for `⊑`-**comparability**, which two α-equal heads satisfy; `cohAnonConflict` instead falls through only on `cohStrictlyMoreSpecific xs ys` or `cohStrictlyMoreSpecific ys xs`, so mutually-subsuming heads reach its `otherwise` arm and are rejected — closing, in the implementation, the ladder hole §6.1.2's ⚠️ records (at **(b) ⇒ (c)** under the preorder reading of (b), at (a) ⇒ (b) under the antisymmetric one; **(a) ⇏ (c)** either way). Read the direction carefully: the tree is stronger than the clause here, so this is a place where auditing the implementation against (a) would *understate* what it enforces |
| §6 **C2** (superclass consistency) | No SINGLE dedicated check — but TWO independent by-construction mechanisms were located, not merely the spec's own disclaimer. (a) `argImplDictRoutes:12187-12192`/`entailInst`'s EKReturn+EKArg arms (`:11974-11978`, the #609 fix); (b) since #993/#679 (S1), `RProj` projecting the constructed dictionary's own `supers` field (`expandSupersTable`, the flat bare-tag mechanism this row used to cite, is deleted) | (a) selects the SAME impl for the dispatch route and its own `requires`-context routes — comment at `:12175-12177` names the failure mode explicitly as "evidence for instance A attached to methods of instance B (§2 "evidence is a tree"; §6 C2 coherence)". (b) now answers the question for `=>`-constrained-fn super slots by projection rather than by sidestepping it: the super slot's evidence is read back from the SAME dictionary the sub slot's evidence came from, indexed by path, rather than assumed identical by bare-tag construction | (a) is keyed by the SAME goal-vector selection as `inst` (row above); (b) is keyed by the projecting dictionary's own `supers` list, indexed by declaration-order path. Neither is a dedicated "check that C2 holds" — both are designs that make a C2 *violation* structurally unreachable, which is a stronger form of the spec's own claim ("the invariant to check, not an independent obligation") than a blank "no site" first suggested |
| §6 **C3** (resolution determinism) | same dispatch path as `inst`/precedence rows above | entailment returns the same evidence regardless of search order | ✅ **#1072 is CLOSED** (identity-stamped evidence, selector-identity): the bare-head-word OR-into-every-arm mechanism this row cited is retired along with `implEntryRouteWords` (#1403 X-E.C, S3); dispatch now keys on the canonical identity-qualified row word. No open counterexample to order-independence is named here any more |
| §6 **C4** (single instance environment) | `loadDataUniverse`/`appendDataUniverse`/`appendUniverseAccums`; `univConcreteBucket`/`univHeadless` (`compiler/types/tc_decls.mdk`, `compiler/types/tc_module.mdk`, `compiler/types/tc_solve_entail.mdk`) | `IE`/`CE` global after import resolution | see I2 below for the identity-keying discipline this depends on |
| §6 uniform resolution corollary | no single dedicated site — structural consequence of every resolution position sharing `entail:11892` | all resolution positions agree on the same-goal evidence | audit-level claim, not an independently-checkable function |
| §6.2 **T1** (groups = SCCs of the reference graph, topological order) | `processTopGroups` → `tarjanSCCs` over `depGraphMap` → `processSCCs` → `processSCC` (`compiler/types/tc_groups.mdk`, `compiler/types/tc_module.mdk`); `isLetrecGroup` distinguishes a multi-member group from a singleton | dependency-first group order; one shared `λd̄.` per mutually-recursive group | ⚠️ the graph's node set is **top-level value bindings only** — `depsOf` builds edges from `allEVars` over `clausesOf`, so `impl` bodies, `default` bodies, prop and test bodies are **not nodes**. They are inferred after every SCC has generalized (`processTopGroups`, then `inferUserImplBodies` — since #2705 on every driver), which satisfies T1 for them only because nothing schedules them at all |
| §6.2 **T2** (a later group observes only the earlier group's scheme) | structural: `processSCCs:15600` threads the environment forward as `snd er ++ …` over `fst er`, and the only thing added is `extendVars env (dropSchemesNamed …) schemes` (`:15782`) | no evidence, route, or instance choice crosses a group boundary — only schemes | keyed by binder name into the environment. The second half of T2 (a non-generalized binding's monotype carries **live** metavariables into later groups) is structural too: `genBindingRestricted:3606`'s non-value arm returns `monoScheme t` after `lowerToCurrent:3582`, i.e. the same cells |
| §6.2 **T3/T4** (`inst` commits only on a closed goal; non-closed goals resolve at their module's quiescence) ⚠️ the schedule this row describes is one drain at graph end, written when T4 was whole-graph. Numeric defaulting runs at each module's end (`settleLiveGoals`), and no variable of an exported binding is open past it (`closeExports`), so an importer grounds no goal of another module; a goal on a private binding's variable that the module's test sibling closes at a type the goal's own module has an instance for is accepted (`judgeGroundedGoal`) | ✅ the main graph driver queues one `StampCtx` per module in `checkModuleFullImpl` and runs the single `moduleStampOrder` through `drainStampQueue` at graph end (`driveGraphK`) | one graph-end resolution schedule after every module has inferred; a goal still open is determined by its one unifying instance or rejected (§4.2 OD3's row) | an open goal with no stable minimum is rejected at the selector and at the boundary that owns its variable (R-SC3), never committed by declaration order. ⚠️ the keyed module-chain memo may drain a closed prefix before snapshotting it; that explicitly documented cache schedule is the remaining path to audit against T4, not a second checking mode. ⚠️ the unkeyed drive keeps what its drain raises in the sticky accumulator (the keyed chain's tail and the memo paths still roll it back through `checkGraphFinish`), but `check` renders only the per-module diagnostics collected before the drain, so the drain's own verdict on a scheme-quantified goal is pinned in-process (`compiler/types/typecheck_residual_test.mdk`, over the `test/dict_fixtures/s6-drain-quiescence-*.mdk` programs) rather than by `check` |
| §6.2 **T5** (the module boundary freezes) | the boundary that owns a goal's variable rejects it when the module closes (R-SC3, the T3/T4 row); a type variable an exported binding leaves open is refused at the binding (`closeExports`, `compiler/types/tc_module.mdk`) | a goal no group of its module closes is `T-AMBIGUOUS-INSTANCE` at the goal, or is covered by the `T-EXPORT-OPEN-TYPE` of the export that holds its variable | pinned by `test/dict_fixtures/s6-2-t5-later-module-does-not-determine` and `compiler/types/export_open_type_test.mdk` |
| §6.3 **D1** (defaulting placement) | `finalizeNumBoundary` is the one sequencer for the five local/member boundaries, the SCC boundary, and the method-body driver `inferMethodBody` (impl and default kinds); it runs the boundary's numeric defaulting primitive before `registerAmbiguousConstraintsOwnedBy`. Each method path finalizes only after body inference and rigidity, and before the later obligation drains | defaulting is the last determination step at its boundary | ✅ ENFORCED by one operation over `NumBoundary`; callers choose a policy/owner, but cannot reverse defaulting and ambiguity rejection |
| §6.3 **D2** (defaulting substitutes, never discharges) | `groundNumVars:9273` grounds by `unify m (TCon "Int")` (`:9277`) — an ordinary unification, so the now-ground predicate is checked by whatever would have checked it | a defaulted variable's obligations are still obligations | ENFORCED by mechanism (substitution, not removal). Note the *choice* this encodes: the target is always `Int`, with no `default`-declaration analogue and no fall-through to a second type |
| §6.3 **D3** (the taint rule) | candidate set from `numConstrainedIds`/`numObligIds`; `numChannelRootSet` intersects those roots with an impl-kind method body's instance-head and declared-method-dictionary roots, while the generic default supplies its declared method mono; `NumBoundary.nbSurvivingIds` feeds `defaultBodyLocalNumWith` | which `Num`-constrained variables may ground | ✅ ENFORCED at method bodies: shared head/dictionary roots survive local defaulting, `checkImplHeadPrerequisites` rejects a missing impl-level prerequisite, `Num`'s reduced through its instance like any other goal's, and an unrelated body-local literal remains eligible for `Int` defaulting. The same owned boundary then checks non-`Num` ambiguity without changing those channels |
| §6.3 **D4** (level discipline) | `NumBoundaryOwnedMethodBody` carries the level entered by `inferMethodBody` (impl or default kind); each exits that level before `finalizeNumBoundary`, and `registerDispatchMonos` compares `monoUnboundVarLevels` against that owner while excluding member/surviving roots | "belongs to this boundary" vs. an inner binder's leaked obligation | ✅ ENFORCED for both method paths. Body-owned roots may be defaulted/reported; declared method, active dictionary and impl-head roots survive through the member/channel sets; a deeper generalized local is not captured. The sibling test runs success → ambiguous failure → success in one process to pin balanced exit |
| §7 single-evaluator law | `evalMethodAt:1223`/`dictOfRoute:1025`/`applyDicts:1013` (`compiler/eval/eval.mdk`); `emitMethod:4226` (`compiler/backend/llvm_emit.mdk`); `emitMethodRef:3548` (`compiler/backend/wasm_emit.mdk`); cross-engine agreement enforced by the GATE `test/lib_engines_differential.sh`, not a shared source site | three independent emit/eval implementations of the same `Route` dispatch stay in agreement | agreement is kept by convention + the differential gate, not by one shared function body |
| §7.1 **U1/U2** (driver unimodality) | ✅ `checkBodyImpl` is the single graph-checking driver; one-file APIs project one module from that graph result, and all consumers share the same stamping and evidence route | one checking mode and one finalization order for every consumer | enforced by `diff_compiler_check_wrapper_callers_test.mdk` plus the retained one-module relation |
| §8 **I1** (evidence abstraction keyed by binding identity) | `dictArityOf:12662` (BARE-NAME, define-side only) vs. the cross-module qualified path `crossModuleFunConstraintsQualRef:2545`/`inferDictAtFound:4918` | dict-param count/order is part of the binding's identity, not its bare name | ⚠️ self-documented live hazard at lines 2415-2444: `dictArityOf`'s bare-name first-match "returns the WRONG module's arity" for two same-named fns of different `=>`-arity. The qualified table fixes the CALL-SITE (importer) leg; `dictArityOf` itself stays bare-name, safe only for the DEFINE-side prepend within the owning module — a residual sharp edge, not asserted as a currently-reproducing bug here |
| §8 **I2** (global instance environment after import resolution) | `importFormSchemes`/`aliasSchemes`/`aliasConstraintEntries` (`compiler/types/typecheck.mdk` for `importFormSchemes` and `aliasSchemes`, `compiler/types/tc_scope.mdk` for `aliasConstraintEntries`) | import scoping affects visibility, never evidence identity | — |
| §8 **I3** (evidence travels, not re-derived) | No INDEPENDENT site — but not because none was located; re-audited with I1's vocabulary (`inferDictAtFound`, `crossModuleFunConstraintsQualRef`) rather than I3's, and the same site applies: `inferDictAtFound:4918` (row I1 above) is exactly the mechanism that lets a cross-module CALLER supply the callee's dict args rather than the callee re-deriving anything | a cross-module call passes evidence as ordinary leading dict arguments (`var`, row above), sized by the callee's identity-keyed arity (I1) — there is nothing *for* the callee to re-resolve; it receives dicts as parameters like any other argument | this is a structural consequence of dict-PASSING itself (the callee is a function of its dict params, not a re-resolver), not a separately-checkable rule — same shape as C2's finding: the right conclusion is "enforced by the calling convention," not "unimplemented" |
| §8 **I4** (module-qualified identity in every namespace; use-site ambiguity) | 🟡 **PARTIAL.** `stampGraphTyOrigins` acquires graph-wide type/interface identity before the single graph driver runs; `sameTyConHead`, identity-keyed `TabKey` registries, and the resolve/typecheck ambiguity diagnostics consume it | a use site whose name yields no unique origin is rejected; declarations are keyed by module identity | values, constructors, types, aliases, interfaces, and receiver-directed fields are enforced; record-name lookup remains the documented bare-name residual. One-file APIs are graph projections, so there is no separate identity-less checking path |
| §8 **I5** (instance candidacy is the import closure) | `ieScopedFor` seats the module's scope on the instance environment once per module (`compiler/types/tc_module.mdk`); every row read applies it (`scopeRows`, `compiler/types/tc_impl_env.mdk`); the orphan rule is `implPlacementAmong` (`compiler/types/impl_orphan.mdk`) | the candidate set a goal is resolved against | ✅ ENFORCED. Conformance units: `test/dict_fixtures/i5-scope-*`. The incomparability sweep (`globalCoherenceConflict`) reads the whole graph by I5.4 |
| §8 **I6.1** (a head fabricated from a type-parameter name is a rigid VARIABLE, not a declaration) | 🔴 **OWED — #1110. DIVERGENT where behaviour exists.** Two elaborators reify an unbindable type-parameter spelling as a nullary head. ⚠️ **CITATIONS RE-DERIVED 2026-08-02 after ARCH A-1 PR "A" (#1110) — the previous cell said `fromOption (TCon n) …` / `fromOption (TCon tp) …`, which no longer exists in the source.** Current: `fromAstTypeE`'s `TyVar` arm, `fromOption (TRigid n) (lookupAssoc n tvs)` (`compiler/types/typecheck.mdk:4372`), and `paramMonoOf`, `fromOption (TRigid tp) (lookupAssoc tp subst)` (`:10387`). 🔴 **The verdict is UNCHANGED and the row is still OWED**: the result is no longer byte-indistinguishable from a `data`-declared head — that half is fixed, and the I6 corollary row below records it — but I6.1 says a rigid *is a variable*, and `headTyconMono:13815` and `monoHeadCon:3191` still answer `Some n` for one, so a rigid is still usable as a dispatch key where I4 requires identity-keying. Both arms are explicit and carry a `⚠️ ANSWER-PRESERVING, NOT CORRECT` comment naming this clause, so the residue is greppable rather than inferred | — (nothing at the `Mono` level) | ⚠️ **DERIVATION CORRECTED — read this, not the verdict.** An earlier revision of this row said *"there is no predicate anywhere that separates the two populations"*. **That is false in one grep**, and this table's own preamble is what makes the error expensive: `checkType:341-345` (`compiler/frontend/resolve.mdk`) tests a `TyCon` for existence — `omHasKey n env.types \|\| omHasKey n env.imported \|\| isTupleCtorTyName n` — while `checkType:346` is a different arm entirely, `checkType _ _ (TyVar _) = []`. **The `Ty` AST separates the populations and resolve already acts on the difference.** The true, narrower claim is the one A-1 acts on: the distinction **exists in resolve and is destroyed at `fromAstTypeE`**, which mapped a `TyVar` onto the same node a `TyCon` maps onto — after which no predicate over the resulting `Mono` could recover it, and no resolve→typecheck channel carries resolve's knowledge forward (#1110 §2 derives the absence of that channel). ⚠️ **THE FIRST HALF OF THAT IS NOW OBSOLETE — corrected 2026-08-02, ARCH A-1 PR "A".** The producer is `:4372`, not `:4279`, and it mints `TRigid`, so **`TRigid` IS the recovering predicate** and the two populations are structurally distinguishable at the `Mono` level. **What remains OWED is the KEYING, not the REPRESENTATION**: `headTyconMono:13815`/`monoHeadCon:3191` still answer `Some n` for a rigid, so a rigid is still usable where I4 requires an identity-keyed head. The resolve→typecheck channel is likewise still absent. ⚠️ **The in-tree proof that the collapse is live, not hypothetical**: `candidateBucket:11986`'s `tag == noneHeadTag` guard exists because `paramMonoOf` can put a `"__none__"`-named head at `goals[0]` (`TCon "__none__"` pre-#1110; `TRigid "__none__"` since — `:10387` — which is precisely the point: the node kind changed, the KEY did not) from a user-written interface parameter, so `goalHeadCon` answers `Some "__none__"` — a **reserved internal tag** (`noneHeadTag`, `compiler/support/util.mdk:494`) reached from an ordinary type-variable spelling. Its own comment (`:11976-11985`) records that `data __none__ = N` is a parse error while `impl Q __none__` type-checks at exit 0 |
| §8 **I6 corollary** (I6.1 ∧ I6.3 ⇒ a rigid variable must not be the type-CONSTRUCTOR node) | ✅ **SATISFIED (2026-08-02, ARCH A-1 PR "A", #1110).** The corollary's own stated resolution — *"a rigid variable is **a distinct constructor**"* (§8, above this table) — is now the representation: `Mono` is `\| TCon String TyConOrigin \| TRigid String \| …` (`compiler/types/typecheck.mdk:124,156` — `TCon` gained the identity field in #1110 unit D and `TRigid` deliberately did not, which is the corollary spelled in the types), with exactly two rigid producers, both `lookupAssoc` FALLBACKS: `fromAstTypeE:4372` and `paramMonoOf:10387`. "Carries no identity" is a structural fact about the node, as the corollary requires | that "carries no identity" is a structural fact about the node, not an empty field on it | ⚠️ **This row being ✅ does NOT drain I6.1 — read that row, which stays OWED.** The corollary constrains the *representation*; I6.1 constrains what may be used as a key, and the split was landed deliberately **answer-preserving**, so `headTyconMono:13815`/`monoHeadCon:3191` still hand a rigid out as a dispatch key. The gain the corollary buys is that the violation is now **greppable** (`grep -nw TRigid`) rather than invisible inside `TCon`, and that a module-identity field can now be added to `TCon` at all — which was the blocking reason this row existed, and which #1110 unit D then did. Derived from I6.1 ∧ I6.3, **neither of which states it alone**; kept as a row so the next implementer sees it was met at design time rather than at the first `cohIsCrossModule`-shaped site |
| §8 **I6.2 (a)** — ONE type: the builtin head is the same in every module | 🟡 **HOLDS — and since #1110 unit D it is CARRIED BY A NAMED SITE rather than by the collapse. Still 🟡: the site is named, not fully gated.** Re-derived 2026-08-03 against the post-unit-D source. `Mono`'s `TCon` now carries a `TyConOrigin` (`compiler/types/typecheck.mdk:124`), so the conjunct can no longer rest on there being no field to get wrong. It rests instead on the tuple head having its OWN mint: `tconTupleHead:230-231` stamps `OriginBuiltin`, the same inhabitant and the same authority as the parser's `tyConBuiltin (tupleCtorTyName n)` (`compiler/frontend/parser.mdk:2132`), so a tuple head never picks up a writing module's id. `tupleMono:13945-13946` and `reqTyToMono`'s `TyTuple` arm (`:15428-15429`) are its only callers, and `tupleSpine:13963` still recognises a tuple by comparing the NAME string, so no answer moved. `test/typecheck_compiler_source.sh` pins that the four mints are the ONLY `TCon` constructions in the file, and separately checks that every `tconBuiltin "X"` names a member of resolve's `primitiveTypes`. 🚨 **THE MECHANISM IS NOT "one list read by both layers" — that reading is FALSE and this cell asserted it before 2026-08-03.** The `Ty` layer does not answer *from* `primitiveTypes`: the module scope's ladder (`compiler/frontend/name_scope.mdk`) puts the builtin names on the **LOWEST rung**, under prelude, imports and the module's own declarations — so membership alone would not stop a higher layer from overriding a name `tconBuiltin` still calls builtin. What actually holds the conjunct is a *different* fact about the same list: `primitiveTypes` is **also a reserved-name list for type declarations** — `duplicateErrors`' `reservedClashes "built-in type" primitiveTypes types`, unconditional (the module id `core` lifts only the prelude terms) — so **no module can declare a TYPE of one of these names**, not even `stdlib/core.mdk`, and the higher layers are therefore EMPTY at those keys. Since #3465 a program's own type may shadow a *prelude* type, but not a built-in one: `data Int = Foo` and `data Ref a = …` are still refused ("'Int' is a built-in type"), located at the name. ⚠️ **The narrowing to "a TYPE" is load-bearing and needs a second leg**: `primitiveTypes` is checked against type declarations only, not interface declarations, so `interface Int a where …` is **accepted** (measured, exit 0, no diagnostic). It cannot reach the same key because an interface occurrence asks the scope in the interface namespace while the builtin names are type names — the two namespaces are disjoint by construction, witnessed in-tree by `test/references_fixtures/iface_ty_collide/` (unit E/F). That is the sense in which the prelude beats builtins only vacuously (they are disjoint today). 🚨 **SO THE CONJUNCT IS CONDITIONAL ON DUPLICATE-TYPE REJECTION, and no gate would notice it lapsing.** A future prelude `data List` is the case to watch; on that day an occurrence of `List` carries `OriginModule "core"` while `tconBuiltin "List"` still hands out `OriginBuiltin`, and the ratchet stays **green**, because it checks MEMBERSHIP, not AGREEMENT. Whoever relaxes that rejection owes this row and the two source sites it names. ⚠️ **What is NOT gated: WHICH mint a given caller picks.** The ratchet sees a construction outside the four, and a builtin claim for a non-primitive name; it does not see `tupleMono` being rewired to `tconFrom`. Resolve already treats the builtin as *not a declaration* — `checkType:342-346` accepts it via `isTupleCtorTyName` (`compiler/frontend/resolve.mdk:1263`) rather than by membership in `env.types` | that `(Int, Int)` written in two modules is one type, and the prelude's tuple instances apply everywhere | 🚨 **the keying assumption USED TO BE the ABSENCE of a key**, which is precisely what I4 removes. *A mechanical A-1 that stamps every `TCon` with the module under elaboration satisfies I4 and breaks this conjunct, with no diagnostic that names tuples* — that was this cell's standing warning, and #1110 unit D is the PR it was written for. It was avoided in two ways, both deliberate: the builtin heads got their own mints (`tconBuiltin` / `tconTupleHead`) so "the module under elaboration" is never even in scope for one, and `typecheck.mdk` still holds no ambient module id to stamp from (`grep -nE 'currentModule\|curModId\|moduleIdRef\|currentMid'` is empty). Still 🟡 rather than ✅: a wrong mint CHOICE at a caller remains ungated, so the property is now carried by a named, reviewed site instead of by an absence — a real improvement, not a proof |
| §8 **I6.2 (b)** — UNFORGEABLE: no source file may produce a head carrying the reserved origin | ✅ **VERIFIED at the SURFACE level, over EVERY frontend producer — not just the parser.** `compiler/frontend/parser.mdk` has exactly **two** `TyCon`-constructing sites: `parseTyAtom:2026`'s `TUpper c` arm (`:2030-2034`), and `tupleCtorTyOfArity:2102` (`:2105`) — the `(,)`/`(,,)`/… sugar, which produces exactly `tupleCtorTyName:2109`. A `TIdent` becomes `TyVar` instead (`:2035`). `__tupleN__` begins with `_`, and `identStartLower:1637` is `isLower (at src p) \|\| at src p == '_'` (`compiler/frontend/lexer.mdk:1638`), so the spelling can never arrive as `TUpper`. The tree states the invariant itself: *"A `TyCon` can only start at a `TUpper` token (`parseTyAtom`)"* (`compiler/frontend/parser.mdk:3648`). 🚨 **The parser is NOT the sole producer, and a claim that it is does not survive a grep — this cell said only "the parser" at first and that scoping was the same defect the preamble above catalogues.** `compiler/frontend/desugar.mdk` builds three more: `derivedImpl:183` (`tys = [TyCon tyName None]`, `:187`), `appliedHead:515`, and `pinType:979`. **All three take an already-parsed UPPER name**, which is what actually closes the route: the `deriving` path's `name` is `parseData:2924`'s `name <- upperNameP` (`:2927`), and the map/set-literal path's is `upperBrace:831`'s `x` reaching `classifyBrace:899` — and `upperNameFor:1988` accepts `TUpper` and **fails on everything else** (`:1990`). So every frontend `TyCon` producer derives its name from a `TUpper` token or from the `(,)` sugar, which is a stronger statement than a sole-producer claim would have been. (Remaining sites construct no new name: `substTyVars:15003` rebuilds `TCon n` from the `n` it matched, `typecheck.mdk:13282` uses an internal `RScalar` route tag, and `compiler/entries/fuzz_gen_main.mdk:437-443` is a fuzz generator, not a source path.) ⚠️ **NOT ESTABLISHED at the `Mono` level — see the keying column** | that the reserved origin cannot be named by user text | ⚠️ **The tempting differential is an INVERSION — do not read it as a refutation.** `impl Q (,)` applied to `Int` rejects, while `impl Q __tuple2__` applied to `Int` accepts and prints. That is **not** forgery of the builtin: `__tuple2__` parsed as a type **variable**, so `headTyconTy _ = None` (`compiler/types/typecheck.mdk:12463`) filed the impl in the headless bucket — the author wrote a general `impl Q a` with an odd-looking variable name, and the accept is correct. The observation is evidence *for* (b), by a mechanism a `Mono`-level reading cannot see. 🔴 **The `Mono` level is now VERIFIED REACHABLE — MEASURED 2026-08-02, no longer "suspect"**: the row below correctly recorded that the *signature-position* rigid is closed and that *"every other path on which `fromAstTypeE`'s `TyVar` fallback or `paramMonoOf` actually fires"* was untested. It is the **constructor-field** position, and it forges the builtin:<br>`interface Q a where qq : a -> Int` + `impl Q (,)` + `data Bad = Bad __tuple2__` + `use (Bad v) = qq v` **checks clean, exit 0**, on a pre-split binary. Control: rename the rigid to `zzz` and it rejects, `No impl of Q for zzz` — so the *only* thing making it accept is the reserved spelling. A second, independent route: `data Bad = Bad __tuple2__` + `g : Bad -> (,)` + `g (Bad v) = v` also checks clean, i.e. the fabricated head **unifies with** the builtin head, not merely dispatches to it. `__tuple2__` is a legal type-variable spelling because `identStartLower` (`compiler/frontend/lexer.mdk:1638`) admits a leading `_`. Same shape as the already-documented `__none__` forgery (`candidateBucket:11976-11985`). **CLOSED at the declaration**: resolve refuses a type variable a declaration's head does not bind (`R-UNBOUND-TYPE-VAR`), so no accepted program holds such a rigid; the `Mono` arms still answer the pair by name. **S3, not S0: the forging type is UNINHABITABLE** — the declaring type's field is an unbound rigid and a rigid unifies only with itself, so `mk = Bad (1, 2)` is rejected `Type mismatch: (,) vs (a, b)` (measured) and the wrongness is type-level only. ⚠️ A **bound** type parameter does NOT forge (`data Box __tuple2__ = Box __tuple2__` / `unbox : Box Int -> (,)` errors `Type mismatch: (,) vs Int`, measured) — the parameter is substituted before any head comparison, so **only an UNBOUND rigid reaches this**, i.e. the sole route in was the unbound field variable now refused. It is also the sharpest reason the I6 corollary row is not optional. ⚠️ **ARCH A-1 PR "A" PRESERVED this forgery deliberately** — the split is answer-preserving by ruling (carrier now, semantics later), so the six sites that used to compare the two populations with one `TCon` name-equality now carry **explicit** cross-population arms rather than falling to a wildcard: `unifyN:3590`, `matchStep:12753`, `cohGoR`, `cohStep`, `cohEqR`, `monoSameGiven`, plus `tupleSpine:13859`. Each names this clause in its own comment. Without them the two repros above become `No impl of Q for (,)` and `Type mismatch: (,) vs (,)` — a silent-to-loud ANSWER CHANGE, which is exactly what the ruling excluded from this step. So the forgery is now **explicit and greppable** (`grep -nw TRigid`) instead of emergent, but it is NOT drained. ✅ **ONE construction route is PROBED AND CLOSED — the SIGNATURE-POSITION rigid.** Given `interface Q a` + `impl Q (,)`, the binding `g : __tuple2__ -> Int` / `g v = q v` — a rigid whose spelling *is* the reserved tuple tag — is **rejected**, `Could not deduce 'Q __tuple2__' from the signature of 'g'`, and the control with the rigid renamed `zzz` rejects **byte-identically** (`Could not deduce 'Q zzz' …`). So the fabricated head does not unify with the builtin head at the point that matters, even though the message shows the rigid genuinely carrying the tag spelling. ⚠️ **The tree explains WHY, which is what makes this durable rather than anecdotal**: *"A rigid signature variable is NOT reified to a `TCon` here"* (`compiler/types/typecheck.mdk:12176-12177`) — a signature's free variable is bound by the scheme and stays an unbound `TVar`, so `fromAstTypeE`'s rigid fallback (`:4372`; it was `:4279` and built a `TCon` pre-#1110) never fires for it. 🚨 **SCOPE OF THE PROBE, stated because a passing probe of ONE route is not a proof of a negative** — and this table's own preamble enumerates the instances where a scoped search produced a confidently wrong "no site exists" verdict (§5.1 **M2**, the record-field half of §8 **I4**, and §8 **I6.1**), so the hazard is not hypothetical here. What was tested: the **signature-position** rigid, on a built binary, **relayed** — this PR built nothing and did not re-run it. What was **not** tested: every other path on which `fromAstTypeE`'s `TyVar` fallback or `paramMonoOf` actually fires, i.e. an *unbound* parameter rather than a scheme-quantified one — which is precisely the `__none__` shape above, and it remains documented-reachable. The verdict stays OWED |
| §8 **I6.3** (`""` is not a module identity) | 🟡 **PARTIAL — the sentinel exists and is READ AS ONE.** `cohImplsOf:10716` is defined as `cohImplsOfMid "" d` (`:10717`) — the per-module coherence sweep records no origin — and the empty string is then read back by `cohIsCrossModule:11079` (`mid1 /= "" && mid2 /= "" && mid1 /= mid2`, `:11080`) and `cohSoftInScope:11058` (whose first arm is `cohSoftInScope "" "" = True`, `:11059`). **OWED — #1110** for the elimination | which coherence sweep OWNS a ⊑-incomparable pair, and whether the message names both modules | ⚠️ **A MIGRATION hazard, not a live defect** — the severity rests on the reachability row below, not on this one. Today `""` reads as *"origin not recorded"*, and its only consumers are message wording (`cohHardMsg:11074`, `cohWhereSuffix:11094`) and sweep ownership (`cohClassify:11037`'s drop arm `:11042`, a de-duplication) — **no acceptance decision**. A-1 makes real origins available at both sweeps; the clause forbids promoting the sentinel to an identity at that moment rather than eliminating it. The origins the clause says exist are already in the tree for the prelude (`coreExports:2494`'s `modId = "core"`, `compiler/frontend/resolve.mdk:2496`) |
| §8 **I6.3 (reachability)** — no comparison mixes `""` with a real id today | ✅ **CHECKED, not assumed** — `cohScan` has exactly **two** call sites: `checkCoherence` (mode `CohSweepOwn`, over `cohRowsOwnedBy`) and `globalCoherenceConflict` (mode `CohSweepGlobal`, over `cohRowsOf`). ⚠️ **RE-DERIVED 2026-08-12 — the previous cut of this cell cited two collectors, cohCollectImpls and cohCollectModuleImpls (deliberately UNQUOTED here — see below), both DELETED by A-3.7 (#1559), each with a line number; cite by symbol and let `grep -n` supply the line, exactly as this table's preamble says.** 🚨 **AND THAT IS WHY THEY SURVIVED: `check_agent_doc_symbols.sh` COULD NOT SEE THEM.** DERIVED here, by consequence rather than by reading the tokenizer — with the two names written in the `` `name:LINE` `` citation form the gate reported `dead: 0` over 1034 claims and PASSED; deleting only the `:LINE` suffixes made the SAME two names report `DEAD` immediately. So a backticked symbol carrying a line number is invisible to the doc-symbol gate, on a corpus (`docs/spec/*.md`) it otherwise scans in full. The two retired names are therefore left **unquoted** in this cell, because a dead symbol in backticks now correctly fails the gate. The gate's blindness is a TOOLING defect, not a spec defect, and is owed a `ws:tooling` issue of its own (adjacent to #1574, the sibling case: `test/*.sh` is scanned, but only for a backticked symbol on a line that also cites a source path, so a symbol with no path on its line, an unbackticked symbol, a glob, or a path on a neighbouring line is not caught and grepping the tree for symbols named in gate prose is still required) — do not widen the gate as part of a spec edit The collectors are gone because coherence no longer walks a decl list at all: both populations are now projections of `IE`'s rows through `cohImplOfRow`, which takes each impl's owning module from `instRefMid (ieRowInst r)`. That STRENGTHENS this row rather than weakening it — the old per-module collector stamped every mid `""`, so the `("", real)` pair was avoided only by the two collectors never meeting; now **both** sides carry a real loader-derived id from the same producer, so uniformity is a property of one function instead of a coincidence between two | the severity of the row above: a mixed pair would drop a soft finding, never accept anything wrong | 🔴 **the "every mid real" half is INHERITED FROM THE PRODUCER, NOT ENFORCED AT THE COLLECTOR — name the owner or this row rots the moment A-1 changes the producers.** `cohImplOfRow` passes the row's `instRefMid` through **without any non-emptiness test** (the retired cohCollectModuleImpls did the same with its `(mid, prog)` pair); the guarantee lives entirely in `moduleIdOfPath` (`compiler/driver/module_path.mdk`), which is `slashToDot (stripSuffixStr ".mdk" (relUnderRoots roots path))` (`:119`) and would yield `""` for a path of exactly `<root>/.mdk`. Nothing asserts it: where that degenerate name is excluded at all it is excluded **incidentally**, by a dot-entry filter written for a different purpose — `dropDotEntries:1427`, applied in `enumerateDir` (`compiler/tools/refindex.mdk:1412`), one frame below `enumerateMdkFiles:1403` — and on a different code path. **So the invariant has no owner.** Reachability of the degenerate path through the loader's own enumeration was **not** established here (structural reading; no binary run) — UNVERIFIED, and deliberately not claimed either way |
| §8 **I7 (operators)** — the class an OPERATOR demands is the prelude's, fixed | `inferBinop` (`compiler/types/tc_operators.mdk`, `compiler/types/tc_occurrence.mdk`) dispatches `+ - * / %` → `numArithOp`, `== /=` → `eqCompareOp`, `< > <= >=` → `ordCompareOp`, `++` → `appendOp`, each calling `recordIfaceObligation` with a **`BuiltinClass` constructor** (`BNum`/`BEq`/`BOrd`/`BSemigroup`, `:9047`) — no string reaches the seam. Payload from `builtinIfaceRef`, gate from `builtinClassPresent`, both projections of `builtinClassesRef`, populated only by `seedBuiltinClasses` from a **prelude** declaration list. The instance an occurrence is stamped with is selected under that same class (`operatorGoalKind`, `compiler/types/tc_elab.mdk`), not by which interface in scope has a method spelled `eq` (`test/dict_fixtures/i7-operator-method-name-in-program.mdk`) | 🟡 **HOLDS, AND NOW FOR I7's OWN REASON — with one honest residual.** #1480 gave the payload a closed four-constructor enum (no fifth built-in class is *nameable*) and #1539 pointed the gate at the same table, so neither half can be reached by a user declaration through a spelling. The residual is the *identity*, not the referent: on the prelude-**flattened** internal passes the prelude's own `DInterface` is unstamped, so `builtinIfaceRef` carries `OriginUnresolved` rather than `(originModule = core, Num)`. That is symmetric — the impl side keys `TkBare` on exactly those arms — so nothing mis-selects, but it is not yet qualification 3's "carrying that declaration's I4 identity" on every arm. §7.1 **U1** deletes that arm | 🟡 `IfaceRef { irName, irOrigin }` (was a bare `String` before #1480), real on the stamped arms, `OriginUnresolved` on the flattened ones. The 12-cell `Duplicate interface: <N>` measurement (`adb789ca`, `Num`/`Eq`/`Ord`/`Semigroup`/`Display`/`Mappable`, flat + module + imported + *un*imported, every verb, exit 1) **re-confirmed at `5c3d3dd8` for the four built-in classes on `check`/`run`/`build` plus the built binary** — and it is no longer what makes this row hold, only what makes the U1 unmasking a non-event here. ⚠️ That protection remains an ARTIFACT OF THE PRELUDE FLATTEN, not a rule (`resolve.mdk:4245-4258` depends on it in writing) |
| §8 **I7 (literals)** — the class a numeric LITERAL demands is the prelude's, fixed | `inferNumLitVar` (`compiler/types/tc_occurrence.mdk`, `compiler/types/tc_solve.mdk`, `compiler/types/tc_decls.mdk`) guards on `builtinClassPresent BNum` (**#1539**) and selects its `fromInt` anchor out of the prelude `Num` declaration by identity (`numLitRowIn`, **#259**); `inferNumLitMethod` records the prelude-`Num` obligation for every literal and consults no binding's spelling (**#3956**) | ✅ **CONFORMANT.** A binding spelled `fromInt`, local or standalone, neither re-anchors a literal (#259) nor suppresses its `Num` obligation (#3956): a literal at a type with no prelude `Num` impl is rejected (`T-TYPE-MISMATCH`, "Int literal vs T") whether or not such a binding exists, and with a real `impl Num T` the literal dispatches through it on every engine. Pinned by `literal-fromint-binding-*` in `test/dict_fixtures/` and the law "a numeric literal demands the prelude's Num whatever binding is spelled fromInt" | ✅ keyed on the prelude `Num` declaration's identity; the only skip is a mono-scheme anchor, which is not spelling-keyed |
| §8 **I7 qual. 4** — the synthesis gate must be "the PRELUDE's class is present", not "some class of that name is registered" | All **three** gate sites — `recordIfaceObligation:8977` (the operator seam), `inferNumLit:9317`, `checkOneCallObligation:20293`'s no-prelude `Num` skip — ask `builtinClassPresent:9076`, a projection of the four `bc*Present` fields of `BuiltinClasses:9034`, written only by `builtinClassesGo:9103` walking a **prelude** declaration list under `seedBuiltinClasses:9165` | ✅ **CONFORMANT (#1539, #3961).** A program interface spelled `Eq`/`Ord`/`Semigroup`/`Num` contributes to the table only while no prelude has been seeded (`bcPreludeSeeded`); once a prelude is seeded the table is the prelude's alone, so a class the prelude lacks stays absent whatever the program declares. The gate is answered from the prelude's own declarations and from nothing else: the population is four `Bool`s in a closed record, there is no key to collide on and no table a user declaration writes to. A user `interface Num` cannot satisfy it even once §7.1 **U1** makes such a declaration legal, which is the reachability this row previously deferred to. ⚠️ **Behaviour-preservation was MEASURED, not asserted:** `builtinClassesGo` mirrors the old table's sole writer decl-for-decl (`≥1 method`), and a disagreement tripwire compiled into the checker reported **zero** disagreements at all three sites across the gate corpus | ✅ four `Bool` fields of a closed record — not a keyed table, so nothing to key correctly. ⚠️ The `Unit`-valued registeredIfacesRef was **not** re-keyed and was **not** the gate any more: #1539 deleted ifaceRegistered, its only reader, leaving that table WRITE-ONLY; **#1569** then removed registeredIfacesRef / universeRegisteredIfacesRef and the ifaceRegistered tombstone ledger entirely — I7 did not retract that reasoning, it relocated the question off the table and then retired the table |
| §8 **I7** ⚠️2 (identity fixed ⇏ dictionary discharged) — an operator satisfied by a user instance must dispatch through it | `evalArith` (`compiler/eval/eval.mdk`) | ✅ **FIXED.** A complete `impl Num Money` with `Money 3 + Money 4` prints `7` under `run` and from the built binary (re-measured at `ac40fe6a` and after #3956). The 2026-08 measurement (`E-PANIC: unknown op '+'`, built binary segfault) no longer reproduces | — |
| §9 soundness statements (type preservation, semantic adequacy, coherence, evaluator interchangeability, `gen-sig` authority) | composite of every row above | explicitly "targets for a later proof/audit" (§9's own header) — not independently implemented checks | — |

**W2 is enforced as §3 states it (2026-10-10, R-W2).** It used to read as a static,
declaration-time Paterson condition that the tree never checked, while five walks
carried separate dynamic cutoffs and a sixth had none. §3 now states the dynamic
rule, and one helper (`reqWalkEnter`) enforces it on every walk; see the W2 row above.
A static check was measured and declined: it would have rejected impls in 14 test
fixtures, an acceptance narrowing.

**Prominent divergence found — and CLOSED, 2026-08-01 (F-3d, #614/#311). Kept here
because the reasoning that resolved it is what a future reader needs, not the
verdict.** §6 C1's implementation enforced condition (a) (global pairwise
comparability) where the spec commits to condition (c) (per-goal unique minimum);
this table independently re-confirmed it against source at `c4ef6dbe`, with the exact
reject site and the exact spec passage it contradicted (§6.1 choice-point 2).
⚠️ **The divergence was in the SAFE direction, and that was the trap** — but
**not** for the reason it is tempting to give. The safe reason is *not* "(a) is
stronger than (c)": §6.1.2's own ⚠️ shows the ladder from (a) to (c) breaks at α-equal
heads, so **(a) ⇏ (c)** and (a) alone would leave a duplicate-head pair accepted where
C1 rejects it. Safety came from the **site being stronger than (a)** — the arm fell
through only on *strict* specificity in one direction, so mutually-subsuming heads
were rejected too (the C1 row establishes this). On that true premise the site
over-rejected rather than mis-answering, including over the rigid-variable goals C1's
quantifier now names explicitly, and was therefore *standing in for* a per-goal check
that did not exist. **That extra strength is exactly what F-3d had to preserve, and
it is why the repair is a CLASSIFICATION rather than a deletion**: `cohClassify`
demotes only the `⊑`-incomparable class (a genuine (a)-violation) to a warning and
keeps the mutually-`⊑` class a hard error, because nothing downstream rejects the
latter. A reader who audits the site against the *clause* (a) and demotes the whole
arm re-opens the hole §6.1.2's ⚠️ describes — the direction matters, and it points the
way that understates what the tree enforces. The C1 row above carries the probes and
the residuals; the sequencing consequence stands as written — (a)'s relaxation and a
per-goal ambiguity reject are one change, not two, which is why 1155 (F-3c) landed
first.

**UNIMPLEMENTED found by the #1107 rows (1), with no site anywhere in the tree:**
**§4.1 G1** — a `let`/`where` binding never receives dictionary parameters. This one
survived the harder test: not just "`dictPassDecl` has four declaration arms", but
"`dictParamName` is the sole minter of a `$dict_` binder and its only
pattern-producing callers are reachable from those four arms", plus "no
lambda-lifting pass exists to route a local through them". See the row.

🚨 **A second row was first written UNIMPLEMENTED and is WRONG — the correction is
kept because the failure mode is this table's own recurring one.** §5.1 **M2** was
recorded as having no site, on the strength of a vocabulary search (`T-UNKNOWN-*`,
"not a method", "does not declare") **scoped to `typecheck.mdk`**. The check exists,
one file over and one *stage* earlier: `checkMethodMember` in
`compiler/frontend/resolve.mdk`, raising `MethodNotInInterface` /
`R-METHOD-NOT-IN-INTERFACE` — a **resolve** error with no `T-` code at all, which no
search of typecheck's vocabulary could ever have found. The observation that led to
the wrong verdict was itself correct (`inferImplMethod`'s `None` arm really is inert);
the *inference* from it — "therefore nothing rejects this" — did not survive a probe.
**The W2 lesson is not only "search the implementation's vocabulary" but "search
every STAGE the judgment could live in":** a guarantee this table attributes to
typecheck may be discharged at resolve, and a negative result scoped to one file is
not a negative result. Two of the four "no site" claims attempted here failed that
way (M2, and the field half of I4); both are corrected above.

**Further divergences found by the #1107 rows (3 live, one since closed):** **§5.1 M3** (`checkPhantomMethods`
keys on the `DInterface` declaration alone and can never see a use site — #1134,
whose resolution is decided in M3's favour: the checker narrows, so the pinned
`test/dict_fixtures/s5-phantom-determined-use-rejected.mdk` goes **red** on the fix
and re-pins to ACCEPT `7`; the "relabel by hand" contingency in both phantom
fixtures' headers does **not** apply and can be struck);
**§4.1 G4** (the local-dict pin monomorphised where the clause required a reject —
#1052, and the five local sites did not share one pin predicate, which was where a
`let`-vs-`where` divergence came from — now CONFORMANT: #1082 deleted the pin
entirely, so neither symptom has a mechanism left to reproduce it, see the G4
row above); **§6.2 T3/T4** (the route-stamper
drain is keyed on the **module** boundary, while the tyvar cells it depends on survive
it). **§7.1 U1/U2 is now conforming:** the second checking mode and stamper
sequence were deleted on 2026-09-19; one-file entries are one-module graph
projections.

🟡 **One row was HOLED rather than divergent, and it was the most serious finding in
this table: §4.1 G2** (`isNonexpansive`'s constructor arm decided *what a constructor
is* from the head name's **first character**, so every alias-qualified application —
`import hash_map as H`, `let m = H.new ()` — was generalized as if it were a
constructor application — **#1150**, S0, memory-safety: `check` exit 0, native
SEGFAULT). **#1150 was fixed on 2026-08-26** by replacing the spelling test with
`isSome (lookupCtor env name)` and threading `TcEnv` through the six predicates, so
the row is now 🟡 — no known hole — rather than 🔴. It is **not** 🟢: the predicate has
still never been *shown* to be G2's set, and that distinction remains load-bearing
because this is the premise **§4.1 G3** rests on and G3 is **F-1's (#1082) gate** —
now open (§1's revision note above), on that same absence-of-known-hole basis, not
a completeness proof.
⚠️ **The row's cited reason has now moved twice**: it first cited **#1139**
(final-spine-argument only), then **#1150**, and both are CLOSED. A drained citation
was never a drained hole — and two holes surfaced here in succession, each invisible
until someone wrote the program that exposed it, which is exactly why "no known
counterexample" does not discharge G3.
⚠️ **This row asserted
the opposite** in its first revision — *"`isNonexpansive`'s only allocating arms are
… over non-expansive parts"* — a claim contradicted by the very lines it cited, and
the fourth first-pass error in this table. The three others were "no site" verdicts
under-searched; this one was a **positive** claim read off a line whose sibling arms
made it look obvious. Neither kind is caught by a doc gate.

---

## References

- P. Wadler, S. Blott. *How to make ad-hoc polymorphism less ad hoc.* POPL 1989.
  (The dictionary-passing translation.)
- M. P. Jones. *Qualified Types: Theory and Practice.* (Evidence/entailment,
  the `P ⊢ π` discipline and the coherence problem.)
- C. Hall, K. Hammond, S. Peyton Jones, P. Wadler. *Type Classes in Haskell.*
  (Class/instance environments, superclasses, the translation in practice.)
- S. Peyton Jones, M. Jones, E. Meijer. *Type classes: an exploration of the
  design space.* Haskell Workshop 1997. (Overlapping instances and the
  specificity ordering among the surveyed design choices — prior art for §3's
  `⊑` and §6.1.)
