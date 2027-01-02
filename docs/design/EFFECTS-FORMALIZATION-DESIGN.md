# Effects formalization: design and first numbers

**Status:** scope chosen by Val on 2026-12-30: the model, its proofs, the hole corpus and
the measurements (option A of section 7). Re-checking every compile is decided later, with
a measured cost. Stage 1 of section 6 is in the tree: `formal/effect-core/`, built by the
`formal` job of CI, and the hole corpus. The first slice of stage 3 is in the tree too: the
compiler is set beside the model on generated programs each night
(`test/formal_agreement.sh`). This document answers the
request of 2026-12-29 for a formalized and verified algorithm for effects that the
implementation can be checked and measured against.

## 1. Summary

**Proposal.** Write the rules of the effect system as a small language in Lean 4, called
Effect Core here. Prove that a program its checker accepts asks the runtime only for what its
row admits. Measure the compiler against that model with generated programs and with a check
of what a running program actually asked for. A further step, re-checking the answer of every
compile with the proved checker, is held back until its cost has been measured on one module.

**The numbers behind it.**

| Measure | Result |
|---|---|
| Issues read and classified | 679 of the repository's 3,983 |
| Issues about the effect system | 231 |
| Holes among them (an unsound accept, or a run-time escape) | 71 |
| Holes of a kind the model addresses | 49 (69%): 13 by the proof, 26 by re-checking the compiler's answer, 10 by checking a run's requests |
| Holes outside any model of the rules | 22 (31%) |
| Honest programs refused | 71 issues, 60 of them in the static check |
| The spike | 2,478 lines of Lean, three theorems, nothing left unproved, written in about 18 minutes, builds in 5 seconds |

Three things stand out.

1. July's holes were all in the type rules. December's are not: of 15 filed, none is the
   compiler misapplying a known rule, 4 are rules that were wrong or undecided, 2 are run-time
   enforcement, and 9 are tools, the host or a primitive's row (section 2.3).
2. Proof writing is not what limits this work. Deciding what each surface construct means in
   the model is, and each such question the spec does not answer is a finding.
3. Re-checking every compile is the costly part: the typechecker keeps no type per expression
   and no record of what a polymorphic name was instantiated at, and the tree that is compiled
   carries no types (section 4.3).

## 2. The hole history

### 2.1 Method

Two passes over issue titles picked 679 issues: 301 from the 829 that mention "effect" or
carry `ws:soundness`, and 378 more from the other 3,154 by a wider vocabulary (authority,
bound, policy, manifest, row, link and so on). Three Sonnet agents classified each issue from
its title, labels and the first 3,800 characters of its body, under a written rubric
(`formal/effect-core/history/RUBRIC.md`). The table is
`formal/effect-core/history/CLASSIFICATION.tsv`.

Checks on the classification:

- 43 issues were classified twice by different agents. They agreed on whether the issue is in
  scope for 42. Of the 24 both put in scope, they agreed on the kind for 21 and on what would
  have caught it for 20.
- I read 16 issues myself and the one-line reason of every hole row. I changed 6 rows, all of
  them rows the agents had marked low confidence or disagreed on. Five changes are marked `ADJ`
  in the table; the sixth, #3648 (a project's own test that scans source text), was dropped
  as out of scope.
- Of 60 issues sampled from those the first title filter passed over, 3 were in scope and none
  was a hole.

### 2.2 What would have caught each hole

| What went wrong | Holes | Labelled S0 | What catches it |
|---|---|---|---|
| The rule was right and the compiler did not apply it somewhere | 26 | 17 | Re-checking the compiler's answer with a small proved checker |
| The rule itself was wrong, missing or undecided | 13 | 11 | The proof: it does not go through for a wrong rule |
| The runtime's enforcement departed from the row | 10 | 6 | Comparing a run's requests with the row and with a model of the run-time bound |
| A tool kept its own copy of a comparison | 2 | 1 | One comparison function, the proved one |
| A primitive's declared row was wrong | 4 | 2 | Nothing here: the model takes the rows of primitives as given |
| A tool answered without checking (files it never read, a key it ignored) | 9 | 4 | Nothing here |
| The host beneath a request (a link swapped between check and open, `LD_PRELOAD`, a resolver) | 3 | 0 | Nothing here; kernel confinement is the backstop |
| A design choice the proof would accept as written | 4 | 0 | Nothing here |
| **Total** | **71** | **41** | |

Examples of each of the first three rows:

- Rule not applied: #803 (an impl's own effect absorbed into the method's effect variable),
  #1094 (an effect-kinded argument slot not checked at unification), #5292 (impl selection
  ignored the arrow rows of the head). Eleven of the 26 are at interface dispatch.
- Rule wrong: #3501 (a text appended to a variable's value kept the variable's authority),
  #1121 (row widening ignored a datatype parameter's polarity), #6027 (append extended the
  bound's spelling, not the values it admits), #5926 (the order of an unlabelled qualifier was
  undecided).
- Run-time enforcement: #3645 (the grant was the call's own element, not the declared bound),
  #5296 (no bound installed for a row that only an effect index carries), #6183 (a pattern
  check through a repointed link).

Five of the 26 "rule not applied" holes are caught only if the checker reads the written
signature itself: #1028, #1069, #3544, #3626, #4828. In each the compiler misread what was
written, so a checker handed the compiler's reading would agree with it.

### 2.3 By month filed

| Month | In scope | Holes | Rule not applied | Rule wrong | Run time | Outside |
|---|---|---|---|---|---|---|
| 2026-07 | 25 | 16 | 13 | 3 | 0 | 0 |
| 2026-08 | 12 | 7 | 2 | 1 | 0 | 4 |
| 2026-09 | 63 | 20 | 6 | 5 | 3 | 6 |
| 2026-10 | 19 | 4 | 0 | 0 | 1 | 3 |
| 2026-11 | 21 | 9 | 5 | 0 | 4 | 0 |
| 2026-12 | 91 | 15 | 0 | 4 | 2 | 9 |

December's 91 issues are mostly honest programs refused (36) and wrong diagnostics (32). A
reference checker finds the first kind mechanically: a program it accepts and the compiler
refuses.

### 2.4 Limits of this measurement

- A hole found and fixed inside a pull request's review never became an issue. That is where
  a misapplied rule in new work is caught today, so the zero for December understates that
  class.
- "What would have caught it" is a judgment. Two classifiers agreed on it for 20 of 24.
- The title filters can miss issues. The sample in 2.1 bounds this loosely.

## 3. The spike

The Lean project is `formal/effect-core/`. It uses Lean 4.37.1 with no library beyond core.

### 3.1 What it models

- Texts, patterns (an exact text, or every text with a given prefix), and an authority as a
  finite set of patterns.
- Authority terms with variables, the order on them under the variables' bounds, and the rule
  for `++`.
- Rows with a `FileRead` authority, `Stdout`, and row variables.
- Types: `Unit`, `String @q`, and functions with a row.
- Explicit terms. Every binder is annotated and every use of a top-level function writes what
  its authority variables and row variables stand for. Top-level functions have bounded
  authority binders and row variables.
- A run with fuel that returns the list of requests made, whatever the outcome. A run that is
  cut short or goes wrong still answers for what it asked before.

The second part adds the run-time file bound. Each call pushes a frame holding the file
elements of its callee's row. A row with a variable takes the variable's part from the
function value, which carries what its variables were given where it was used (the hidden
grant of PR #6186). A call may also carry the written elements of the function it stands in
(the owner frame of PR #6188).

### 3.2 What is proved

1. `EffectCore.program_sound`. If every function of a program checks and `main` checks at a
   row, then at every fuel every request in the run is one that row admits. For a row with no
   variable left, every path read lies in the written patterns and nothing is printed unless
   `Stdout` is written.
2. `EffectCore.Frames.program_sound`. The same, and the text of every request is one that
   every frame in force admits. For patterns read as texts, which were all the model had at
   first, this said that a refusal at run time means a link led out of a bound, never that
   a grant was passed short. Of a path pattern it says how the path is spelled, and a `..`
   the checker did not see is refused too (`Frames.seen_granted`, section 6, stage 2).
3. `EffectCore.Frames.call_frames_in_force`. While a callee runs, at any depth, the frame of
   the call, its owner frame, and every frame already in force are among the frames of each
   request. No typing is involved; this states what the runtime must do.

Also `infer_sound` (what the checker accepts, the rules derive) and `catKeep_unsound`
(section 3.4). Only soundness is proved: accepted implies safe. That the checker accepts
everything the rules allow is not proved and is not needed for the security claim.

`#print axioms` on each theorem lists only Lean's standard three (`propext`,
`Classical.choice`, `Quot.sound`). There is no `sorry` in the project.

### 3.3 Size and time

| Part | Lines | Definitions and types | Theorems | Written in | Rounds of compile and fix |
|---|---|---|---|---|---|
| Static rules (5 files) | 1,307 | 52 | 34 | 5 min 50 s | 2 |
| Run-time frames (2 files) | 1,171 | 24 | 31 | 12 min 28 s | 0 |
| Examples and one refuted rule (3 files) | 211 | | 1 | within the above | 0 |

A clean build takes 5.1 seconds. The toolchain is 3.4 GB on disk. The times are from file
times; they leave out the design thought before the first file and the toolchain install.

To believe the theorems a reader has to read the definitions of texts, patterns, rows, terms
and the run, and the three statements: about 320 lines. The checker is not among them. It is
proved, not trusted.

### 3.4 What the spike showed

1. **It caught an error of mine.** Reading spec section 4 closely enough to write the `++`
   rule showed that item 1 of #6214 (hunt round 18 leftovers), which I had filed the day
   before, was wrong: the spec gives `"cfg/*"` for `"cfg/." ++ name` on purpose. I withdrew
   it. A hunt cannot check its own finding against the rules. A model can.
2. **A wrong rule fails at once.** The rule behind #3501, written as a definition, is refuted
   by a nine-line theorem (`catKeep_unsound`). The rule the spec has now is proved
   (`ATm.cat_sound`).
3. **Historical holes are refused.** Five shapes, reduced to this fragment, are refused by
   the checker: #803 (`each`), #814 (`hide`), #1121 (`takesPure` where `takesLoud` is
   expected), #3382 (`sneaky`), #3501 (`ext`). They are in `EffectCore/Examples.lean`.
4. **The run-time bound rests on one invariant that was not written down.** The frames in
   force are never narrower than the row of the code running under them (`Wide`). Passing the
   tail's grant as a hidden argument is what makes it hold. The checker's condition for an
   owner frame is what keeps it: the call's row has no variable and lies within the owner's
   elements.
5. **It bears on a queued decision.** That condition also holds for a read written inside a
   lambda (the `steps` example in `EffectCore/Frames/Examples.lean`). So the lexical rule
   proposed for reads in a lambda that also runs the callback cannot refuse an honest program
   on a tree with no links. Its known cost, a lambda that outlives its function, is about
   links, which the model does not have yet.

### 3.5 What the spike leaves out

Labels other than `FileRead` and `Stdout`, and the `Set`, `Unit` and `Product` domains. Path
normal form (`.`, `..`, `//`) and string operations other than `++`. Type polymorphism. Data
types, effect indices and the variance of parameters. Interfaces. References and `Mut`.
Recursion. Top-level lazy values and their forcing row. Tasks. Opened existential indices.
Links. The `Net` and `Exec` bounds. Policies and manifests as objects.

## 4. The design

### 4.1 Parts

1. **Effect Core, the model.** It grows from the spike until it covers what
   `docs/spec/EFFECTS-SEMANTICS.md` covers. The history sets the order: interfaces as records
   of functions (11 holes at dispatch); data types with effect indices and variance (#1094
   and its relatives #1098, #1121 and #5294, where a row under a slot, a container or a
   parameter was compared the wrong way); path normal form and the other string operations
   (7 holes); then references, the remaining domains and labels, lazy top-level values, tasks;
   then links and the `Net` and `Exec` bounds on the run-time side.
2. **The theorems.** Containment (3.2, item 1). The run-time bound (items 2 and 3). Each
   abstraction rule sound. A policy that covers a row covers every run under it, which ties a
   policy verdict to the same theorem. Section 9 of the spec lists these as "targets for a
   later proof/audit"; this is that proof.
3. **The checker.** Proved sound, and compiled from Lean to a program.
4. **The hole corpus.** Each of the 39 historical holes in the first two rows of 2.2, once as
   a core program the checker must refuse and once as the Medaka program the compiler must
   refuse. It also tests the model: a hole the model cannot express is a gap in the model.
   `test/effect_hole_fixtures/INDEX.tsv` lists the 39 and says, for each, whether it has
   both sides yet or which feature of the model it waits for. The core side is
   `formal/effect-core/EffectCore/Corpus.lean`; each entry has a control beside the hole,
   the same program with the one fault mended, which must be accepted.

### 4.2 Measuring the compiler and the runtime against it

- **Generated programs.** The model's generator builds programs in the fragment it covers.
  A function declares the row the model infers for its body with every comparison taken as
  passed. Its result keeps the inferred qualifier one time in two where that is one pattern
  with no variable, and is otherwise declared at the whole domain. So a signature can
  already lie where a body passes a value its callee does
  not take. For nearly one program in two (45% of those measured), one signature is also
  narrowed: a label, a pattern, the binder or the row variable dropped, a pattern narrowed
  or replaced by the binder, a result qualified, the rows of two arrows exchanged.
  Each function gets two drivers that apply it to arguments which keep what its signature
  says. The program is printed as Medaka source and given to the compiler.
  - Soundness: a driver whose run asks for something outside its declared row is evidence
    that a signature in the program lies. The compiler accepting such a program is a hole.
    There are no false alarms, because the run is the evidence.
  - The compiler accepting a program the model refuses, with no run leaving its row, is read
    by hand: a hole on a path no run took, or a place where the model is coarser than the
    compiler. The second is a change to the model.
  - Precision: a program the model accepts and the compiler refuses is an honest program
    refused.
- **A check of what a run asked for.** A runtime mode writes each request with the frames in
  force. A checker compares that list with the row and with what theorem 3 requires, on each
  engine.

The nearest precedent is AWS's Cedar policy language: a Lean model, proofs about it, and
random differential testing of the production implementation against the model. It does not
put a proved checker inside the product.

### 4.3 The step held back: re-checking every compile

GHC does a version of this (Core Lint re-checks the typed intermediate tree after each pass).
What it would take here, checked in the source at `main` 09fcb4abfc:

- `infer : TcEnv -> Expr -> Mono` (`compiler/types/tc_infer.mdk`) returns a type and
  records nothing per expression. After the check only schemes by name and local binders for
  hover survive.
- `instantiate` (`compiler/types/tc_unify.mdk:2798`) builds the substitution for a use and
  drops it.
- Types do carry what is needed (`TFun Mono EffRow Mono`, `TQual Mono Authority` in
  `compiler/types/repr.mdk`), in mutable cells that must be resolved when a module closes.
- Core IR, the tree that is compiled, carries no types (`CLam (List Pat) CExpr`,
  `compiler/ir/core_ir.mdk:83`). Dictionary routes and grant arguments are joined from side
  tables at lowering.

So the compiler would have to record a type for each binder and an instantiation for each
use, carry them through lowering (`compiler/ir/core_ir_lower.mdk`, 4,150 lines) so that the
term checked is the term compiled, and write that term out. `compiler/types/` is 107,169
lines in 99 files. I have not estimated this beyond saying it is the largest single item. It
should be measured by doing one module.

It is held back because it addresses the 26-hole row of 2.2, none of which was filed in
December, while the proof and the measurements address what is being filed now.

Policy verdicts need no such work. `check-policy` and `manifest` already read one walker in
`compiler/types/` (`invocationSummary`, `compiler/types/effect_invocation.mdk:83`).

### 4.4 What stays trusted

- Lean's kernel.
- That the model says what Medaka means. The translation is by hand. The corpus and the
  generated programs test it. This is the main risk that remains.
- The table of rows of primitives.
- The C runtime's check of one request against one frame.
- The host.

## 5. What this does not cover

- A tool that answers without checking: 9 holes, 5 of them in December, among them
  the open S0 #6213 (`check --changed` silent passes). This is now the largest class outside
  the rules and needs its own remedy.
- The host, and a primitive's wrong row (7 holes).
- Diagnostics (56 issues) and crashes (15).
- Whether inference finds every typing the rules allow. That is measured (precision above),
  not proved.

## 6. Cost and stages

1. **Stage 1 (done).** The spike is in the tree as `formal/effect-core/`, built by the
   `formal` job of CI wherever a change reaches it. Its check fails on a proof left
   unfinished, on an axiom outside Lean's standard three, and on a corpus entry whose
   verdict is wrong. The hole corpus has both sides for the 5 holes the spike could
   already express (#1103, #2111, #3382, #3496, #3501). #1118 is the task that adopted #1103.
   The other 33 waited for a feature of the model.
2. **Stage 2 (three features done, a fourth begun).** Grow the model in the order of 4.1. Each feature lands
   with its theorems proved again and its corpus entries. My estimate for the whole model is
   8,000 to 15,000 lines of Lean. The basis is thin: the spike is 2,478 lines for perhaps a
   fifth of the features, and the ones left are heavier.
   - Type variables are in, because interfaces need them. A signature may name them and a
     use of the function writes a type for each. A variable stands for any set of values,
     so `program_sound` holds whatever they stand for. The corpus gains #2557, two rows that
     differ unified through a generic function, so 32 holes wait now, 12 of them for
     interfaces. The model with frames does not cover generic functions yet.
   - The generator builds generic functions (a parameter of a variable type, a callback
     over one, a thunk) and uses of them. Of 60,000 programs (seeds 1000 to 60999), 30,119
     have one. Among those, both accept 13,369 and both refuse 15,799; 7,842 have a run
     that leaves its row, and the compiler accepts none of them. Over the 60,000 it
     accepts no program the model refuses. A second range, 20,000 from seed 910000000,
     gives the same two zeros. Of the 80,000, 13 are refused outside the effect rules:
     an append whose operands have a type nothing settles is handed to a generic function,
     and the compiler cannot say which `++` is meant.
   - A review found the drivers of the first version handing over arguments outside the
     signatures: the substitution that filled in a type variable also erased the
     authority and the row variables. Both sides then refused every program with a
     bounded binder, 17,249 of the 60,000, for a driver's sake, and the run was green.
     With the drivers mended both accept 5,278 of those. The script now fails when in
     more than 1 case in 100 the model accepts every function and refuses a driver.
   - Two disagreements on the way were the model's: an `if` between two functions whose
     text parameters do not compare had no type, and then had the text with no authority
     where the patterns both write would do (`Ty.meet`, `ATm.inter`).
   - Interfaces are in, by dictionary passing (`EffectCore/Interfaces.lean`). An
     interface has one method. An impl defines a function whose signature is the
     method's type at the impl's heads, and a use of a method is a use of that
     function, typed at its signature: the checker takes no part in choosing an impl
     and trusts no choice. So `program_sound` covers a program with interfaces as it
     stands (`iprogram_sound`). A context is a parameter that holds the method. The
     corpus gains nine holes (#782, #784, #803, #814, #825, #3523, #5292, #5293,
     #5318), each refused at the function its issue names, and has 15 entries. Three
     holes counted under interfaces (#817, #1095, #1100) turned out to need a data
     type with an effect index and an interface over a type constructor (`f e a`),
     so 23 holes wait, 10 of them for data types. Not covered: several methods,
     default bodies, a method that is not a function or has a context of its own,
     an interface or an impl that requires another, an interface over a type
     constructor, and a context used at two instances. The choice of an impl is
     not modelled: a term names the impl it uses, and the holes that were a wrong
     choice (#3523, #5292, #5318) are in the corpus as a use typed at its goal.
   - The generator builds interfaces: one method over one parameter, two impls at two
     of four heads (text, unit, a function with no effect, a function whose row is a
     variable), and functions with a context. A method's rows are what its impls'
     bodies do, and a mutation may narrow the method's type. Of 60,000 programs (seeds
     1000 to 60999), 33,965 have an interface and 5,864 a function with a context; in
     5,149 of those a function uses the method of its context. Among the 33,965, both
     accept 11,898 and both refuse 21,614; 11,377 have a run that leaves its row, and
     the compiler accepts none of them. Over the 60,000 it accepts no program the
     model refuses. A second range, 20,000 from seed 910000000, gives the same two
     zeros. Of the 80,000, 37 are refused outside the effect rules, each for an
     instance nothing settles: 15 an append, 22 a method applied to a lambda's
     parameter of no known type.
   - A review found that a function with a context seldom used it: in the first
     version one in five named the method at all, and the run was green. Five in six
     now begin by applying the method to the parameter, and the script fails when
     fewer than 1 case in 25 has a function that uses the method of its context.
   - On the compiler of 2026-09-28 (`911695cf65`, before #5292 and #5293 were fixed) the
     same generator, on 3,000 programs with no `@` pattern, finds 9 that compiler
     accepts and the model refuses: 7 at an impl whose head's row is a variable and
     whose body runs its parameter (#5293), 1 where a function with a row variable is
     given to an impl at a function head with no effect (#5292), and 1 a computed
     path (#3501). Today's compiler refuses all 9, and accepts none of the 3,000 that
     the model refuses.
   - The goals an instance serves are in (`EffectCore/Variance.lean`, #6326): an
     interface is the record of its methods and superinterfaces, and an instance at a
     wider text is evidence at a narrower one where the interface only takes its
     parameter in (`evidence_serves`). The compiler is compared with the rule on 2,016
     generated interfaces, 579 of them served, each in one module and across an import,
     with no difference. The corpus has a pair
     for the limit of the rule, which makes 21 entries; it is no historical hole.
   - What this comparison does not show for interfaces: every impl of an interface
     declares the method's row, so a choice of impl other than the model's would
     change a verdict only through the head's type; a method is always applied to its
     first argument; and no context is over a method with a row variable of its own.
   - Data types of one constructor and one field are in, by elaboration
     (`EffectCore/Data.lean`). A data type is a name for the type of its field, a
     program is elaborated before it is checked, and `dprogram_sound` is
     `program_sound` of the elaborated program. A data type then varies in each
     argument as its field does, and the model keeps no table of variances. The
     corpus gains three holes (#1094, #1121, #3502) and has 18 entries. 20 holes
     wait: 5 for a type variable applied to arguments or an interface over a type
     constructor (#817, #1095, #1100, #2107, #5294), 1 for a data type with several
     fields (#2122), and 14 for kinds, paths, references, domains, lazy values and
     externs. Not covered: several constructors or fields, a data type that names
     itself, and `f a`.
   - The generator declares one or two data types in one case in two, of nine kinds
     (a thunk, a value, a text of an authority, a reader, a consumer, an action, a
     function that takes a callback, a step, another data type), builds their values
     and takes them apart, and makes relays: functions from a data type at a function
     type to that type, half of them with a signature changed, mostly at a row of
     the type argument. A driver now reads a text it is returned at a written
     authority, and takes a returned value of a data type apart and runs what it
     held. Of 60,000 programs (seeds 1000 to 60999), 30,001 have a data type and
     4,237 a signature changed at a row in a type argument. Among the 30,001, both
     accept 12,090 and both refuse 15,556; 9,426 have a run that leaves its row, and
     the compiler accepts none of them. Over the 60,000, 20,254 have such a run and
     the compiler accepts none; it accepts one program the model refuses, inside a
     local function nothing uses (below). A second range, 20,000 from seed
     910000000, has 6,744 with such a run, none accepted, and no program accepted
     that the model refuses. Of the 80,000, 29 are refused outside the effect rules,
     each for an instance nothing settles.
   - The compiler is stricter than the model on data types. Of the 60,000 it refuses
     2,354 of the 14,444 programs with a data type that the model accepts (16.3%),
     against 530 of 12,263 without one (4.3%). In 182 of them its diagnostic names
     the cause: an authority or a row argument of a data type is invariant, and under
     a type parameter the data type takes in two rows must be equal. In the others,
     by a sample of 16 read, it has taken for the whole domain an authority it does
     not carry through a type variable or cannot settle: the result of a function
     that returns a literal text, once the function passes through a constructor; the
     authority of a reader that reads nothing.
   - Whether the comparison could find a hole in these rules was tried on three
     compilers, each with one check of the unifier taken out by hand: one never
     compares the effect argument of a type, one never reports an authority index
     that differs, one does not compare two rows under a type parameter the data type
     takes in. On 2,000 programs (seeds 1000 to 2999) the script fails on each. The
     first accepts 5 programs whose run leaves its row and 7 more the model refuses;
     the second 1 and 1; the third 2 and 9. A first version of the generator let the
     third through, since no program put a function type under a type parameter and
     changed its row: relays are the answer to that.
   - One program of the 60,000 (seed 17911) is accepted by the compiler and refused
     by the model. A method is given an effectful thunk where its impl's head is a
     function with no effect, inside a local function nothing uses. The compiler
     settles that instance where the local function is used, and refuses the program
     once it is; no run enters such a function. The generator marks a refusal that
     lies only in local functions nothing uses that name a method (`Solve.live`),
     and the script reports the case without failing.
   - The review of this change, by a model that did not write it, found no defect in
     the model and one gap in the comparison: with the step by which a driver takes
     a returned value of a data type apart taken out of the generator, the script
     stayed green, with 39 fewer of 2,000 programs having a run that leaves its
     row. The script now fails when fewer than 1 case in 8 has a driver that takes
     such a value apart and applies or reads what it held (602 of those 2,000 have
     one). It also found the mark for unused code wider than its reason, which is
     why the mark asks that the local function name a method: of 74 programs marked
     in the two ranges before, 9 are marked now.
   - The compiler of 2026-09-28 (`911695cf65`) on 3,000 of these programs written
     without an authority binder on a function, the form that compiler reads (seeds
     50000 to 52999): it accepts 10 the model refuses, none with a run that leaves
     its row. Nine are the #5293 shape, an impl at a function head with a row
     variable, and one the #5292 shape, an effectful thunk for an impl at a function
     head with no effect. Today's compiler refuses all ten, and accepts none the
     model refuses. That compiler also accepts the corpus's fixture for #3502, and
     the generated programs do not find that hole: they take a data type apart
     through a signed function, never by a pattern in a body.
   - The path order is begun (`EffectCore/Path.lean`). A pattern of the model is of the
     text order or is `d/*` read as a path. The model has the checker's reading of the
     pattern (`Path.within`), what the pattern admits in every working directory
     (`Path.admits`) and the runtime's reading by text in one (`Path.admitsAt`); each
     is within the next, and `Path.admitsAt_beneath` proves that what the last admits
     names a place at or beneath `d` where no component is a link. The checker's
     rules for the pattern are proved: the order, the appends, and the closure of
     an exact path to the pattern of everything beneath it, a `..` in it kept as
     written, which is the rule decided
     on 2026-12-30 (that the pattern holds the path; the binder it is used at came
     later, below). The three rules these replaced are each
     refuted by a text (`EffectCore/Refuted.lean`). The corpus gains #3636 and #6027
     and has 20 entries; 18 holes wait. A
     pattern-ranging binder, links and a generator that writes path patterns are not
     done. The model's two readings, of the compiler's order (`Path.within`) and
     of the C runtime's check (`Path.admitsAt`), are measured by `test/formal_agreement.sh`
     on every name over `a`, `.` and `/` up to seven characters read after a lead: the
     compiler on 52,480 texts it sees whole, over sixteen shapes of pattern and lead
     (the root, a pattern above the working directory and one with a `..` after a
     named directory among them), and the runtime on 42,640 names it alone sees, over
     thirteen shapes and on three engines. They answer as the model does on every one. The first run showed that
     the runtime holds such a read to the directory of its lead and not to the wider
     one its row may name.
   - The run-time refusal is in (`EffectCore/Frames/Refusal.lean`). The checker does
     not see the end of `"data/" ++ name` and keeps the pattern by how the path is
     spelled, so what the model's path pattern says of a value is that and no more
     (`Path.led`), and the run carries a request out only where every frame in force
     holds it. What is carried out under a call leads where the call's row says,
     whether or not the program checks; and in a program that checks, no path without
     a `..` is refused (with the exception the README names). `program_sound` and the
     theorem on frames are proved as they were and say less of a path than they did:
     how it is spelled, and not where it leads. The theorems on the run give that back
     for the language with frames alone, which has no interfaces and no data types.
     #3564 has its core side, as a hole the run
     closes, so the corpus has 22 entries and 17 holes wait.
   - The measurement of the refusal found no difference from the runtime, on 59,040
     names and three engines, stems among the leads. That of the appends, 5,863 paths
     the compiler does not see whole, found the model wrong in two places before it
     agreed: a value typed at `a/*` followed by `b` is still in the directory that
     holds `a`, and one followed by `./x` may close a `..`. A `..` the checker sees
     after a pattern of the text order is the whole domain too, which the model had
     missed: of 20,000 generated programs one changes its verdict, to the compiler's. The
     README lists where the model still differs.
   - Stems and exact paths are in (`EffectCore/Stem.lean`). A signature of the model
     writes `d/st*` and an exact path, which holds every spelling of it, beside `d/*`,
     and a value typed at any of the three keeps what the compiler keeps of it when
     text is appended. One lemma carries the rules: what follows a text lengthens one
     component of it or none, and leaves those before that one as they are. The
     compiler and the model agree on 116,149 appends under such signatures, 65,952 of
     them with a branch. Four rules of the model changed before it did, and one more in
     review: of `"a/" ++ name` or `"a/.."` the first absorbed the second, which a text
     after the two then hid. The branches are in the measurement since.
   - The generator writes paths: in one program in two the label is `FileRead` and the
     signatures write the three patterns. In the first 144,000 programs the compiler
     accepted five the model refused, none with a run that leaves its row, and each
     changed the model, its judge or what the script reports. The compiler reads a run of appends as one
     (`Solve.regroup`). The solver and the checker counted an authority's patterns
     differently at the limit of `ATm.cat`, which now leaves out a pattern another one
     absorbs. An `if` between two functions that take callbacks of different effects
     takes a callback within both their rows, for which the model had no type (`Ty.near`).
     And a text that goes through a generic function or a lambda within an append is a
     text not seen to the compiler: two programs, which the model still refuses and the
     script lists for a reader.
     The last 48,000 of them (seeds 13000000 to 15015999, 16,000 from each million; half
     of each order), judged by the model as the fifth left it: both accept 18,158, both
     refuse 27,257, 16,476 have a run that leaves its row, as its requests are spelled, and
     the compiler accepts none of those and one the model refuses, which is the second of
     the two. Of the 24,000 with paths both accept 8,767, and 8,360 have such a run. These programs are weak evidence for the rules on
     appends, which the enumeration above tests: about one path program in ten has a
     function that appends to a parameter typed at a path.
   - A binder over patterns, `(root : String @FileRead*)`, is in, in both orders. A
     variable is declared with its range beside its bound, a use writes only patterns of
     the range for it, and a text every pattern of the range keeps may follow its value
     (`Range.keeps_sound`). Both soundness proofs stand as they were. The solver closes an
     exact path that reaches such a binder, and what it writes is the checker's to judge.
     On 48,000 programs from fresh seeds (16000000 to 18015999, 16,000 from each million)
     both accept 18,551, both refuse 26,929, 16,576 have a run that leaves its row, and
     the compiler accepts none of those and two the model refuses, each listed as a text
     not seen and read: no read asks for the text in one, and the run refuses it in the
     other. 10,172 of the
     programs have such a binder, and in 3,879 a function uses one. Two disagreements
     changed the solver of the model, one generated and one a reviewer wrote: an ordinary
     binder passed to one over patterns is its bound, closed. The appends gain the binder's, and three shapes of the run-time
     comparison pass their lead through one.
3. **Stage 3 (first slice done).** `test/formal_agreement.sh` is the first check of 4.2, run
   nightly on 20,000 programs from seeds no earlier night used, and on 2,000 from fixed
   seeds for a pull request that reaches the compiler or the model (no required check).
   - On 21,000 programs (seeds 1000 to 21999) at `main` of 2026-12-30: both accept 8,093,
     both refuse 12,513. 5,727 of the programs have a run that leaves its declared row,
     and the compiler accepts none of them. It accepts none that the model refuses. The
     same holds of 180,000 more from four other ranges of seeds: both accept 69,159, both
     refuse 107,445, 48,852 with such a run.
   - Of the 21,000, 9,428 have a narrowed signature. The model refuses 9,040 of those,
     and 5,531 have a run that leaves its row. Of the 11,572 left alone it refuses
     3,473, and 196 have such a run: a signature inferred with every comparison taken
     as passed is not always one the model accepts.
   - The same generator against the compiler of 2026-09-28 (`911695cf65`, the commit before
     the fix of #3501), on 3,000 programs written without the December syntax
     (`effectgen 50000 3000 <dir> plain`): 874 have a run that leaves its row, and that
     compiler accepts 3 of them. Each reads `x0 ++ ...` under a row that names `x0`,
     which is #3501. Today's compiler refuses all 874.
   - Every disagreement so far changed the model or its judge, not the compiler: 15
     programs from the first runs, one from the first run on a CI runner, one from a run
     of 60,000 and two from a second run on a runner, each accepted by the compiler and
     refused by the model. Two rules of the model changed, each under the theorem it
     had:
     - `++`. The model gave the whole domain for a bounded variable. Now each pattern of
       the left side is extended by each of the right, a variable standing for its bound;
       a side that is exactly `""` leaves the other side as it is, which is the spec's
       rule; a side that admits no text gives none; and where that would write more than
       1,024 patterns, the left side's patterns are opened instead (`ATm.cat`,
       `ATm.cat_sound`).
     - `if`. Its two branches may be functions whose parameter types differ, one within
       the other. `Ty.lub` takes the narrower (`Ty.meet`); the model had no type for it.
     - The rest were the judge's. The surface writes no type on a lambda's parameter and
       none at a use of a function, and Medaka gives a local `let` of a function a type
       at each use. The judge searched a short list of written types and missed some. It
       now infers them (`EffectCore/Solve.lean`): each unwritten authority and row is an
       unknown, the checker's comparisons are lower bounds on the unknowns, the least
       solution is written into the term, and the checker alone decides. A local `let`
       of a lambda, of a function's name or of a variable is first written once for each
       use, up to 64 uses and 5,000 nodes of copies; past that it keeps one type, and
       the model may refuse what the compiler accepts. On 126,000 programs the inference
       accepted every function the search did. It is not proved; the gate fails on a
       driver whose run leaves its row though the model accepts the driver and every
       function it can reach, and on a driver that runs otherwise on the terms the
       checker was given than on the bodies printed.
   - The generator itself failed on about one seed in 360,000: a review ran it alone on
     3,277,000 seeds, and 9 of the batches of 1,000 were killed at 6 GB. A text doubled
     at each call of a function, and the `++` rule multiplied its lists of patterns with
     no limit (one type came to 63 million patterns). The drivers now run with every text
     kept to its first 4,096 characters, for at most 1,000,000 steps and until their
     requests have asked for 1,000,000 characters, held to the model's own run wherever
     no limit was met, and `++` has the limit above. On 3,300,000 seeds from the same
     start no batch of 1,000 took more than 30 MB or 5 seconds; a text was cut in 290
     of them and 3 met a limit. A generator that fails or runs past its time limit now
     fails the gate with the seed named and the case printed.
   - The compiler refuses 394 of the 8,487 programs the model accepts (4.6%). The
     causes read so far are in the spec or beside it: a qualifier is not carried through the
     result of a lambda or of an application; an append to a variable is the whole
     domain, or the left side opened (`"a" ++ x` is `"a*"`), where the model takes the
     variable's bound; and a literal with a `..` is refused at a qualifier of a label that
     compares text, while a row of the same label admits it.
   - One of the 21,000 and 17 of the 180,000 are refused for a reason outside the
     effect rules: a lambda that is never applied uses `++` on its parameter, which Medaka
     reads at any `Semigroup`. The gate counts such cases apart and fails above 1 in 200.
   - The check of what a run asked for is built, and with it the comparison on each engine.
     The programs the compiler accepts are run on all three with the runtime's log of
     calls on (`MEDAKA_PERFORMED_LOG`, which was there already). Of
     10,000 programs (seeds 20000000 to 20009999) that is 3,907, which ask for 25,383 reads
     and writes; the authority in force refuses 44, each a path with a `..`.
     The calls are the model's, in order, once the model evaluates the arguments of a call
     before it applies its function to the first, as the engines do. What is not built: a model of the refusals in these programs, which needs interfaces and data
     types in the language with frames.
4. **Stage 4, a decision point.** Measure re-checking on one module and bring the number.

At every stage, where a rule of the spec cannot be proved, that is a finding: a spec fix when
the answer is clear, a decision for Val when it is a design question.

## 7. Decisions

**Adopted under decision-triage; Val can overturn any of them.**

- **Lean 4.** Cedar moved its model from Dafny to Lean 4 and kept it, and the spike measured
  it here.
- **In this repository, under `formal/`.** The multi-repo split is on hold.
- **Soundness is proved; precision is measured.**
- **A first slice of stage 3 before stage 2.** The comparison with the compiler was built
  on the spike's fragment before the model grows, so that each feature added to the model
  arrives with its generated programs, and a disagreement is found while the feature is
  small. The first runs bore this out: they changed the model's rule for `++` (section 6).
- **Interfaces are dictionary passing, and the model chooses no impl.** GHC elaborates a
  class to a record of functions. A term of the model names the impl it uses, and the
  checker types the use at that impl whatever goal it was chosen for, so no rule for
  choosing can be unsound in the model. How the compiler chooses is measured.
- **A data type is the type of its field.** How it varies in a parameter then follows
  from the field, and there is no table of variances to get wrong. This holds for one
  constructor of one field; several constructors and a data type that names itself
  need sums and recursive types in the core, and may change how this is done.

**The scope: Val chose A on 2026-12-30.**

- **A.** The model, its proofs, the hole corpus and the measurements (stages 1 to 3). Decide
  on re-checking every compile at stage 4, with a number.
- **B.** A, and commit now to re-checking every compile.
- **C.** Neither. Keep hunting and patching.

