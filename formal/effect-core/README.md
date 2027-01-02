# Effect Core

A small model of Medaka's effect rules in Lean 4, with machine-checked proofs. The design is
`docs/design/EFFECTS-FORMALIZATION-DESIGN.md`; read that first. This is its stage 1 and the
first three features of its stage 2 and the start of the fourth: the model covers computed
paths, the order of a path pattern `d/*`, authority binders with a bound or over patterns, row
variables, callbacks,
type variables, interfaces, data types of one constructor
and one field, and the run-time file bound, and nothing else yet.

## Build

```sh
elan toolchain install "$(cat lean-toolchain)"   # once; about 3 GB unpacked
lake build                                       # the library and `effectgen`; about 10 seconds
```

From the repository root, `sh test/formal_effect_core.sh` is what the `formal` job of CI
runs. It builds with a warning counted as a failure (`lake build --wfail`), so it fails
when:

- a proof does not go through, or is left unfinished anywhere (Lean warns of one);
- a theorem named in `EffectCore/Audit.lean` rests on an axiom other than `propext`,
  `Classical.choice` and `Quot.sound`;
- the checker accepts the hole of an entry of `EffectCore/Corpus.lean` or refuses its
  control.

It then holds the index of the hole corpus to the entries Lean lists (below).

`lake build` also prints the verdicts of the example programs.

## Layout

| File | Holds |
|---|---|
| `EffectCore/Path.lean` | A text read as a path: its components, whether the checker takes it to be within `d/*`, what the pattern and the runtime admit of it by its text, the place it names |
| `EffectCore/Stem.lean` | Paths spelled in a directory by a name that begins with a stem, the spellings of one path, and what appending does to a path's components |
| `EffectCore/Basic.lean` | Patterns of the text order and of the path order, authorities, authority terms, their order under bounds, the rule for `++`, what an exact path stands for where a pattern is asked |
| `EffectCore/Syntax.lean` | Rows, types, explicit terms, top-level functions, the run with its trace |
| `EffectCore/Typing.lean` | The typing rules, the checker `infer`, and `infer_sound` |
| `EffectCore/Sem.lean` | What a type means; lemmas on rows, subtyping and substitution |
| `EffectCore/Soundness.lean` | `program_sound`: a checked program asks only for what its row admits |
| `EffectCore/Interfaces.lean` | Interfaces by dictionary passing: the function an impl defines, and `iprogram_sound` |
| `EffectCore/Data.lean` | Data types by elaboration: a data type is the type of its field; `dprogram_sound` |
| `EffectCore/Variance.lean` | Which goals an instance serves: how an interface uses its parameter, and `evidence_serves` |
| `EffectCore/Examples.lean` | Programs through the checker, historical hole shapes among them |
| `EffectCore/Refuted.lean` | Rules the compiler once had, each refuted |
| `EffectCore/Frames/Lang.lean` | The same language with the run-time file bound (frames, hidden grants, owner frames) |
| `EffectCore/Frames/Sound.lean` | `program_sound` with frames, and `call_frames_in_force` |
| `EffectCore/Frames/Refusal.lean` | Which requests the run carries out: what a frame holds of a path, where what it holds leads, and what is never refused |
| `EffectCore/Frames/Examples.lean` | Runs with the frames in force at each request |
| `EffectCore/Corpus.lean` | The hole corpus, core side: each historical hole refused, its control accepted |
| `EffectCore/Audit.lean` | The axioms each headline theorem may rest on |
| `EffectCore/Surface.lean` | A core program written as Medaka source |
| `EffectCore/Solve.lean` | The types a body does not write (a lambda's parameter, what a use of a function instantiates), found by inference |
| `EffectCore/Gen.lean` | Generated programs, one signature of some narrowed; drivers that run each function; the model's verdict |
| `Main.lean` | `effectgen`: writes cases and the table of the model's verdicts |
| `scripts/ServesCases.lean` | Writes an interface, an impl and a goal for every small method type, with the model's answer to each |
| `scripts/PathCases.lean` | What the checker and the run say of every short name read after a lead |
| `scripts/UnseenCases.lean` | Writes every short text before, between and after parts the checker does not see, with the model's answer to each |
| `scripts/CorpusIssues.lean` | Prints the issue number of each corpus entry, for the check of the index |

## Type variables

A signature may name type variables (`Ty.tvar`), and a use of the function writes a type
for each (`Tm.fn f as rs ts`, `Ty.subst`). Two types that name a variable compare only
where they name the same one, so a body can do nothing with a value of such a type but
pass it on. A type variable stands for any set of values (`ρ` in `EffectCore/Sem.lean`):
a function is checked once for all of them, and `program_sound` holds whatever they stand
for.

The model with frames (`EffectCore/Frames/`) has no use of a function at a type. Its checker
still accepts a function whose signature names a type variable, but a use writes no type for
it: the variable stays a variable in the caller, nothing of a concrete type can be passed
where it stands, and the theorems say nothing of a generic function used at a concrete type.

## Interfaces

An interface has one method, a function type over the interface's type parameters with
variables of its own (`Iface` in `EffectCore/Interfaces.lean`). An impl gives the method a
body at head types (`Impl`). What an impl defines is a top-level function, `Impl.fundef`:
its signature is the method's type with the heads in place of the parameters, and the
variables the heads name and the method's own are all the function's, so the body is
checked with each of them rigid. A program with interfaces is the program of those
functions (`IProg.elab`), and `iprogram_sound` is `program_sound` of it.

A use of a method is a use of the function of the impl it names, typed at an instance of
that function's signature. The checker takes no part in choosing the impl and trusts no
choice: whatever goal an impl was chosen for, the use has the type of the impl that runs.
Nine of the historical holes are this rule not kept: a body checked against less than the
method's type at the head, or a use typed at its goal and not at its impl.

A function with a context (`K a => ...`) takes the method as a parameter, at one instance
of the method's own variables.

Not covered: an interface with several methods, a default body, a method that is not a
function or has a context of its own, an interface or an impl that requires another, an
interface over a type constructor (`f a`, as `Mappable` is), and a context whose method
one body uses at two instances. The choice of an impl is not modelled either: a term
names the impl it uses, so how a goal is matched against heads, which of two overlapping
impls wins and whether a context or an impl answers are the compiler's. The model says
what follows once the choice is made, and the holes that were a wrong choice (#3523,
#5292, #5318) are in the corpus as a use typed at its goal and not at its impl. An impl
where an authority variable has no bound is no program (`IProg.item`).

## The goals an instance serves

`impl Display String` is the evidence for `Display String`. Whether it is also evidence
for `Display (String @"cfg/*")` depends on what the interface does with its parameter
(`EffectCore/Variance.lean`). The evidence is the record of the interface's methods, and
of its superinterfaces' (`IfaceSig.flat`), at the types the impl writes. `Ty.only` says
whether a parameter occurs in a method's type only where the method takes a value in, or
only where it gives one out. An instance serves a goal (`serves`) when, for each parameter,
the type is the head's own, or every method only takes the parameter in and the goal's type
is the narrower, or every method only gives it out and the head's is, or no method names the
parameter. `evidence_serves`
proves it: each method at the heads is that method at the goal. `returned_not_served`
refutes the rule without the condition, by an instance at `String` whose method gives back
a text of its own (#5318).

The two types are compared by the order on types, so a head such as `String -> Unit` has no
rule of its own. A context of a method is a parameter of it, and a data type is its field.
`scripts/ServesCases.lean` asks the rule and, of each method, the order on types at the head
and at the goal, and fails where the two differ.

Not covered: a parameter that stands for a type constructor (`f` in `f a -> Int`), which the
compiler holds to the head's own type, and a cell (`Ref a`), which it takes to do both. Of data types the model has those of one field (see "Data types"),
so `List`, a tuple, and a type of several constructors or that names itself are the compiler's
reading alone.

## Data types

A data type with one constructor of one field is a name for the type of its field
(`DataDef` in `EffectCore/Data.lean`). `data D p e a = MkD field` has authority, row and
type parameters, and its field is a type over them, which may name a data type declared
before it. A program with data types is elaborated before it is checked (`DProg.elab`):
each use of the name, at its arguments, is replaced by the field at those arguments. The
constructor and the function that takes a value apart are then the identity
(`DataDef.con`, `DataDef.des`), and `dprogram_sound` is `program_sound` of the elaborated
program. The elaboration is a definition, with nothing proved of it: it is what a data
type means in the model. In the core types the names are inert (`Ty.data`, `Ty.tapp`): no
value has such a type and such a type compares with nothing, itself included, so a
program checked without being elaborated can neither make a value of a data type nor
pass one.

So a data type varies in an argument as its field does. A row on an arrow of the field may
widen, a row on a callback the field takes may narrow, and one in both places may do
neither. The model keeps no table of variances that could be wrong. Three of the
historical holes are a comparison of two instances of a data type that did not look at
what the type holds: a row argument not compared at all (#1094), a row under a parameter
the field takes as an argument let widen (#1121), and a text under a constructor given an
authority its value does not have (#3502).

The compiler is stricter than this meaning, and says so in its diagnostics. It takes an
authority or a row argument of a data type as invariant, whatever the field does with it
(`T-AUTHORITY-INDEX-MISMATCH`, `T-EFFECT-INDEX-MISMATCH`), and under a type parameter the
field takes in it wants the two rows equal (`T-EFFECT-PARAM-VARIANCE`). A program refused
for that alone is one the model accepts and the compiler refuses, which the comparison
below counts and does not fail on.

Not covered: several constructors, several fields, a data type that names itself (a list,
a tree), and a type variable applied to arguments (`f a`), so no interface over a type
constructor. Taking a value apart is then only taking its one field out.

## Paths

A pattern is of the text order (`Pat.exact`, `Pat.pre`) or of the path order: `Pat.dir d`
is the pattern `d/*` of `FileRead` and `FileWrite`. The checker does not see the end of
`"data/" ++ name`, so two parts share the work, in the model as in the compiler. The
checker knows how such a path is spelled, and the run refuses it where a `..` in `name`
leads out.

`EffectCore/Path.lean` has the readings of a pattern, each a function to a `Bool`, and
the place a text names.

- `Path.within d t`: whether the checker takes a text it sees whole to be within `d/*`.
  `Path.comps` are a text's components, the empty ones and `.` dropped. The checker
  resolves no `..` but one, the directory above the root, which is the root (`Path.lex`).
  The text is within the pattern when it is not empty, the two are both absolute or both
  relative, the text's components begin with those of `d`, a `..` among them compared
  as any other component is, and no `..` follows them. So `"a/../x"` is within `"a/../*"`
  and within no pattern that does not begin `a/..`, and `"../x"` is within `"../*"`.
  The compiler differs on two texts, by what it takes them for and not by the order:
  the empty text and `"*"` alone are the whole domain to it, so it puts them within no
  pattern, where the model reads `*` as a name.
- `Path.admits d t`: what the pattern admits, whatever the working directory is. It
  differs from `Path.within` in one thing: a `..` may follow the components of `d` where
  it removes none of them (`"d/a/.."` is admitted and is not within).
- `Path.led d t`: whether the text is spelled under `d`, its components beginning with
  those of `d`, whatever follows them. This is all a path pattern says of a value in the
  model (`Pat.den`).
- `Path.admitsAt cwd d t`: what the runtime admits by the text, in a program whose working
  directory is `cwd` (`docs/spec/EFFECTS-SEMANTICS.md`, "A file path is confined by the
  place it names"). `Path.over` makes a path's absolute names as `mdk_path_text` does: a
  `..` that leads the path removes a name of the working directory, a `..` after a
  component stays, and at the root a `..` removes nothing. The text is admitted when its
  names begin with those of `d` and no `..` after them removes one of them. The runtime
  also refuses a path whose absolute text is longer than the system reads (`PATH_MAX`),
  which the model, with no such length, admits. It admits
  more than `Path.admits`: a relative pattern admits an absolute text into it, and a text
  that climbs out of the working directory and comes back in by its name
  (`Path.admitsAt_wider`).
- `Path.beneath cwd d t` is about the place: walked from the working directory with each
  `..` removing the name before it, `t` comes to the place `d` names and then more names.

The three are in order, and the last names a place at or beneath the directory, where
no component is a link and whatever the working directory is: `Path.within_admits`,
`Path.admits_admitsAt`, `Path.admitsAt_beneath`. So a text the checker sees whole and
takes to be within `d/*` needs nothing of the run (`Pat.seen_beneath`).

So `program_sound`, `iprogram_sound` and `dprogram_sound` say of a path only that it is
spelled under the directory its row names, and not where it leads: `"data/../x"` is
spelled under `data`. Where a request leads is said by the theorems on the run below,
which are about the language with frames. That language has no interfaces, no data types
and no use of a generic function at a type, so for programs that use those the model says
nothing of where a path leads.

A signature on a file label writes three patterns. `d/*` is `Pat.dir` and is read as above.
`d/st*` is `Pat.stem`: a path spelled under `d` whose next component begins with `st`
(`Path.ledStem`). An exact path is `Pat.file`, and holds every spelling of it: `a`, `./a` and
`a/` are one path (`Path.same`). A text the checker sees in a body stays a text
(`Pat.exact`, and `Pat.pre` for one it sees the beginning of), whatever the label.

What a path pattern holds to the checker, each rule proved for these meanings:

- An exact text, and each arm of an `if` that is one, is within `d/*` when `Path.within` says so, and a pattern `d'/*` when
  the components of `d'` begin with those of `d` and no `..` follows them (`Path.under`,
  `Path.under_admits`).
- A text pattern is within `d/*` when the directory it is spelled in is: `data/x*` is
  within `data/*`, and `data/..*` is not, since what follows may close the `..`.
- The same is within `d/st*` when its next component after those of `d` begins with `st`
  and no `..` is at that component or after it (`Path.withinStem`, `Path.underStem`), and a
  stem in the same directory when `st` begins it. An exact path holds its other spellings
  and nothing else.
- A text within `d/*` or `d/st*`, followed by a text that the checker sees to begin with `/`,
  is within the same pattern, and an exact path followed by one it sees whole is an exact
  path, a `..` in it included. Followed by any other text, a text within `d/*` is within
  `d*`, in the directory that holds `d`, because the value may be the directory's own name,
  which the next characters lengthen (`Pat.lengthened`). An exact path `d` followed by such a
  text is within `d*` as well, and a text within `d/st*` stays within it.
  One lemma carries these: what follows a text lengthens one component of it or none, and
  leaves those before that one as they are (`Path.lex_lengthen`). `./*` and `/*` name
  their directory with no name to lengthen, and stay.
- An authority of several patterns leaves out one that another absorbs (`Auth.norm`). A
  text pattern absorbs no text with a `..`, though the text begins with it: `a/../x` stays
  beside `a/*`, so that a path pattern asked of the two later still refuses it.
- Any other `..` the checker sees in a text appended to a pattern gives the whole domain. So
  does a `.` at the front of a text appended to a value typed at a path pattern, which may
  end in `/.`, and so does lengthening a directory whose path has a `..` after a name or
  ends in one.
- Where a pattern is asked, an exact text stands for the pattern of everything beneath
  it, spelled from the text as written, a `..` included (`Pat.close`, `Pat.close_sound`).
  The empty text stands for the whole domain. This is the rule for an exact path at a
  pattern-ranging binder.

A binder `(root : String @FileRead*)` ranges over patterns, and one on a label with the
text order does too. A variable is declared with a `Bound`, which has its range (`Range`)
beside the authority it stays within:

- What a use writes for such a variable is patterns only, or variables of the same range
  (`ATm.inRange`, which `boundsOk` asks). An exact path there is closed first, by the
  solver (`Solve.closeIn`, `Range.close`), and the checker judges what the solver writes.
  A variable of no range may stand for an exact path, and is closed to its bound, closed in
  the same way; with no bound that is the whole domain. In the text order a text with a `..`,
  or that stops on a `.`, closes to the whole domain too.
- A text appended to its value leaves the variable in the authority where every pattern
  of the range keeps such a text: in the path order, one that begins with `/` and has no
  `..` the checker sees; in the text order, one with no `..`. With any other text after it
  the variable stands for its bound. `Range.keeps_sound` says that the rule is sound, and
  would say it of a rule that let a `..` through: a pattern of the model holds a path by how
  it is spelled, `a/../x` under `a/*` too. That the compiler refuses a `..` there is
  measured, by the appends below for `FileRead` and by generated programs for a label with
  the text order.

What the run does is in `EffectCore/Frames/Refusal.lean`. A request is carried out where
every frame in force holds its path (`Frames.Ev.granted`). A frame's element holds a path
by its text in the working directory (`Pat.holds`): a directory's pattern by
`Path.admitsAt`, one with a stem, which a signature writes and `"data/x" ++ name` begins,
where the next name begins with the stem and no `..` removes it (`Path.stemAt`), and an exact
path where the absolute names are the same.

- `Frames.granted_in_call`: what is carried out while a call runs, at any depth, names a
  place the file elements of the call's row lead to (`Pat.leads`): the one an exact path
  names, one at or beneath a pattern's directory, or for a pattern with a stem one beneath
  it by a name that begins with the stem. `Frames.granted_in_main` says it of a
  whole program, which runs with the row of `main` in force. Neither asks that the program
  checks: a wrong rule in the checker cannot widen what the run carries out.
- `Frames.seen_granted`: in a program that checks, a path that is not empty and holds no
  `..` is refused by no frame. One frame is left out, that of a text the checker sees to
  begin with a lone `.` in a directory (`"cfg/." ++ name`), within which a text can be
  spelled through the directory itself (`cfg/./x`).

These say what the run does where no component is a link.

`EffectCore/Refuted.lean` has the rules these replaced, each with a text that refutes
it: the text order taken for the path order (#3636), an appended `..` (#3564), and an
append that does not begin with `/` (#6027).

`Path.within` and `Pat.cat` are readings of the compiler's rules and `Pat.holds` of the
check in `runtime/medaka_rt.c`, and nothing in Lean says any agrees with what it
reads. `test/formal_agreement.sh` measures them, with the gaps named below. `scripts/PathCases.lean` lists the
model's verdicts on every name over `a`, `.` and `/` up to seven characters, 3,280
names, read after a lead. Each shape runs in a directory of its own named `a`, so a
name can climb out of the working directory and come back in.

- The compiler, for 24 shapes of pattern and lead, among them the root, a pattern
  that climbs above the working directory and one with a `..` after a named directory:
  a generated file has one function for each name, which reads the lead and the name
  as one literal under the bound, and `medaka check` accepts the function or refuses
  it. The script fails on a text the compiler and `Path.within` answer differently, and
  on a shape where either answer is given to too few texts to show anything.
- The runtime, for 21 of the shapes: a program reads the lead, which the checker
  sees, and then the name, which it does not, under the bound, and the runtime refuses
  the read (`NotCapable`) or does not. The model puts two frames in force, what the lead
  begins and the row, and the script fails on a name the two answer differently, on the
  bytecode machine, the tree evaluator or a built binary. Three parts of the model's
  reading no shape reaches, and they are a reading of the C alone. No shape brings an
  absolute text to a relative pattern, since the checker lets no such read through. The
  lead spells its own stem, so of a pattern with a stem the measurement shows that a `..`
  is refused and not that the next name is compared. And no frame is an exact path.
  In three of the shapes the program passes the lead as an exact path to a function with a
  pattern-ranging binder, which appends `/` and the name.
- The compiler again, for paths it does not see whole: `scripts/UnseenCases.lean` writes
  121,516 functions. Each reads a text before, between or after a name and a value typed at a
  directory, a stem or an exact path, under a row that writes one of the three, or appends
  to a pattern-ranging binder under a row that names it, or passes a text or a value to a
  function with such a binder. In 65,952 the text is a branch between two, with a text
  after it or not. The script
  fails where the compiler and `ATm.cat` answer differently, and where a shape of 300 cases
  or more has fewer than 50 on either side. Most cases are grouped in the source as the
  model is asked them; 27,018 are grouped to the left in the source and asked grouped to the
  right.
- The compiler on generated programs: one program in two has its patterns in the path order
  (below).

Not in the model yet:

- How appends are grouped. The compiler reads a run of appends as one, however it is
  grouped, and the model's checker reads each append by itself. So `(dir ++ "/") ++ name`
  is a lengthened `dir` to the checker, and `dir ++ ("/" ++ name)`, the same text, is
  within its pattern, as both are to the compiler. Where the two are compared, the run is
  grouped to the right before the checker is asked (`Solve.regroup`; the script fails if
  that changes a run), and the appends above are asked so.
  A `let` or an `if` between the two appends stops the grouping, in the model alone: of
  `let p = dir ++ "/"` and then `p ++ name` the compiler keeps the pattern and the model
  does not. A program the compiler accepts and the model refuses may be this and no hole;
  the script has not met one.
- A text through a generic function or a lambda. Within an append the compiler takes one for
  a text not seen, and the model keeps its authority, so the model refuses
  `"data/x" ++ same "/.."` under `data/x*` and the compiler leaves it to the run, which
  refuses it. The table of verdicts marks a case the model accepts by the compiler's reading
  `:unseen` (`Solve.unseenOk`). The script lists those the compiler accepts and does not
  fail on them, since a compiler that lost a `..` it should see can look the same and only
  a reader can tell. Where one call is to be read each way, as in
  `same (dir ++ same "/..")`, the mark is missing and the script fails.
- A `..` after an unseen name. `"a/" ++ (name ++ "/../x")` is within `a/*` to the model,
  which forgets the text after an unseen name, and the whole domain to the compiler. The
  run refuses such a path where it leads out.
- What a program does after a refusal. A read of the model gives the empty text whether
  it is carried out or not.
- The file system. `Path.beneath` is the place where no component is a link. For a
  pattern whose directory has a `..` after a named directory, the runtime also asks
  the system where that directory is and admits a text beneath that place, which
  `Path.admitsAt` does not, and where the named directory is missing or is a file it
  refuses every text, which `Path.admitsAt` does not either. An exact path with such a
  `..` is refused there too, which `Pat.holds` does not say. The measured shapes of
  such a pattern have the directory there and read a lead that spells the pattern's
  directory, where the two agree.
- Where a generated program's requests lead. The model's judge of a run holds a request to
  the spelling its row names, as the checker does. An engine runs the programs too ("What a
  program's run asks for"), and which of the reads it refuses is counted and not foretold:
  the language with frames has no interfaces and no data types.
- A range anywhere but on a binder of a function: on an authority parameter of a data type
  (`Authority L*`) and on a type that hides an authority. And no generated method of an
  interface has such a binder.

## The hole corpus

`test/effect_hole_fixtures/INDEX.tsv` lists the 39 historical holes in the effect rules. A
hole with both sides has an entry in the list `entries` of `EffectCore/Corpus.lean` and a
pair of Medaka programs beside the index. `test/formal_effect_core.sh` fails unless the
rows that claim a core side are exactly those entries;
`test/effect_hole_corpus_test.mdk` gives the Medaka programs to the compiler. One more row,
of class `guard`, is no historical hole: #6326 is a program just past the rule for the goals
an instance serves, with the rule's own side as its control. The other
rows name the feature of the model they wait for. Adding that feature adds their entries.
Three rows (#817, #1095, #1100) are about a method over `f e a`, and wait for an
interface over a type constructor. One (#2122) is about what a declaration guarantees of
a row parameter across its fields, and waits for a data type with several fields.

An entry also names the function of its hole the checker must refuse (`site`), and the
build fails unless the checker accepts every function before that one and refuses it.
So a hole refused for another reason than its issue's does not pass.

## Measuring the compiler

`sh test/formal_agreement.sh` sets the compiler beside the model on generated programs. It
needs `lake` and a built `./medaka`. Two jobs named `formal-agreement` run it: that of
`.github/workflows/ci.yml` on 2,000 cases from fixed seeds, for a pull request that reaches the
compiler or the model, and that of `.github/workflows/nightly.yml` on 20,000 from new seeds each
night. The first is not a required check: a red says that the two answer differently, and a
reader says which is wrong.

A case is a program of two to five units in the fragment the model covers, built from a
seed (`EffectCore/Gen.lean`). A unit is a function, an interface with two impls, or a
function with a context over an interface made before it. About one function in five names
a type variable: its parameter has a variable type, or is a callback or a thunk over one.
Each body is generated to fit simple types, and its signature is the one the model infers
for it when every comparison in the body is taken as passed. A method's rows are what the
bodies of its two impls do. So a signature can lie with nothing done to it, where a body
passes a value its callee's signature does not take, or where an impl at a head with a row
variable runs its parameter: the model refuses about one in four of the cases whose
signatures were left alone. In nearly one case in two, one signature is also changed, a
function's or a method's: a label, a pattern, the binder or the row variable is dropped, a
pattern is narrowed or replaced by the binder, a result is given a qualifier, or the rows of
two arrows change places. (A method keeps its row variable: the compiler refuses a method
whose variable is left on an argument alone, whatever its impls do.) Each function, and
each function an impl defines, also gets two drivers, which apply it to arguments that
keep what its signature says, and the model runs them. The second driver of a function
passes the other of two texts (the empty one, or a prefix or a directory itself) and callbacks that do
nothing. Where a function with no context has a type variable, both drivers pass callbacks
that act, and the variables stand for text and unit the other way round in the second, so
a callback over two type variables reads in one and prints in the other. A callback that
is handed a function runs it first, where its own row admits that function's. A result
that is a text at a written authority is read under that authority, so a qualifier that
lies shows as a run that leaves its row. A result of a data type is taken apart and what
it held is applied or read in its turn, so an authority or a row written as an argument
of a data type is one a run is held to.
`EffectCore/Surface.lean` writes the program as Medaka source.

The patterns of a case are of one order (`Surface.Order`), by its seed. In an even one the
model's file label is written as a user label of the `Prefix` domain, `Store`, where a
pattern compares text. In an odd one it is `FileRead`, and a signature writes `d/*`,
`d/st*` and exact paths: a pattern inferred for a body is written as the directory or the
stem a text begun so is spelled by (`Pat.begun`). Everything else is made in the same way in
both. `load` is an ordinary function with the row of its path: in the path order it reads the
file, and gives the empty text where there is none, and in the text order it does nothing.
One case in two declares one or two data types before its units (`dataCount`), each with
one constructor of one field: a thunk, a value, a text of an authority, a reader, a
consumer, an action, a function that takes a callback, a step, or another data type. Its
constructor and the function that takes a value apart (`MkD0`, `unD0`) are functions of
the case like any other, and a function may take a value of the data type or return one,
at its own variables or at written arguments. Where a data type has a type parameter, a
unit may also be a relay: a function from the data type at a function type to that type.
One relay in two has its signature changed, mostly at a row of the type argument, and
there a row may also gain a label (`add-stdout`): that lies where the data type takes
values of the parameter in, and says less than it could where it gives them out. The
name of such a change ends in `.arg` in the table of verdicts. The model judges a case
with each data type replaced by its field (`Case.elab`). An even seed with no data type has
the functions and the signatures it had before the generator made data types. Its
drivers may differ: the second driver now passes the other of two texts, a driver reads
a text it is returned, and its callbacks run a function they are handed.

An interface is `K0` or `K1` with one method, `m0` or `m1`, over one type parameter. Its
method takes a value of the parameter's type and returns unit, a text, a value of that
type, a function, or takes a callback over a row variable of its own. Its impls are at
two of four heads: text, unit, a function with no effect, and a function whose row is a
variable (the two function heads never together: the compiler refuses them as
overlapping impls). In the model a use of a method names the function of one impl; the
source writes the method and the compiler chooses the impl by the argument's type. A
function with a context is `K0 a0 => a0 -> ...`: the model gives it the method as a first
parameter, which the source does not write, and a use is given the function of an impl or
the caller's own method. Five in six of them begin by applying the method to the
parameter. A context is made only over an interface whose method has no variable of its
own and whose heads name none.

Three things about interfaces this comparison does not show. Which impl the compiler
chose at a use is not read: the two are set side by side by verdict only. Every impl of
an interface declares the method's row, so if the compiler chose another impl than the
model's, a verdict would change only through the head's own type. And a method is always
applied to its first argument, so that the argument settles the instance: a method passed
as a value, and an instance settled by the result's type, are not generated.

The script fails when the compiler accepts a case whose run asks for something outside the
row its signature declares, and when it accepts a case the model refuses. The first is a
hole, with the run as evidence. The second is read by hand: a hole on a path no run took,
or a place where the model is coarser than the compiler, which is then a change to the
model. It reports the cases the model accepts and the compiler refuses without failing:
the compiler's rules are coarser than the model's in places its spec names.

One kind of the second is reported and does not fail: a case the model refuses only
inside local functions nothing uses that name a method (`Solve.live`; the table of
verdicts marks the refused function `:unused`). The checker judges such a function like
any other. The compiler settles the instance a method names inside a local function
where the function is used, so with no use it accepts there what it refuses once the
function is used. No run enters such a function, and a case with a run that leaves its
row fails whatever its mark. The mark is wider than its reason: whatever else the model
refuses inside such a function is excused with it. An unused local function that names
no method is not taken out, and a refusal there fails the script. A case marked `:unseen`
(above) is listed in the same way, and more than 1 in 500 of them fail the script.

It also fails when the run could not have found a hole: when the compiler exits with
neither 0 nor 1, or exits 1 and names no diagnostic; when a generated file has a lexical or
a syntax error; and, from 200 cases up, when fewer than 1 case in 10 has a run that leaves
its row by a read or fewer than 1 in 50 by a print, fewer than 1 in 4 has a changed
signature, fewer than 1 in 4 has an interface, fewer than 1 in 20 a function under a
context or fewer than 1 in 25 one that names the method of its context, fewer than 1 in 4
a data type that a function of the case uses or fewer than 1 in 5 one that a signature
names, fewer than 1 in 8 a driver that takes a result of a data type apart and applies
or reads what it held, fewer than 1 in 3 is of the path order, fewer than 1 in 3 of those
writes a stem or an exact path in a signature or fewer than 1 in 20 of them has a function
that appends to a parameter typed at a path pattern (all read from
`units.tsv`, which the generator writes beside its verdicts), both accept fewer than 1 in 5
of those of the path order or fewer than 1 in 10 of them has a run that leaves its row by a
read, fewer than 1 in 40 has a function that uses one with a binder over patterns or either
both accept or both refuse fewer than 1 in 5 of those, fewer than 1 in 100 a
signature changed at a row in a type argument of a data type, more than 1 in 200 is
refused for a reason outside the effect rules, the
compiler accepts fewer than half of what the model accepts, or in more than 1 case in 100
the model accepts every function and refuses a driver, which is what a driver that does
not keep the signatures looks like. A generator that fails or runs past its time limit
fails the script too, and the message names the seed it stopped on; the source of that
case, which is written before the case is judged, is printed after it.

None of `Surface.lean`, `Gen.lean` and `Solve.lean` is proved, and no theorem depends on
them. The surface writes no type on a lambda's parameter and none at a use of a function,
and Medaka gives a local function a type at each use. So the model's verdict on a
function (`accepts`) is whether the checker accepts its body with the types inference
finds for it (`Solve.solve`). Before that, a local `let` of a lambda, of a function's name
or of a variable is written once for each use (`Solve.dup`), up to 64 uses and 5,000 nodes
of copies; past those limits the `let` keeps one type, and the model may refuse what the
compiler accepts. A run of appends is grouped to the right (`Solve.regroup`), which is how
the compiler reads it. The script fails on a driver whose run leaves its row though the model
accepts the driver and every function it can reach, and on a driver that runs otherwise on
the terms the checker was given than on the bodies printed.

The drivers run with every text kept to its first 4,096 characters, for at most 1,000,000
steps, and until their requests have asked for 1,000,000 characters (`Gen.run`): a text can
double at each call and a call can make three more, and a few functions applied to each
other give a text no machine holds, a run no machine finishes or more requests than it can
keep. A request is inside a row by the beginning of its text, and no exact pattern admits
a text that may have been cut, so a cut hides no request that leaves a row; a run stopped
at a limit has made the requests the whole run makes first. Where no text was cut and the
run was not stopped, the run must be the model's own (`eval`), and the script fails where
it is not. The summary line counts the cases of each kind.

The script then asks the compiler about instances. `scripts/ServesCases.lean` writes an
interface, an impl at a head over `String`, and a use of it at the same type over
`String @Store "a/*"`, a pattern of the text order, for 2,016 cases: each of 96 method
types, at seven heads, with the method the interface's own, its superinterface's, or that of an interface its method has a context
over. Each case is checked in one module and with the interface, the impl and the data types
imported. `medaka check` must accept the uses `serves` says the instance serves, 579 of them,
and refuse the others.

To judge one case again: `FORMAL_AGREEMENT_FIRST=<seed> FORMAL_AGREEMENT_COUNT=1
FORMAL_AGREEMENT_KEEP=<dir> sh test/formal_agreement.sh`, then read `<dir>/s0/p<seed>.mdk`.
A seed gives the same case only on the same generator: a change to the model's rules or to
`Gen.lean` changes what a seed builds.

`effectgen <first seed> <count> <dir> plain` writes cases with no pattern after `@` in a
signature, for a compiler older than that syntax; the script does not drive those.

### What a program's run asks for

The rows are about what a program asks its runtime for, and the model's runs are only the
model's. So the cases the compiler accepts, up to 1,000 of a run, are run by the engines
too. A case ends in a function `drives` that applies its drivers in turn. Each stream of the
script imports its cases in one program and runs it on the bytecode machine, on the tree
evaluator and as a built binary with `MEDAKA_PERFORMED_LOG` set, so that the runtime writes
a line for each call it is asked for and one for each it refuses. The program runs in a
directory with no file, where a read is the empty text, as the model's is. The script
fails where

- a program makes another call than the model's runs of its drivers, or makes them in
  another order (on the bytecode machine and built; the tree evaluator keeps its writes to
  the end and makes no call it refuses, so it has neither in its log);
- the bytecode machine and the built binary differ in a call or in a refusal;
- the tree evaluator carries out other reads than they do;
- the runtime refuses by its authority a path that is not empty and has no `..`, which
  `Frames.seen_granted` rules out for the language with frames;
- the runtime refuses no read at all, in a run of 2,000 cases or more.

The last is what shows that a program is given frames. In most programs, and in the paths
above, the grant passed to the read refuses what a frame would, so a compiler that made no
frame would pass the rest. That each frame is the right one these programs do not show.

Of `f a b`, where `f` is defined with one parameter and returns a function, an engine
evaluates `a` and `b` and then calls `f`, and `eval` runs `f a` before it evaluates `b`. The
run these calls are compared with is the model's in the engines' order (`Gen.call`), a second
evaluator with nothing proved of it. A case of the text order asks only for writes, since its
label is the program's own.

## History

`history/CLASSIFICATION.tsv` classifies the 231 effect-system issues found among 679 read on
2026-12-30. Columns, tab-separated: issue number, scope, kind, layer, what would have caught
it, confidence, reason, state, date filed, labels, title. `history/RUBRIC.md` is the
instruction the classifiers were given; it defines each column's values.
