# Local bindings: one rule for a function wherever it stands

**Status:** stage 0 (the position test) is built, 2027-01-02. Stages 1 to 4 are not
started. The one open decision was settled the same day as option A under
decision-triage; Val can overturn it.

## The law

*A local binding obeys the rules of a top-level binding. The type written on it is its
signature. Any difference is listed, with its reason.*

It extends [DICT-SEMANTICS §4.1](../spec/DICT-SEMANTICS.md), which already says this for
dictionaries, and applies law A4 of `compiler/ARCHITECTURE.md` (one fact, one producer) to
the question "what does this binding promise".

`test/binding_positions_test.mdk` holds it: one table of functions, each placed at the top
level, in `where`, in `let` and `let rec`, two levels deep, and as the helper of an
instance's method. A row states one answer and every position owes it. Its `exceptions`
are the list the law asks for; one that no longer holds fails the test.

## Why: the causes, counted

83 issues up to 2027-01-01 are about a local function (`where`, a `let` function, `let
rec`). 24 are about `where`, 11 about `let rec`, 48 about any local function. Five were
open.

| Cause | Issues | Open | Last opened |
|---|---|---|---|
| Dictionaries not passed to a local, and the workaround for it | 21 | 0 | October |
| The parser, `fmt`, lint and the editor treat each form separately | 17 | 0 | November |
| Back ends treat a local as its own shape: captures, tail calls, trap places, cost | 17 | 1 | December |
| A local's boundary settles or groups differently | 13 | 1 | December |
| Names looked up by spelling | 8 | 0 | November |
| The written type is not a signature | 5 | 3 | January |
| A local's effect row inferred wrongly | 2 | 0 | December |

The classes are a judgement; the cause of 38 issues is as its fixing commit states it, of
45 as the issue does. What they share: the top-level function is the case that was
designed, and a local one was added to each stage afterwards by separate code, which left
something out.

| Stage | Top level | Local |
|---|---|---|
| Parser | a signature line, then clauses | a signature line is refused, with a hint (#4895, local signatures are not accepted) |
| Syntax tree | the signature is a declaration | `LetBind` has no type, so no later stage can see one |
| Grouping | `bindingGroups`: a member with a signature is no dependency | `letGroupComponents` knows no signatures |
| Checking | `processSCC`, with the signature in scope first | three routes in `compiler/types/tc_infer.mdk`: `inferLetVar`, `blockRecLet`, `processLetGroup`; the type is a note on the expression |
| Holding to the written type | `checkSigsTooGeneral`, `checkWrittenContext` | `heldToWritten` and its helpers in `compiler/types/tc_local_binding.mdk` |
| Generalizing | DICT-SEMANTICS §4.1 | the same rule since 2026-09-26 |

What is missing is the last cause. At the top level `g : T` is a promise that holds while
the body is checked, so a recursive call may use `g` at another type. In a `where`,
`g : T = x => …` is a note on the right-hand side. So a local that calls itself at another
type, or at another bounded path, is refused, and what the note promises has to be
enforced afterwards by code of its own.

## A goal nothing can answer

One difference is of the language and stays. A goal inside a binding can be answered by an
instance or by a given, and which of them exist depends on who can use the binding. A
top-level binding with no signature takes an open goal into its type, and a module that
imports it can have the instance; the local bindings inside it pass their goals on through
their uses. A goal no use passes on can be answered by nobody.

DICT-SEMANTICS §4.2 OD2 states the rule, `goalAnswerable` in
`compiler/types/tc_solve.mdk` is the one judgement of "could anything be this goal", and
`refuseUnanswerable` in `compiler/types/tc_solve_check.mdk` decides where a local's goal is
refused. Two mistakes were made here, and both read a local binding as if its block were
the whole program: a given was not asked (#6371, a constraint is not seen from an unsigned
local), and the importer's instances were forgotten.

## The stages

Each can merge alone.

| Stage | What | Status |
|---|---|---|
| 0 | The position test | built |
| 1 | `LetBind` gains an optional type. A signature line in `where` and `let rec g : T = …` parse and print, and mean what `g : T = …` means today. Closes #4895 | not started |
| 2 | The written type is in scope for recursion and for siblings, and its variables have the meaning decided below. Closes program 5 of #6286 (a local function loses a path bound) | not started |
| 3 | One checking path for local bindings in place of three. `heldToWritten`, `heldMember`, `widenedAuthorities`, `widenedArguments`, `widenedAtom` and `refusePastWrittenRow` go | not started |
| 4 | The loops that stand at the top level only because of this go back into `where`, and the comments in `stdlib/process_async.mdk`, `stdlib/stdio_async.mdk` and `stdlib/signal.mdk` are corrected | not started |

The owner of stage 2 is `compiler/types/tc_signatures.mdk`: `contractBinding` already turns
a written type into what a recursive call sees. It needs two additions: the variables of
the enclosing signature, which must not be made general again, and a check of one signed
member that both `processSCC` and the local path call. Extract that check first, with no
change in behaviour; if it is copied instead, stage 2 repeats the mistake this design is
about. Stage 2 measures `check` in CPU seconds before and after.

The path rules need their own text before stage 2: EFFECTS-SEMANTICS calls the binder
`(p : String)` of a signature local to that signature, and under the decision below an
enclosing signature's binder is in scope in the body.

Not part of this: better inference for a function with no signature (#5759, a `where` loop
of effect steps is refused; program 2 of #6286). It affects every position alike. After
stage 1 the error can say "write a signature", which then works everywhere.

## The decision: what a name in a local type means

**Option A, adopted 2027-01-02.** A name the enclosing signature uses is that same
variable. A new name is the local binding's own, and is held fixed.

- Sharing applies to every type written in a body: a local's signature, an expression's
  annotation and a parameter's. In an instance's method the variables of the instance's
  head are in scope the same way.
- Holding a new name fixed applies to a binding's signature only. In an annotation on an
  expression or a parameter a new name still stands for whatever type is there.
- Effect rows and path binders share the same way. A `(p : String)` written in the local
  type shadows the enclosing `p`.
- A local context may state an enclosing constraint again.

What was not chosen: today's rule, where a name is the local's own unless the body ties it
to an enclosing one (its meaning is known only after the body is checked, so a recursive
call cannot use it); and "always the local's own" (a local could not name an enclosing type
at all).

Other languages. Elm quantifies implicitly and has no `forall`, and does exactly A. OCaml
scopes a named variable to the whole top-level phrase, so it agrees with A on a shared
name; a new name is a placeholder there, and `'a. …` is the promise. In GHC a shared name
is the same variable only under an explicit outer `forall`; without one it is a fresh
variable even with `ScopedTypeVariables` on, which is a known trap (GHC issue 9244). A Rust
nested `fn` cannot name the outer parameters.

What A costs:

- `size : List a -> Int` inside `f : a -> …`, used at two types, is refused until `a` is
  renamed.
- A local inside a function with no signature cannot name that function's type.
- Three bindings in two fixtures are refused and have to change: `before.y` and `after.y` in
  `test/engine_fixtures/annotation_beside_literal_pattern.mdk`, and `free.g` in the accept
  fixture of local written rows (`local_written_row_accept.mdk`).
- `r : Ref (Option a) = Ref None` in a local is refused, as at the top level.

The errors of stage 2 have to say which case it is:

- a shared name used at a second type: point at the local's signature, and print it with
  the name changed to a free one;
- a new name the body ties to an enclosing value: "write `a`", the enclosing name.

## Adopted, for Val to overturn

- A signature line is accepted in `where`.
- A local with no signature keeps generalizing (DICT-SEMANTICS §4.1). GHC stopped doing so
  because of GADTs and type families, which Medaka does not have.
- A local `Ref` whose type is more general than its value is refused, as at the top level.

Two passages of the specs change with stage 2: the enclosing-variable rule in
DICT-SEMANTICS §3, and the sentence of EFFECTS-SEMANTICS that sends a local that calls
itself to the top level.
