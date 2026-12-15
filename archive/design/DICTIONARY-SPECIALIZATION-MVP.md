# Bounded dictionary specialization

**Status:** Implemented with bounded automatic selection and the generic ABI.

## Problem and evidence

A small recursive function compiled once for several dictionaries can keep an
indirect method call inside its loop. In particular, `map.get` serving both
`String` and `Int` callers retained dictionary dispatch and allocated `Some`
results that handwritten String lookup let LLVM eliminate. A String-only control
already compiled as efficiently as handwritten lookup; it is not evidence for
adding specialization. Reproduction and final numbers live in
`compiler/PERF-RESULTS.md` and `scripts/bench_dictionary_specialize.py`.

The objective is to let ordinary stdlib calls replace the manual String descent
in `compiler/support/ordmap.mdk`, without changing the language, ABI or layouts.

## Precedents and chosen scope

[GHC's specializer](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/using-optimisation.html)
creates copies for known class dictionaries. Its documentation warns that
aggressive cross-module specialization can greatly increase code size.
[OCaml Flambda](https://ocaml.org/manual/5.3/flambda.html#s%3Aflambda-specialisation)
specializes recursive functions using invariant argument information, retaining
the arguments while simplifying operations inside the copied body. It assesses
benefit against duplication cost. These precedents support a separate IR pass,
bounded duplication, and preserving generic code for unsupported callers.

`ir/core_specialize.mdk` implements a deliberately narrower version:

- Eligible functions are small, self-recursive, top-level functions with exactly
  one leading dictionary parameter that use that given: a method dispatched
  through it, or the given passed on as the one dictionary of another
  function's occurrence (`run` handing its `Vec a` to `step`).
- A saturated call with a closed, prerequisite-free `RKey` can select a worker.
  Superclass evidence must also be closed and prerequisite-free and is retained
  in full. A given, projection, local route or parametric instance falls back.
- The worker retains every argument and its generic representation. Direct
  method uses of the selected given become calls with the known evidence, and
  another function's occurrence that receives the given as its one dictionary
  receives the selected instance instead, so LLVM sees a constant dictionary
  there. Other dictionary uses and projections stay generic.
- Recursive calls enter the worker only when they pass the same given. Calls
  with different evidence still enter the generic function. Partial and
  first-class calls are not selected by the caller rewrite.
- Scoped traversal protects shadowed function and witness names. Method context
  arguments, source locations, expression order and partial-application timing
  are retained. The existing finish passes recompute arity, tail and binder facts.

This is dictionary specialization, not type/layout monomorphization. LLVM can
then inline concrete methods and eliminate allocations. No allocation reduction
is promised by the IR rewrite alone.

## Policy and identity

`SpecializeBudget` separates selection limits from `specializeWorker`, the
transformation. Defaults admit at most 96 expression nodes per body, six workers
per function, 64 workers and 4096 added expression nodes per program; the
compiler's own build selects 29 and meets none of the limits. Original call
sites are visited once in deterministic order, then each worker's sites, in
creation order. Recursion is a cheap benefit heuristic, not a hotness profile.
`@noinline` functions are excluded. Identical target/evidence combinations reuse
a worker; length-prefixed keys retain the entire superclass tree.

Expression counts are a cheap duplication estimate: they do not count pattern
size or bound emitted bytes. First-come selection can miss useful workers after
other functions exhaust the budget. The self-compilation gate pins the String
`map.get` and `map.has` workers in the compiler's current closure, protecting the
OrdMap delegation above without granting these functions optimizer priority.

Workers have generated symbol origins and collision-checked names. Original core
prelude bodies and all original impl bodies are not rewritten. Workers belong
to the program, so the separately compiled prelude remains independent of its
callers. A body absent from Core cannot be specialized.

Source binder ids are shared with the original, as for default-method copies:
the source's runtime-type facts remain exactly true because no representation,
parameter or return convention changes. A future unboxing transformation must
introduce distinct binder identities and appropriate facts rather than reuse
this rule.

## Extension points and limits

Profiles or better cost estimates can replace the selection policy without
changing worker construction. Supporting additional dictionaries, parametric
instance prerequisites, superclass projection reduction, local functions or
mutual recursion each needs its own evidence and tests. Separate compilation
beyond the current prelude requires explicit ownership and body-availability
inputs. None is needed for the measured map-lookup case.

Sibling tests judge selection, evidence, scope, budgets and source identity.
The dispatch-shape gate checks generated worker bodies and executes the scalar,
recursive and partial-call cases. The engine fixture pins its answer independently
as `True`, exercising native, eval and Wasm. Self-compilation must reproduce its
IR; instruction counts, allocation, code size and build cost judge usefulness.

## Developer report

Run `MEDAKA_SPECIALIZE_REPORT=1 ./medaka build program.mdk -o /tmp/program`.
The LLVM and Wasm module emit entries write the report to stderr; normal output
and generated code are unchanged. Unset or `0` avoids collecting events; other
values fail with a usage diagnostic. Library callers can use
`specializeWithReport` or `lowerProgramEmitReported` to receive the report as a
value without IO.

The versioned text frame lists limits in the order body expressions, workers per
function, total workers, total added expressions. Each decision names its
caller, target, full dictionary routes (including prerequisites and superclass
trees), worker if any, expressions added at that event, and cumulative workers
and expressions consumed. `selected` consumes budget; `reused` does not. Names
are quoted using the Core serializer's escaping. Events retain the selector's
order: original bindings and clauses in list order, expressions postorder,
children left to right. No timing, addresses or map iteration order enter the
report.

The report covers original dictionary **application sites**, plus one
`prelude-body` event per untouched prelude binding. It does not enumerate
first-class dictionary values, original impl bodies, calls removed before this
pass, or calls inside newly generated workers. Counts are static selection
counts, not dynamic call frequencies or retained machine-code counts.

The first applicable rejection is reported: `shadowed-target`,
`body-unavailable`, then function eligibility (`noinline`,
`dictionary-parameters`, `body-limit`, `clause-arity`, `not-self-recursive`,
`no-given-use`), call evidence (`dictionary-arguments`,
`open-or-required-dictionary`, `unsaturated-call`), and selection limits
(`worker-limit`, `per-function-limit`, `added-expression-limit`,
`worker-name-collision`). Reuse precedes budget checks. A skipped event adds
zero expressions, even if a candidate body exists. `missing-origins` and
`untyped-lowering` explain whole-pass skips. These reasons describe today's
policy; they do not imply that broadening eligibility would be profitable.
