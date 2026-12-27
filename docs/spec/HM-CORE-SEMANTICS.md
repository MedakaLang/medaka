# Hindley–Milner Core Semantics (unqualified fragment)

**Status:** DRAFT — §1 is normative and enforced (2026-09-02); §2–§6 are owed by
[#2555](https://github.com/MedakaLang/medaka/issues/2555) and are listed here only as the
boundary this document commits to. Written in the register of `DICT-SEMANTICS.md` and
`EFFECTS-SEMANTICS.md`: theory-first, an audit target, and a disagreement with the
implementation is a finding to triage, not a constraint on the rule.

## 0. Purpose, and the boundary

`DICT-SEMANTICS.md` §4 writes its elaboration judgment `P ∣ Γ ⊢ e ⇝ e' : τ` on top of
"ordinary Hindley–Milner rules" it never states, and `EFFECTS-SEMANTICS.md` §6 extends a
generalization it likewise assumes. The 2026-09-02 typechecker survey (its report is linked
from `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` § SURVEY AMENDMENT, SA-11) found that
unification, the occurs check, generalization levels and instantiation appear in no spec at
all, and that the two HM mechanics that *are* specified — the value restriction and `Num`
defaulting — are specified only because a defect forced each. This document is the missing
core.

**Boundary, decided before writing.** This document covers the *unqualified* core only:
monotypes, unification, the occurs check, generalization by level, instantiation, the
value restriction, and let-polymorphism scheduling over binding groups. It does **not**
carry a predicate context — `Forall` in the implementation is `∀ᾱ μ̄. τ` with **no** `P`;
predicates live in a separate obligation channel governed by `DICT-SEMANTICS.md` §4, and
`instantiate` here instantiates *no* context. Effect rows on arrows are part of the
monotype grammar (§2) but their subsumption, escape and laundering rules stay in
`EFFECTS-SEMANTICS.md` §5–§6. Two deliberate holes in row unification (the closed~closed
arm and the same-tail arm) are stated in §3 as **proof obligations discharged elsewhere**,
never as unification rules, because that is what the implementation's own comments say and
the survey confirmed.

## 1. The value restriction at every binding (normative)

**Rule (gen-value).** A binding generalizes — quantifies the type and effect variables of
its inferred type that are not free in the environment — **iff its bound expression is a
syntactic value**, where *syntactic value* is exactly the set `DICT-SEMANTICS.md` §4.1 G2
defines: a literal, a variable, a lambda, or a construction (tuple, list literal, record
construction, or an application of a declared data constructor) every part of which is a
syntactic value, modulo location and ascription wrappers, with a mutable-cell constructor
admitted at no position. A clause with parameters is a value (it is a lambda). Everything
else is *expansive* and stays monomorphic: its free variables are lowered to the enclosing
level and no later use may instantiate them differently.

Six clauses make the rule total, each the site of a measured defect:

1. **The decision is per binding, and membership in a binding group grants no exemption.**
   Binding groups (SCCs of the dependency graph, `DICT-SEMANTICS.md` §6.2 T1) schedule
   inference; they do not license generalization. A zero-argument expansive member of a
   mutually-recursive group — `cell = Ref (helper 0)` beside `helper n = … cell …` — is
   expansive, and its siblings with parameters are values on their own account. The
   implementation's former rule "a multi-member group is always a function group" was
   [#2554](https://github.com/MedakaLang/medaka/issues/2554): `check` printed
   `cell : Ref (Option a)` and the native binary read a boxed string as an integer.

2. **A type signature grants no exemption.** Whether an expression is a value is a fact
   about its syntax, never about its type: a signed binding `f : a -> a` whose RHS is an
   application is expansive even though its unified type is an arrow, because the
   application runs before the arrow is returned and may allocate. `weird : a -> a;
   weird = mk ()` shared one cell across every instantiation and segfaulted the native
   binary — [#2556](https://github.com/MedakaLang/medaka/issues/2556). A point-free
   definition is made a value by eta-expansion: `maximum xs = fold step None xs`.

3. **Partial application is expansive.** `fold step None` is an application, not a value,
   even when its head is a function of greater arity that would not run its body. This
   document does *not* adopt an arity-directed relaxation: it would make value-hood a fact
   about the callee's definition rather than the bound expression's syntax, which is the
   #1093 shape §4.1 G2 forbids. If such a relaxation is ever wanted it is a change to G2's
   set, taken there, with a fixture that discriminates it. G2's condition on references
   that take evidence does read the definition an instance selects, but only to refuse:
   it never makes a value of an expression whose form is not one's.

4. **A declared polymorphic signature over an expansive body is a definition-site
   error, never a silent narrowing.** If a binding's signature quantifies a type,
   row or authority variable (with or without a context), or writes a context over no
   variable (`r : Eq Int => Ref Int`), and its bound expression is expansive, the
   binding cannot generalize to what it declares; the implementation rejects it there
   (`T-SIG-OVER-EXPANSIVE`), naming the remedy: give the binding a parameter, or write
   the monomorphic type. It must not accept the signature and then narrow the binding
   to its first use (#830's shape), nor export the declared scheme over a monomorphic
   body — the latter is what made `sumOf : (Foldable t, Num a) => t a -> a; sumOf = fold
   (+) 0` pass `check` and crash `build` on an unbound dictionary witness. A program with
   a binding so rejected has no output, and its uses are read at the declared type, so that
   the one mistake is reported once. This retires
   the "point-free constrained CAF" (Phase 89): under dictionary elaboration such a
   binding would become a function of its evidence, re-evaluated per use and never
   memoized, which is exactly the evaluation move `DICT-SEMANTICS.md` §4.1 G3 says is
   neutral only for G2's value set. Ruled 2026-09-02: spec as written; write
   `sumOf xs = fold (+) 0 xs`.

   A variable is judged alike whether or not it has been rewritten into a marked node,
   so `callMin : Ord a => a -> a -> a; callMin = min` generalizes under every verb: it
   keeps its constraint. A variable that takes a dictionary and keeps no constraint is a
   value only where the definition its instance selects is one (§4.1 G2), and the
   diagnostic then names it.

5. **A declared variable stays out of older monomorphic bindings.** A binding clause 1
   keeps monomorphic has one type for the whole program. A body checked under a
   contract (a signature, a method declaration or default, an impl head) may not solve
   that type to a type, row or authority variable the contract leaves to its caller:
   `bus = run 1; send : Handler e -> <e> Unit; send h = bus h` is rejected at `send`.
   Solving a variable lowers what it is solved to, to its own level, for all three
   sorts, so the escape shows as a declared variable at or below the enclosing level.
   Publishing `send` at every `e` would let two uses exchange a value through `bus` at
   two types.

6. **An exported binding leaves no type variable and no effect row open.** A variable that a binding clause 1
   keeps monomorphic leaves open belongs to that binding's module: a later use in the same
   module, in any body, may still fix it. When every body of the module is read, an open
   integer literal's variable is defaulted (`DICT-SEMANTICS.md` §6.3), and an exported
   binding whose type or context still holds an open variable is an error at the binding
   (`T-EXPORT-OPEN-TYPE`): `export cell = Ref []` needs a signature such as
   `cell : Ref (List String)`. The binding may be the value itself or a function that reads
   a private one (`export get () = cell.value`); the signature goes on the value. Otherwise
   the first importer checked would fix the variable for every other one, and a module's
   verdict would depend on the order of imports elsewhere
   ([#6031](https://github.com/MedakaLang/medaka/issues/6031)). OCaml has the same rule at
   the end of a compilation unit.
   - *Exported* is what an importer can name: a declaration marked `export` or
     `public export`. An `export import` adds nothing to judge, since the source module's
     own exports were judged there. A module is judged alike whether it is an entry or is
     imported, so checking one file and building the program that loads it agree.
   - An exported `main` is not judged. It is the program body, which no other binding may
     read, so `export main = exit 0` is accepted; what its type leaves open is published at
     `Unit`, and an open row at the pure row, so its type does not depend on an importer.
   - A variable only private bindings hold is accepted. The module's test sibling may use
     such a binding, and its use fixes the variable: the sibling is the one module that sees
     private names, so no second module can disagree with it.
   - An input of a REPL session is not judged here: the session refuses to keep a binding
     whose type is open, with its own message.
   - An open effect row takes its least solution over the uses in the module. One no use
     constrains is the pure row in the module and quantified in the published scheme where it
     stands only at covariant positions, and is the same error elsewhere (`EFFECTS-SEMANTICS.md` §4.1 and "The value restriction"). An open authority is
     `T-EXPORT-UNSOLVED-AUTHORITY`, which a binding that leaves both open reports alone.

**Where it is enforced.** `sccSchemes` (`grep -n 'sccSchemes :' compiler/types/tc_groups.mdk`)
gates each member on `memberVerdicts` → `valueObstacle` and nothing else; local
`let`/`where` bindings go through `genBindingRestricted` with the same predicate
(`localIsValue`, G2). A member that is not a value leaves its variables to the enclosing
scope before any other member of its group generalizes, so a function that mentions one
may not quantify it, in whichever order the two are written. Clause 6 is `closeExports`
(`compiler/types/tc_module.mdk`), pinned by `compiler/types/export_open_type_test.mdk`. The
others are pinned by
`test/typecheck_error_fixtures/value_restriction.mdk`, `value_restriction_scc.mdk` and
`value_restriction_sig_pointfree.mdk`, `value_restriction_sig_expansive.mdk`,
`value_restriction_sig_row.mdk` (clause 4), `value_restriction_sig_row_escapes.mdk`,
`value_restriction_method_escapes.mdk` (clause 5, `escapedVariables` in `tc_unify.mdk`) and
`value_restriction_sig_variable_ok.mdk` (the positive control: a bare variable under a
constrained signature generalizes), `value_restriction_sig_instance.mdk` (a variable
evaluated at an instance), gate `test/diff_compiler_fmt_test.mdk`'s
`typecheckErrorFailures`; the
eta-expanded `test/build_diff_fixtures/{pointfree_caf,sum_twocstr}.mdk` and
`test/ported/test_eval_ported.mdk` (`myMax`) are the retired shape's former fixtures.

**Relation to G3.** `DICT-SEMANTICS.md` §4.1 G3's evaluation-timing argument is contingent
on the value set being exactly G2's set. This rule is what makes that contingency hold at
the top level: with the two exemptions gone, no binding generalizes whose evaluation could
be observed.

## 2. Monotypes and schemes — owed (#2555)

`TVar` over union-find cells, `TCon` carrying declaration identity, `TRigid`, `TApp`, `TFun`
with an effect row, `TEff` index slots; tuples as saturated `__tupleN__` spines; `Scheme`
without context. To be written from the survey's `W2-C` §1.

Conformance fixtures: [hm_core_property_test.mdk](../../compiler/types/hm_core_property_test.mdk) props `re-annotating a binding with its inferred scheme is accepted and re-infers it` and `a binding containing an integer literal is principal and generalizes`.

## 3. Unification — owed (#2555)

Structural, symmetric, equality-only; the occurs check fused with level lowering; the
`TApp`/`TApp` arm parameterized on the declaration environment `Δ` (variance); the two
row-unification relations (arrow rows, subsumption-permissive; index rows, invariant) with
the closed~closed and same-tail arms stated as obligations discharged by
`EFFECTS-SEMANTICS.md` §5/§6's declaration-time checks. From `W2-C` §2.1–2.3, §2.6, §3.4.

Conformance fixtures: [hm_core_property_test.mdk](../../compiler/types/hm_core_property_test.mdk) props `swapping the operands of an equation-forcing construct keeps its verdict` and `an equation between a type and a proper part of itself is rejected`.

## 4. Generalization and instantiation — owed (#2555)

Levels; `gen` quantifying variables deeper than the current level; `inst` as fresh
substitution, **plus** the Medaka-specific re-opening of closed rows at covariant positions,
stated as its own rule. From `W2-C` §2.4–2.5.

**Closed variables.** The scope of a variable a scheme quantifies ends when its binding
generalizes, that of a variable a signature declares when the body is checked, and that of an
authority a pattern opens when its arm ends (`EFFECTS-SEMANTICS.md` §4.1). From then on no
variable older than the scope may be bound to a type, a row or an authority that names it. The
rule is about the equation and not about its source: a goal decided after the binding closed, a
join or a held field read makes one as unification does, and it is an error there
(`T-TYPE-TOO-GENERAL`, or `T-AUTHORITY-ESCAPE` for an opened authority). A variable made inside
the scope may still be bound to such a term. The implementation gives a closed variable a level
above that of every open scope (`closedLevel`, `compiler/types/effect_authority.mdk`), so the
level lowering that every binding of an older variable does is where the rule is checked
(`loweredLevel`, `compiler/types/tc_unify.mdk`), and a closed variable is itself bound to
nothing (`bindVar`, `bindRow`, `substituteIndexLinked`, the same module).
`test/dict_fixtures/opened-goal-stored-rejected.mdk`,
`test/dict_fixtures/goal-names-declared-row-rejected.mdk` and
`test/dict_fixtures/goal-names-declared-authority-rejected.mdk` are refused by it. A declared
variable that an older binding holds when the body ends, before its scope has closed, is refused
there (`checkSigsEscaped`, `compiler/types/tc_groups.mdk`):
`test/dict_fixtures/goal-declared-type-stored-rejected.mdk` and
`test/dict_fixtures/goal-declared-authority-stored-rejected.mdk`.

Conformance fixtures: [hm_core_property_test.mdk](../../compiler/types/hm_core_property_test.mdk) props `a generalized binding is usable at two distinct instances and at no non-instance` and `a lambda-bound variable is monomorphic and its let-bound twin is polymorphic`.

## 5. Binding groups — partly owed (#2555)

Tarjan SCCs over the reference graph, dependencies first, where a reference to a **signed
member that is a function where it stands** adds no edge (Haskell 2010 §4.5.1-2). Such a
member is in scope at the scheme it declares while the SCC it belongs to is inferred, so an
unsigned member generalizes before the signed ones that use it: under `f : a -> a`,
`f x = const2 x (g (Box x))` and `g y = const2 y (f y)`, `g : b -> b`
(`test/dict_fixtures/recursive-group-unsigned-member-principal.mdk`). A member is a function
where it stands when every clause has a parameter or is a lambda. A signature does not say
what forcing any other member performs, so a reference to one keeps its edge
(`bindingGroups`, `compiler/types/tc_module.mdk`).

Owed: the per-group order infer → exit level → default →
ambiguity → generalize, which is `DICT-SEMANTICS.md` §6.3 D1 realized. From `W2-C` §2.8.

Conformance fixtures: [hm_core_property_test.mdk](../../compiler/types/hm_core_property_test.mdk) props `a binding group is monomorphic inside the group and generalized after it`, `a signature admits polymorphic recursion` and `every member of a group with a signed member generalizes at its principal type`.

## 6. Defaulting — owed (#2555)

`DICT-SEMANTICS.md` §6.3 D1–D4 own the rule; this document will state only the placement
relative to §4 and §5.
