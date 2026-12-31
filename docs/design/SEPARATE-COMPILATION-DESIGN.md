# Separate compilation of the compiler: units and stored checks

**Status:** the default of a compiler build outside CI since 2026-12-24 (adopted under
decision-triage, see §6). Direction chosen by Val on 2026-12-23 (option C of the
build-speed discussion: GHC-style separate native compilation, with function bodies in
interfaces). CI and a release link the whole program; `MEDAKA_BUILD_UNITS=0` and
`MEDAKA_STORE_CUTOFF=0` give that build anywhere. Measurements are in `archive/perf/`
under `separate-compilation`, `unit-built-compiler-speed`, `units-by-default`,
`emit-from-record` and `private-names`.

## 1. The problem

A whole-program build lowers and optimises every module of the compiler after any edit.
The module store already keeps each module's typecheck result, but it names a stored
module by the *sources* of its imports, so an edit to a module that many others import
has every one of them typechecked again. After the earlier build-speed work, a one-line
edit to a leaf module cost about 70 s and an edit to a widely imported one about 130 s.

GHC and OCaml answer this with separate compilation: a module is compiled against the
*interfaces* of its imports, and it is compiled again only when an interface it reads
has changed (GHC calls this early cutoff). GHC keeps cross-module inlining by writing
the bodies of small functions into the interface (unfoldings). This design is that one.

## 2. Units

A **unit** is one module lowered to one LLVM module (`compiler/tools/emit_units.mdk`).
It is lowered from its own declarations and from what the units of its import closure
**hand on**, never from their source:

| Handed on | Where | What reads it |
|---|---|---|
| Rows: each binding's arity and dictionary count, each instance, each trivial unfolding | `ir.unit_rows`, `ir.core_ir.LinkedRows` | Core lowering and the optimiser, in place of the binding |
| Exposed bodies: each function and impl entry no larger than the inliner's budget, with its binder rows | `ir.unit_rows` | The inliner, so a call across units is inlined as in a whole build |
| Facts: each function's signature and workers, each value's type, each exported symbol, each impl head, the module's initialiser | `backend.llvm_emit_unit_facts` (`UnitFacts`) | The LLVM emitter, to declare what it calls |

The entry module is the last unit. It sees every unit, holds `@mdk_program_main`, and
is lowered on every build.

A unit hands on what another unit can name, and no more (§2.4).

### 2.1 The key and early cutoff

With `MEDAKA_UNIT_STORE` set, a unit is stored under a key and not lowered again while
the key is the same. The key is made in two steps.

The **weak key** (`weakKey`) is a digest of the compiler, the run's configuration
(`configText`: what a unit's IR depends on, and so not whether the program is baked
with a profile, §7.4), the module's id and source, the
ids the program gives its types and file, and the **interface digest** of every other
unit it sees (`restDigest`): the prelude's, then the others' by module id (`visibleTo`),
which is also the order the unit is lowered against them in. That order is a function
of which modules the unit sees and of nothing else, so an import added to one of them
moves the unit's key only when it brings a module the unit did not see. An interface
digest covers what the unit hands on, and the
declarations of its module as an importer reads them
(`frontend.observed_decls.observedDecls`), except what the unit tells **by name**: the
bodies it exposes (§2.5) and what it tells of one function or value (§2.6). It does not
cover the module's source.

The **key** (`strongKey`) adds what the lowering read by name: for each name, the digest
of what the units it sees tell under it, or a mark that none tells anything. Which names
a lowering reads is not known before it runs, so the store keeps them: beside each
stored unit the names its lowering read (`<key>.reads`), and under each weak key the
keys the unit was last stored under (`<weak key>.keys`, at most eight). A unit is a hit
when one of those keys is the digest of its weak key and of the answers its reads get
now (`heldKey`). §2.5 and §2.6 say why that is enough.

A damaged file is as one that is not there. Rows, facts, what a unit tells, the names
it read and a program's record are each written under their own digest, which every
read checks (`readSealed`), and an object has its digest beside it. A unit's IR is
checked against `<key>.sum` only before it is compiled, since a build whose objects
are all there reads none: `medaka build` removes a unit found damaged then and runs
the emitter once more, which lowers that unit again (`driver.unit_objects`). A store
that takes no write costs the build its reuse and nothing else: the units go beside
the manifest, as they do with no store.

So an edit that changes nothing a unit hands on (a comment, a moved line, the body of
a function too large to expose, a function the module keeps to itself) changes the
edited unit's key and no other; an edit to an exposed body changes the key of the units
whose lowering asked for that body and no other; and a new exported function, or a
changed signature of one, changes the key of the units that name it and no other.

Two things had to be true for that to hold in practice, and neither was at first:

- **No location in what a unit hands on.** A trap site in an exposed body is named
  `siteRef "<module>\n<table>" k`, an index into a constant array the owning unit
  defines (`@mdk.sites.<hex>`). An importer that inlines the body loads the site from
  the owner's table, so a moved line changes the owner's table and nothing else.
- **No binder id of the module's own.** `observedDecls` writes each location and each
  of the module's own binder ids as one atom. The prelude's ids name no module, so the
  interface digest is taken over declarations whose every id is one constant
  (`toldDecls` in `compiler/tools/unit_told.mdk`).

The link has the same property only while a unit's object reads no other unit's. lld
keys the object it caches for a module on the whole of every module it took a definition
from, and it takes a variable's definition whatever its limit on functions is. A unit's
top-level cells and its site tables are therefore `weak` (`sharedLinkage` in
`compiler/backend/llvm_emit_text.mdk`): a definition another may replace is read where it is
defined. Before that 287 of the compiler's 453 units read a cell or a table of another,
and an edit to `frontend/ast.mdk` compiled 52 units again at the link. The C runtime is
two modules for the same reason: the functions every unit inlines, and the rest.
`test/selfcompile_unit_build.sh` asks the linker for what each unit's object reads and
fails on any.

### 2.2 A unit does not see the whole program

A whole-program build can ask "is this the only instance?" or "does any instance of
`Num` test exactness?". A unit cannot, because a unit that is lowered later may add an
instance. Three places asked such a question and each has a unit rule:

- `ir.occurrence_work`: a method reached through a dictionary a function was given may
  run a body in a unit, whatever the unit's own instances say.
- `ir.core_opt_num_sites.siteGenericInt`: generic integer arithmetic is given its trap
  site in a unit whether or not the unit holds a `Num` instance.
- `numTestClash`: the unit driver refuses a program in which two instances that it can
  see would make that rewrite wrong, and names them.

Any new whole-program question in the optimiser needs the same treatment. The tests in
`test/build_cmd_test.mdk` compare unit builds with whole builds on the cases found so
far.

### 2.3 Lowering in several processes

After the front end, the emitter makes `MEDAKA_UNIT_JOBS - 1` copies of itself
(`medakaUnitFork` in `runtime/medaka_rt.c`). Each process repeatedly claims a unit whose
closure is stored, by making a directory named for the unit's weak key (§2.1), lowers it,
writes it to the store and leaves its key in a file beside the claim; a process that
loses the claim waits for the unit, which it finds by the keys under the weak key or,
when a build of another tree has just rewritten those, by the key beside the claim
(`claimedKey`). When no unit is left, the first process reads the store as an ordinary serial run would and lowers the
entry. The stores, manifests and entry IR are byte-identical to a serial run's. A
process that dies makes the run refuse.

### 2.4 What a unit keeps to itself

A module's importers cannot name a function it does not export, so the unit hands on
nothing of one: no row, no exposed body, no unfolding, no emitter fact and no symbol
(`hiddenOf`). The exception is a private binding that something handed on mentions,
since the unit that reads that thing then calls the binding:

- a body the unit exposes, of an exported function or of any impl entry, and the bodies
  of the bindings found that way;
- a forward (a trivial unfolding) of a binding that is handed on;
- the default method of an interface the module declares: the unit of an impl that
  omits the method lowers the default itself.

The copies the optimiser makes (a worker, a specialisation) follow the same rule: one is
handed on when a handed-on body calls it.

`observedDecls` follows the same rule for the checker's half: it leaves out the
signature and the definition of a private name unless a body an importer reads mentions
it (the body of an exported definition with no signature, an interface default, an impl
method with no parameter, a definition with no parameter whose signature writes a
context).

Two kinds of module hide nothing. The entry's unit is seen by no unit. `core` has
private functions that lowering names itself (`ir.core_ir_lower.siteTrapCalls`).

A module's test sibling (`m_test` for `m`) may name what `m` keeps to itself, and so may
the scratch copy of the sibling that `medaka test` builds. The unit of `m` is the same
unit with the sibling in the program or without it: what it hides it writes beside
itself, as `<key>.kept` (the rows and facts of the hidden bindings, `Kept`), and a unit
that is the sibling or sees it (`privyTo`) is lowered against what `m` hands on and what
it keeps. Such a unit reads `w:m`, the digest of that text and of `m`'s declarations as
the sibling's check reads them (`keptDigest`), so its key holds all of it. It calls a
hidden function out of line: every function of a unit but a lifted local has external
linkage, and nothing of a hidden body is handed on. Until 2026-12-26 a module with its
sibling in the program was another unit, one that hid nothing, under another key; a
test's program then shared no unit with the build that made the compiler, for the
subject or for any unit that saw it.

The rule fails loudly when it is wrong in the direction that matters. A unit that names
a hidden binding has no fact for it, and the emitter refuses the unit ("unbound
variable", or an undefined reference). The opposite mistake, handing on a binding no
unit reads, costs a cutoff and nothing else.

What it buys: adding a private function to `types/tc_unify.mdk`, which 158 units see,
used to lower those 158 again and run the front end over the program; now it lowers one
unit. Rows and facts in the store fall from 16.2 MB and 6.9 MB to 7.5 MB and 3.2 MB for
the compiler's 453 units, and a unit defines a site table only for a body it hands on
(11,531 tables against 23,750).

A unit also keeps every top-level value of its module, read or not, and its
initialiser stores them all: it cannot know its readers. A whole-program build leaves out
a value nothing reads when its initialiser is total (`ir.dce.valueRoots`;
language-design § Top-level initialisation, I5). The two builds differ there in size and
start-up work only, because a value whose initialiser can fail or write is kept by both.

### 2.5 A key holds the bodies a unit read

Until 2026-12-24 an interface digest covered the exposed bodies too. A one-token edit to
a function small enough to expose then lowered every unit that saw its module again:
after such an edit to a private function of `compiler/support/util.mdk`, 363 of the
compiler's 454 units, of which 362 came out byte for byte as they were (172.6 G
instructions; 5.2 G now).

GHC has the same problem and this is its answer: an interface carries a fingerprint for
each declaration, a module records the names it used with their fingerprints, and it is
compiled again when one of those moved. Leaving bodies out of dev builds, as `ocamlopt
-opaque` does, was measured first and costs too much here: the compiler built with no
body handed between units ran 18.5% more instructions on a `check` of itself and 13.2%
more on an emission.

What makes a key of reads sound:

1. **Every read is noted.** The bodies other units expose are an abstract type
   (`ir.core_ir.ExposedBodies`). `linkedBody` and `linkedEntryBody` are its only readers
   and each notes the name it was asked, found or not. A pass cannot reach a body any
   other way, so the reads noted are all the reads there were.
2. **A lowering is a function of its weak key's inputs and of the answers to its
   reads.** Given the same weak key it asks for the same first body; given the same
   answer, for the same second; and so on. A unit stored under the digest of its weak
   key and of the answers it got is therefore the unit any lowering that gets those
   answers makes. A read that found nothing is part of the key, so a body that comes to
   be exposed moves the keys of the units that asked for it.
3. **An answer is the body alone.** A body's digest is taken over the body and the rows
   of the binders it carries, numbered as the body meets them (`bodyDigests`), so an
   edit to one body moves no other's digest. A function's body goes by its Core name;
   an instance's entries of one method go together, by `entryArityKey`.
4. **A unit is answered by the units it sees.** A lowering asks for bodies of its own
   module, which no other unit's row answers, and a process knows bodies of units the
   asking unit does not see; neither is an answer (`answerTo`).

The keys under a weak key are several because a store is shared: two trees that differ
in one body of a hub each store every unit that read it, under one weak key and two
keys, and each finds its own again.

### 2.6 A key holds what a unit read of each function

Until later on 2026-12-24 an interface digest covered every row, every emitter fact and every
signature of a module, so a new exported function lowered every unit that saw the
module again. Measured on such an edit to `compiler/support/util.mdk`: 369 of 460 units
lowered, 368 of them byte for byte what they were, their IR, their rows, their facts and
their interface digests. Among sessions building on this box the median build lowered
202 units to compile 3.

A unit now tells six more things by name, each with a digest, and a reader's key holds
the ones it read:

| Read | What the owner tells under it | When a unit reads it |
|---|---|---|
| `r:<Core name>` | the binding row, the unfolding and the emitter facts of one function or value (`namedItems`) | for each Core name of another module that its program held before the passes, after the optimising ones or at the end, that a body it read holds, or that an unfolding of one of those forwards to (`namesRead`) |
| `s:<symbol>` | the prototype of one exported symbol | for each symbol its text declares (`declareForeign`) |
| `t:<name>` | one signature, by the name the module declares (`toldDecls`) | for each identifier of its source, each name in its program, and each name the bodies in its own interface digest mention (`readsOf`) |
| `d:<name>` | the constructors of one `public export data` declaration with no parameter, by the name of each constructor and each field (`toldDecls`) | for each capitalised identifier of its source, each identifier it writes after a `.` or inside braces, and each word the bodies in its own interface digest write (`readsOf`) |
| `k:<name>` | the constructors of one `data` or `newtype` declaration with no parameter, exported or not, by the same names | for each constructor and record its programs hold, each field of a record no node names, and each constructor the emitter read by its type (`Lowering.lwTypes`) |
| `h:<head>` | the unfoldings that forward to one head (`headItems`) | for each local binder the renaming pass asks about (`ir.core_ir.noteBinderAsked`) |

What makes these reads sound, kind by kind:

1. **Rows and facts are looked up by a name the program holds.** Every reader of a
   linked row asks by a name in the program it is working on: the arity and dictionary
   tables, the unfolding table at a call site, the emitter's function and value tables.
   The names a program can hold are the ones it starts with, the ones in the bodies it
   copies, and the heads its calls are forwarded to, so those are the reads. This is a
   statement about the passes that no type enforces, and `MEDAKA_UNIT_READ_CHECK=1`
   tests it: every unit is lowered a second time against only the rows and facts its
   reads name, and must come out the same. `test/selfcompile_unit_build.sh` runs the
   compiler's own units under it.
2. **One pass reads every unfolding.** `renameCapturingLocals` renames a local binder
   that spells the head of any unfolding the unit sees. It notes each binder it asks
   about, and the unit reads the unfoldings by that head.
3. **A symbol is read where it is declared.** The emitter declares another unit's
   symbol only when the unit's text names it, and reports the ones it declared. A name
   no unit exports is an error, so there is no read that found nothing.
4. **A signature is read where its name is written.** The check of a module resolves a
   name the source writes, and the answer to `t:<name>` holds every module the unit
   sees that declares the name, so a second module that comes to export it moves the
   key too. Lowering can write names the source does not (an operator's function, a
   desugared form), so the names in the program are read as well.
5. **An unsigned body carries the signatures it was checked against.** The type of a
   function with no signature is the type of its body, which depends on the signatures
   of the names in it, in whatever module they are. So a signature that a body in the
   interface digest mentions stays in the digest when it is the module's own, and the
   digest holds the answer the module gets for each such name (`restDigest`).
   `test/build_cmd_test.mdk` has a unit that follows a signature two modules away
   through an unsigned function, with nothing told by name changing.
6. **A unit tells its own names and the copies it made by name** (`toldByName`). A Core
   name `m<module>__<name>` is one module's, read under `r:`. A copy a pass made (of a
   function called with a constant argument, of a function at one instance, of a
   lifted local) has a name no module owns, which several units may hold, so it is
   read under `c:` and the answer names every unit seen that tells it. A unit that
   calls a copy holds its name in its own program, so `namesRead` finds it as it
   finds any other. Told with the rest, a copy that an exposed body gained or lost
   moved the interface digest and with it the key of every unit that sees the module.
   A row under a Core name of another module stays in the interface digest, and
   `core` tells nothing by name: lowering names its functions whatever the program
   holds (`ir.core_ir_lower.siteTrapCalls`).
7. **A read that found nothing is in the key**, as for bodies: a function that comes to
   exist under a name a unit read moves that unit's key.
8. **The constructors of a type are read where one of them, or a field, is written
   or held.** A module's check reaches the constructors of another module's type from
   a name it writes: a constructor in an expression or a pattern, a field after a `.`
   or inside the braces of a record, an update or a pattern. A match that names no
   constructor needs none to be exhaustive, and a value passed on is checked by the
   type's head. Only a type exported with its constructors can be reached so: a
   module that names a constructor or a field of a type exported without them, or
   not exported, does not check, so such a type tells its constructors under `k:`
   alone. Lowering reads a constructor's row by the constructors and records in the
   programs it holds (`Lowering.lwTypes`), which a body copied from another unit can
   add to, of any type; a field access, a record and an update name their record's
   constructor, so a unit that reads a field of its own record does not read the
   other records that have a field of that name. Every name of a declaration answers
   with the declaration's whole constructor list, and two types of one module that
   share a name answer together under it, so a constructor added to a type moves
   each unit that names or holds any constructor of it. The head of the type (its
   name, whether it is a `newtype`, its visibility) is told with the constructors
   when the declaration derives nothing: a type whose constructors stand alone has
   no parameter, so a module reads its head where it writes the type's name or
   holds one of its constructors, and an exported type answers under `d:` of its
   own name as well. With the head goes the id the program gives the type, which
   the interface digest then leaves out. So a type a module gains, exported or
   not, moves the module's own unit and the units that already wrote one of its
   names, and no other. A part plans its ids over the names an emission of the
   program would plan them over: those the record holds for the modules that are
   kept and those the changed modules declare now, so a type that is gone holds
   no id. It stands only while each type of a kept module keeps its id
   (`backend.package_identity.assignIds` gives a name the id it hashes to unless
   another name holds it); a type of a changed module that takes another id
   tells its readers so with its head. A declaration with a `deriving` clause keeps its head
   in the surface a part is tried against (`surfaceDigest`), since the impls it
   becomes are read by every unit that sees the module. Three kinds of
   type stay whole. A type with a parameter does, since the kind of a parameter that
   declares none is worked out from the constructors
   (`types.tc_param_kinds.kindsFixpoint`), and a module reads that kind wherever it writes
   the type's name, in its own types too. A type does when a body the interface
   digest keeps (an unsigned function, a definition with no parameter and a context)
   writes one of its names, since the type of that body is read with the body. And
   `extern data` and a type with no constructor have nothing to tell.
   The emitter reads one constructor fact by a type and not by a name the program
   holds: a chain that dispatches a method with no route on its argument's tag tests
   the constructors of each impl's head (`emitArgDispatchChain`). It
   reports those, and the unit reads them with the rest. A checked program has no
   such site (`types.evidence_complete`), so no test reaches the chain.
   `MEDAKA_UNIT_READ_CHECK=1` tests the lowering half: the second lowering of a unit
   sees, of every other module's types that stand alone, only those it read under
   `k:` (`namedTypes`).

Interfaces, instances, effects, externs, type synonyms and the types of the last
paragraph are not told by name: they stay in the interface digest, whole.

**The clauses of an impl's method.** A method that takes parameters is written once for
each name and number of parameters, its patterns as wildcards (`implPlain`): the type of
a method comes from the interface and the impl's head, so a clause for a new constructor
is a body edit. A method with no parameter is written whole, as a definition with no
parameter is.

**A definition with no parameter.** An importer's check reads one thing of such a
definition beyond its type: whether it is a value, which decides what a `let` bound to a
use of the name generalizes over, and only when the use takes a dictionary
(`types/tc_groups.identIsValue`). A name whose signature writes no context takes none.
So `observedDecls` leaves out the definition of a name with such a signature, as it does
the definition of a signed function with parameters, and the signature stands alone like
a function's: an edit to the body of an exported constant, or a new one, changes the
module's unit and the keys of the units that read the constant's body, row or name.
Until 2026-12-24 every definition with no parameter was written whole: one character in
a string constant of `compiler/support/util.mdk` that no other module names lowered 369
of 460 units. A definition with no parameter whose signature writes a context, at its
head or under its effect row, is still written whole, and so is one with no signature.
A module whose signature promises more than its body gives (a polymorphic signature
over a body that is not a value) is refused by its own check, which every path runs.

**An import, as another module reads it.** `observedDecls` writes a module's imports
where they say how the names in the declarations read of it resolve. Of the functions,
values and plain type names an import lists it writes those that one of the other
declarations it writes names (`importsRead`), and an import left with no member is not
written unless a declaration writes its qualifier: what a module imports for the body
of a function that has a signature is no part of what another module reads. Which
modules the module sees is not read from this text: a reader's unit key holds the
interface digest of each module it sees, and the module store's identity of a module
(§3) holds each module of its import closure by id. So adding a function to an import
list, or a whole import, and calling it from such a body changes the importing module's
unit and no other's key when the readers saw the imported module already; a reader
that did not sees one module more, and its key says so. A member written `T(..)` is
written so where a declaration read writes one of the type's constructors or fields,
as `T` where one writes only the type's name, and not at all otherwise
(`broughtNames`). A re-exported import, an import of every name and an import under
another name are written as they stand.

Each thing told by name carries the imports its own declaration reads: a signature
that stands alone and a type's constructors are each written after the imports that
say how their names resolve, and the interface digest holds the imports the rest
reads. A type a module imports for the field of one constructor is read by the units
that name that constructor.

## 3. The module store's cutoff

`MEDAKA_STORE_CUTOFF=1` gives the front end the same property. A checked module is
recorded under an **identity**: a digest of

1. its declarations as an importer reads them (`observedDecls`),
2. the interface its check produced, with every type, effect and authority variable id
   renamed by first appearance (`types.interface_ids.canonicalIds`), and
3. the identities of its imports.

The store writes that identity, and those of the imports the module was checked
against, beside the module's files (`<key>/<module>.mdkp`). A later drive serves the
stored module exactly when each import has the recorded identity now
(`driver.interface_files.seedStoredTreeFiles`). The digest of declarations alone
decides where a module's files are looked for; whether they are used is decided by
what the imports' checks produced.

That digest is also kept by itself, under the module's source text and what it was read
among (`observed/`, `module_store.savedObservedOf`). An emission that reads a module as
its heads cannot compute it again and finds the module's files by it
(`docs/design/IMPORT-COST-DESIGN.md` §10.1). A module's files carry the warnings of its
own raw tree, which stand for them wherever a drive serves the module from a file.

The identities chain: a change an importer can observe changes the identity of every
module downstream, because a module's check reads its whole import closure (instances
above all). Only a change no importer can observe is cut off.

Part 2 of the identity is there because part 1 is a statement about the typechecker
("a check reads nothing else of an import") that the code does not enforce. If a check
comes to read something `observedDecls` leaves out, the checked interface still
differs and the importer is checked again.

## 4. What stays expensive

- An edit to a function small enough to be exposed re-lowers the units whose lowering
  asked for its body (§2.5), which for a function many modules call is most of them.
- Adding or removing a local function renames the later ones of its own top-level
  declaration only: a lifted local is numbered within its declaration
  (`types.tc_mark.freshLocalAbsName`), so no other declaration's exposed body changes.
- An emission that cannot use the program record (§7) lowers the entry unit and runs the
  front end over every module, reading as its heads each module whose unit the store
  holds (`docs/design/IMPORT-COST-DESIGN.md` §10.1): 7 to 8 s with one module added
  (2026-12-27), 10 to 14 s where it reads every module whole.
- A new exported function or a changed signature that no other module names is an
  emission from the record (§7). One that another module names lowers only the units
  that name it (§2.6), but the emission is of the whole program and the front end
  checks every importer of the module again (§3), which is most of what such an edit
  costs: the module store's identity still covers a module's declarations whole. An
  emission of the whole after edits the record took checks the importers the record
  spared.
- A constructor or a field added to a type lowers the units that name a constructor or
  a field of it (§2.6, kind 8). For a type many modules match on that is most of the
  program, and where the entry is one of them the whole program is emitted (§7).
- A new type, a constructor of a type with a parameter, a new interface or instance,
  an import of every name of another module, an exported value with a context, and a
  function with no signature change the interface digest, so every unit that sees
  the module is lowered again.
- The first stage of a two-stage build does not use units.

## 5. Switches

| Variable | Meaning |
|---|---|
| `MEDAKA_BUILD_UNITS=1` | `make medaka` and `medaka build` lower one unit a module. A build that is also offered `MEDAKA_PRELUDE_OBJ` ignores it. `make medaka` takes it as set outside CI, and as `0` in CI; `medaka build` takes it as unset. The probes `medaka test` builds take it as `medaka build` does. With a unit store, `medaka build` keeps each unit's object in the store's `objects` directory (`driver/unit_objects.mdk`; `MEDAKA_NO_OBJ_CACHE` turns that off), and compiles `MEDAKA_CODEGEN_JOBS` of the missing ones at a time, four unless set. |
| `MEDAKA_UNIT_STORE=<absolute dir>` | Where units are stored. `make medaka` defaults to `$MEDAKA_SCRATCH/medaka-unit-store`. |
| `MEDAKA_UNIT_JOBS=<n>` | How many processes lower units. `make medaka` defaults to 2: four are 16 s faster when every unit is lowered and peak at 10 GB together. |
| `MEDAKA_UNIT_BODY_LIMIT=<n>` | The largest body a unit exposes, in Core nodes. The default is the inliner's budget. |
| `MEDAKA_STORE_CUTOFF=1` | The module store serves a module by identity (§3). `make medaka` sets it for its builder whenever it builds units. |
| `MEDAKA_UNIT_PART=0` | The emitter never emits from the program record (§7): every emission runs the front end over the whole program. |
| `MEDAKA_UNIT_HEADS=0` | An emission of the whole program holds the bodies of every module; without it, of the modules the last record says it will lower (`docs/design/IMPORT-COST-DESIGN.md` §10). What it emits is the same either way. |
| `MEDAKA_HEADS_FIRST=0` | An emission, of the whole program or of a part, parses, desugars and resolves every module whole; without it, under `MEDAKA_STORE_CUTOFF=1`, a module the store holds the unit of is read as its heads and seeded from its facts file (`docs/design/IMPORT-COST-DESIGN.md` §10.1). What it emits and says is the same either way. |
| `MEDAKA_UNIT_BASE=<dir>` | Where an emission with no record of its own looks for the pair another tree's emission left (§7.1). `make medaka` names `.medaka/base-record` unless it is set; empty names none. |
| `MEDAKA_UNIT_HIDE=0` | A unit hands on every binding, private or not (§2.4). It is in the key. For comparing what units read. |
| `MEDAKA_TEST_BUILDER=0` | `medaka test` builds every probe whole, by the tree's own emitter (§7.3). |
| `MEDAKA_BUILD_BUILDER=1` | `medaka build` hands a program of the tree's own project to the tree's builder, as units over the build's store (§7.4). `test/build_oracles.sh` sets it outside CI; `ORACLE_FROM_UNITS=0` has that script build every oracle whole. |
| `MEDAKA_UNIT_READ_CHECK=1` | Every unit lowered is lowered again against only what it read by name, and must come out the same (§2.6). Twice the lowering. |

## 6. The default

A build outside CI builds units and uses the cutoff since 2026-12-24. The choice was made
under decision-triage and can be undone by one default in `test/build_native_medaka.sh`
(`UNITS_ASKED`).

- Settled by the first question (a principled fix with no blocker): units are the design
  chosen in §2, and the measured costs are none in time and bounded in memory. After a
  one-string edit to a leaf module `make medaka` took 21 to 23 s against 52 to 53 s, after
  a comment in a module most others import 19 to 20 s against 55 to 56 s, and with every
  cache empty 184 s against 208 s. Lowering every unit in four processes peaked at 10.1 GB
  against 4.0 GB for the whole-program build, so the build lowers in two (5.8 GB, 200 s)
  unless `MEDAKA_UNIT_JOBS` says otherwise.
  `archive/perf/2026-12-24-units-by-default.sjsdVF/REPORT.md` holds the figures.
- Precedent agrees: GHC and OCaml compile separately by default and keep whole-program
  optimisation as the opt-in for a release.
- CI and a release stay whole-program. CI keeps no unit store between runs, so every unit
  would be lowered there, and the release binary keeps the half percent that inlining
  across modules is worth. The alternative, units everywhere, is not ruled out; it waits
  on a store CI can keep.
- Two binaries of one source are a way for a defect to show on the box and not in CI. The
  unit-built CLI printed the compiler's own IR byte for byte as the whole-program emitter
  does when this was adopted, and `test/selfcompile_unit_build.sh` repeats the comparison
  nightly, every unit lowered into an empty store.

## 7. The program record

A unit's key says when a unit need not be lowered again. It does not spare the front
end: to compute the keys the emitter parsed, resolved and checked every module, about
10 s of an 11 s run in which one unit changed. The record removes that for the commonest
edits: a change to bodies in a module or two, and a new function or a changed signature
that no other module names yet.

A finished emission leaves a record in the unit store (`tools.program_record`, "the program
record"): for every unit its source digest, its key, its interface digest, a digest of
its imports, a digest of the modules it sees, a digest of the ids the program gives its
types and file, and a digest of
its surface, which is `observedDecls` over the module as parsed less the signatures and
the constructors that stand alone (§2.6); beside them the names the program's ids were planned over, the
entry's IR and the names the entry's lowering read. A record is filed under the
compiler, the configuration, the entry's path, and the program's modules and files in
order.

The compiler build's emitter, once it has loaded the program, looks for the record of
the same modules (`partPlanOf`):

- **No module changed.** The manifest is written from the recorded keys and the
  recorded entry is printed. No front end runs.
- **A few changed (at most six), and each has the surface it had.** The emitter makes a
  process of its own for the attempt (`attemptPart`). That process loads an entry that
  imports the changed modules and nothing else, runs the ordinary front end over it,
  which is over their import closures, and lowers each changed unit against the
  recorded identity and the recorded interface digests of what it sees (`emitPart`). A
  changed module may import other modules than it did when every other unit still sees
  the modules it saw (`planAgainst`, from the modules as parsed). If
  each changed unit declares the types it did, has the interface
  digest it had, and tells nothing otherwise under a name that another unit or the entry
  read (from the reads the store keeps beside each recorded unit), no other
  unit's key has moved and the entry reads nothing that changed: the process writes the
  manifest with the new keys and the new record, and the emitter prints what the
  attempt wrote to standard error, which is the warnings of the modules it checked,
  and the recorded entry. Until 2026-12-25 an attempt's standard error went nowhere,
  and a warning an edit brought was printed by the next emission of the whole
  program and by none before it. The warnings of a module the part does not check
  are still printed by an emission of the whole alone.
- **A unit that is kept read what a changed one tells otherwise** (a body, a row, a
  signature or the constructors of a type). Its key is another one, and only lowering
  it gives that key. The attempt leaves the names of those units (`readersOf`) and ends, and the emitter makes the
  attempt again with them in the part: each is lowered from its recorded source under
  the conditions above, and may in turn tell something otherwise that a further unit
  read. A part grows that way to at most sixteen units over three attempts. On the
  compiler's own units (2026-12-24), an edit to the body of a small function of
  `compiler/support/util.mdk` that four units call took 52.6 G instructions through the
  whole emission and takes 23.7 G this way.

- **Anything else** (a changed surface, a changed interface, something the entry read
  told otherwise, a part that would grow past sixteen units, an error, more than six
  changed modules, a new or missing module, a changed entry or prelude): the emitter goes on
  as it did before the record existed. The attempt wrote nothing but units, each under
  the key of what it was lowered from, and what it said is not printed, so the whole
  emission reports whatever there is to report and finds those units in the store.

Why the result is the whole emission's result:

1. The key of a unit holds everything the unit's IR and what it hands on are a function
   of (§2.1). That was the store's assumption already; one gap in it closed here: a
   unit's IR declared the foreign functions of every module of the program, and now
   declares those of the modules it sees (`seenFacts`).
2. A module is checked and elaborated from itself and what it imports, so the front end
   gives it the same tree over its import closure as over the program. The key already
   held nothing of a module outside the closure; the part makes the front end's input
   match the key's.
3. The order a unit sees its imports in is a function of which modules they are (§2.2),
   which the plan found unchanged for every unit it keeps, and the ids
   of its types and file are the recorded ones while it declares the types it did.
4. Every other unit's key, and the entry's IR, are functions of their own source, of
   interface digests and of what they read by name (§2.5, §2.6). With the changed
   units' digests as recorded and nothing they read told otherwise, none has moved.
5. No module but the changed ones is checked. A body edit cannot change what another
   module's check says. A signature that stands alone can, and only for a module that
   writes its name: a use, an import by name, a binding of its own that the name would
   now collide with. A unit reads the signature under every name its source writes and
   every name its program holds, whichever module it means by it (§2.6, kind 4), and a
   module with an unsigned body that names the function reads it too (kind 5). The
   constructors of a type that stand alone can, and only for a module that writes a
   constructor or a field of the type (kind 8). So a module none of whose reads moved
   checks as it did, error for error, and one whose read moved is lowered with the
   part, after the front end has checked it there.

What holds it to that: `test/build_cmd_test.mdk` ("unit emit: an emission from the
record leaves what an emission of the whole leaves") emits a small program twice after
each of its edits, over a store with the record and over one whose emitter emits the
whole, and compares the manifests, every unit file with the reads beside it, the entry's
IR, the exit status and the diagnostics; it also pins which edits take which path. The same comparison over the
compiler's own source, twelve edits, is in
`archive/perf/2026-12-24-emit-from-record.yAQYjq/REPORT.md`, with the times: the emitter
took 2.6 s against 10.3 s after an edit to a body, and `make medaka` 13 to 18 s against
23 to 29 s.

Only an emitter with no front-end gate before it asks for a record (the compiler's
build); `medaka build` with units does not.

### 7.1 The record of a tree that has emitted nothing

A record is filed under its entry's path, so a new worktree has none. Its binary comes
from the build cache, and its first build after an edit emitted the whole program: 28 s
of a 40 s build where a tree with a record takes 2 to 6 s
(`archive/perf/2026-12-25-record-for-fresh-trees.BNyeKX/REPORT.md`).

Nothing in a record or in the entry's IR names the tree it was made in: the trap-site
files are written from the project's `site-root`. So every emission that leaves a record
also leaves it, with the entry's IR, in its unit directory under a name that holds the
compiler, the configuration and the program's modules and files, and no path
(`base-<id>.rec`, `base-<id>.ll`; `writeBase`). `test/build_native_medaka.sh` keeps that
pair in the build cache beside the binary the emission made (`record_store`), and a build
that restores the binary puts the pair in `.medaka/base-record` (`record_restore`), which
every emission of the tree is given as `MEDAKA_UNIT_BASE`.

An emission that finds no record of its own reads the pair (`baseRecord`) and plans from
it as from its own. The pair is held to what its own record is held to and to two things
more: its modules are the program's, in order, and the entry's IR is the text whose
digest the record holds, because the two files are copied one at a time. The plan then
compares every module's source with the recorded one, as it always does, so a pair of
other sources costs what its difference costs and a pair of sources too far away emits
the whole program. The first emission from a pair files the entry's IR with the tree's
own record, and the pair is not read again.

A pair is of one compiler: the tree's builder must be the binary, or one of the same
emitter sources, that made the cached binary's units. A tree whose builder is another
finds no pair under its name and emits the whole program as before.

A record is also lost when a tree's builder is replaced by the box's (`builder_take`),
because it is filed under the compiler that emitted: the tree has its sources' record
under the old builder's name and none under the new one's. So the builder's archive in
the build cache holds the pair of the emission that made the builder (`builder_put`),
and a tree that takes the builder takes the pair. The pair is of the main commit the
builder was built from, and the tree's sources are compared with it module by module as
with any record: a branch a few modules away from that commit emits those modules, 2 s
where the whole program took 35
(`archive/perf/2026-12-25-record-with-builder.6peJt9/REPORT.md`).

### 7.2 The builder of a tree that has none

A pair is of use only to a tree whose builder made it, and a new worktree has no
builder. The box's shared one is of `main`'s sources and of one code generator, so a
worktree of a branch with another code generator found none and took two stages: 84 s
for a build after one body edit.

The tree it was made from has a builder for that code generator. So a tree with no
builder for its code generator, when the box has none either, takes the builder of a
worktree on its line of work, with that tree's kept package and the pair every build now
leaves in `.medaka/base-record`: 14 to 20 s for the same build, and the same binary
(`archive/perf/2026-12-25-builder-from-kin.pBaEme/REPORT.md`). Who counts as on its line
of work, and why a tree that only shares a commit of main does not, is stated at
`builder_kin` in `test/lib/builder_share.sh`. `MEDAKA_BUILDER_KIN=0` switches it off.

Where no worktree hands one either, an edited tree takes the stored builder the box used
last, of another code generator, and is held to the comparison of the stdlib package
that a builder with other passes is always held to. A new tree that edits the code
generator and leaves the stdlib's IR alone builds in 23 to 29 s that way, where the cold
start took 94 to 99. A builder of an earlier main does not pass that comparison as a
rule, because it is an earlier front end too
(`archive/perf/2026-12-25-builder-last-used.wTRu8E/REPORT.md`).
`MEDAKA_BUILDER_LAST=0` switches it off. Until a one-stage build by such a builder has
stood, a refusal by it, or a link that fails on what it printed, starts the build again
with two stages.


### 7.3 A test's probe is emitted by the builder

`medaka test` of a file compiles a probe: a scratch program whose entry is a copy of the
test under a name made for the run, over the modules the test imports. Built whole by the
tree's own emitter it reused nothing between runs: every module the test reads was
checked, lowered and compiled at each run, 17 to 36 CPU-s for a test of a module in the
middle of the compiler.

A development tree already holds those modules as units: its `medaka` is linked from
them, its builder made them, and the store keeps them. So in such a tree the builder
emits the probe of a test of a compiler module as well, under the environment the build
gave it (`.medaka/builder/probe.env`, written by `probe_env_keep` in
`test/build_native_medaka.sh`; `driver.builder_probe.builderProbe` reads it). Every unit the
build made is found, with the object the last probe compiled of it, and the emission
lowers the test's own modules alone.

- **Which probes.** One whose test belongs to a project that names its trap sites from the
  tree's root, as `compiler/medaka.toml` does (`site-root`). A unit's key holds the paths
  its sites are written with, so a probe of any other project would share no unit and
  would leave units only it can read.
- **What the store keeps of a probe.** Nothing of its scratch modules: they are named for
  one run, so the emitter gives them no key (`unitStoreOfEnv`) and the module store takes
  no file of them (`module_store.withoutFilesUnder`). A module the test edited since the
  last build is lowered and stored as the build would store it, and the next build finds
  it.
- **Which compiler made the probe.** The builder, as it made the tree's `medaka` in a
  one-stage build. The verdict on the test's source is still the tree's own: the test
  verb checks the file before it builds anything. A tree whose code generator or runtime
  is not the builder's has no `probe.env` (the build writes none while the builder's
  stamp is of other backend or runtime sources), so its tests run through what it
  edited. `MEDAKA_TEST_BUILDER=0` gives the old path anywhere, as does naming an emitter
  (`MEDAKA_EMITTER`). CI builds no units and has no `probe.env`, so every probe there is
  built whole by the tree's own emitter, as before.
- **How a trap site is named.** From the project's `site-root`, as the build names it
  (`compiler/frontend/resolve.mdk:3:9`): the units are the build's. A probe built whole
  names a site by the loader's path, as before; the test file's own sites are named by
  its path either way.
- **When the builder cannot build it.** A builder older than the test's source may refuse
  what the tree's own compiler accepts. The probe is then built the old way, after one
  line on stderr that says so.

The choice was made under decision-triage (settled by the first question: a one-stage
build already has the builder compile every module of the compiler, and the probe links
the same units). Measured 2026-12-26, a second run of each test, in instructions:
`frontend/resolve_test` 47.5 G to 32.7 G, `types/tc_infer_test` 99.6 G to 68.7 G,
`ir/core_ir_lower_test` 47.2 G to 24.4 G. A probe of a few small modules costs 6% to 8%
more, because an emission whose units are all held still runs the front end over every
module (`archive/perf/2026-12-26-test-probe-builder-default.o7njSb/REPORT.md`).

A probe's scratch program has no record of its own, so its emission is forecast from the
record the build handed the tree (`program_record.handedRecord`): most of its modules are
modules of the program the build emitted, and the record says which of their units the
store holds. Those modules are read as their heads
(`docs/design/IMPORT-COST-DESIGN.md` §10.1). A test run prints nothing of its probe's
emission unless `MEDAKA_PERF` is set. Measured 2026-12-27, against the same compiler
with `MEDAKA_UNIT_HEADS=0`: `ir/core_ir_lower_test` 28.4 G to 23.5 G,
`backend/llvm_emit_test` 28.3 G to 23.7 G, `types/tc_infer_test` 41.4 G to 35.4 G,
`support/util_test` 10.4 G to 9.7 G
(`archive/perf/2026-12-27-emit-heads-first.rRQ0ic/REPORT.md`).

### 7.4 An oracle is emitted by the builder

An oracle (`test/build_oracles.sh`, `compiler/entries/*.mdk`) is a program over the
compiler's own modules: a stage of the compiler behind a `main` that prints what the
stage made. Built whole it costs what a whole emission of the compiler costs, and a
gate needs it built again after every edit. So in a development tree the script asks
`medaka build` to hand the oracle to the builder (`MEDAKA_BUILD_BUILDER=1`,
`driver.builder_probe.builderOf`), under the rules of §7.3: the same builder, the same
environment (`probe.env`), the same store, the same fallback to the tree's own emitter
when the builder does not build the program, and no builder at all in a tree that
edits the code generator or the runtime, or in CI.

- **Why the build must ask.** A program `medaka build` makes may be the thing under
  test (the self-compile fixpoint, a codegen fixture), and then the tree's own emitter
  is what the test is of. An oracle is run for what it prints, and no gate compares its
  machine code. So the verb takes the builder only under the variable, and the oracle
  script is what sets it.
- **The profile.** `medaka build` bakes the profile of `main` into the program unless
  `--no-confine` is given, and an oracle is built without that flag in CI. The profile
  is in the entry's unit alone, and the store keeps no entry, so the request is no part
  of a unit's key: it is in the key of the program's record, which holds the entry's IR
  (`unit_run.KeyConfig`). A program built to hold itself therefore reads the units
  the tree's build left, and an oracle is the same program by either path.
- **Who checks the oracle's source.** The builder's front end, as it checks the
  compiler's own source in a one-stage build. The tree's own verdict on that source is
  `make check-self` and `test/typecheck_compiler_source.sh`, which run the tree's
  typechecker.
- **Objects.** An oracle is compiled at `-O0` (`ORACLE_OPT`), so its units' objects are
  others than the build's, kept in the same store (`driver.unit_objects`). The first
  oracle a builder emits compiles every unit once; after that, the units edited since.

Measured 2026-12-27 on the shared box, a build after the first, by
`FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one <name>`:
`check_all_main` 28.5 s and 27.7 CPU-s whole to 9.8 s and 8.6 CPU-s;
`oracle_multicall`, which a `--for` build makes, 123.5 s and 121.6 CPU-s to 14.3 s and
14.1 CPU-s. The first build with a new builder took 48 s and 56 s. The oracle runs as
fast (15.3 G to 15.5 G instructions over one input) and prints the same
(`archive/perf/2026-12-27-oracles-from-units.G13R3Z/REPORT.md`).

The choice was made under decision-triage, settled by the first question as §7.3 was:
the units an oracle links are the ones the build already made of the same modules.

## 8. What a unit may not decide for its program

A stored unit serves every program with the same closure, so its emission may not depend
on a fact of the program that its key does not hold. Where a whole-program emission reads
such a fact, a unit does one of three things: it takes the answer that is right for every
program, it is told by the units it sees, or it leaves the decision to the entry's unit,
which sees them all.

| Fact of the program | What a unit does |
|---|---|
| Whether the program hosts the VM (`llvm_emit_setup.buildEmitState`) | Every unit registers its static cells. The VM takes a literal only when its cell is registered, and a unit cannot tell whether another one names a `vm*` extern. A program without the VM pays for the registration: about 45,000 instructions at start and 46 KB for `println "hi"` (2026-12-23). |
| Whether the program loads bytecode objects (`siteFileTable`) | The entry's unit makes `mdk_binary_sites` writable. |
| Which instances exist | An impl is named by its canonical key (`stampImplSymbolsWith`), the sole-instance passes stay off (`wholeProgram`), and arithmetic through a dictionary tests the header, whose one possible clash is refused (`numTestClash`). |
| The calls that make a function an entry of a tail-modulo-cons group | Every member gets a define (`emitGDispFor`). |
| The files of trap sites, and the ids of types | Planned once over the program and held in the key (`runIdentity`); the entry's unit defines the table. |
| The initialisers and their order, `main`'s type, the manifest | The entry's unit alone reads them. |

The runtime merges the segments the units register into one at the first lookup
(`mdk_merged_static_segments`): searching 450 of them one after another cost a
`medaka run` of `println "hi"` 159 million instructions beyond the 240 million of a
binary linked whole.
