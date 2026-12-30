# Run-time regions for the compiler's passes

**Status:** in the tree, off by default, for the compiler's own passes only
(2026-12-28). Val approved this stage on 2026-12-28: the runtime part and an internal
`withRegion`, behind a switch, at the call sites that paid in the prototype. A public
surface and a typed design are not decided and are not part of this document's claim.
Measurements: `archive/perf/2026-12-28-runtime-region-prototype.gTsh43/REPORT.md` (the
prototype) and §8 (this form).

Since 2026-12-29 a build can also make chosen functions of any program region sites,
with nothing written in the program's source (§12), and since 2026-12-30 `medaka
regions` chooses those functions from runs of the program and writes a placement
file that `medaka build` reads. That is a tool for testing the runtime and for
measuring where a region pays. It is not a surface: no program's source names a
region, and a built program opens one only when it is run under `MEDAKA_REGIONS=1`.

## 1. The problem

The collector is the largest single cost of the compiler's own work: in a `check` of
the compiler it is over a third of the cycles, most of it marking. A pass of the
compiler over one module builds a great deal and hands on little: the parser's
intermediate lists, the resolver's scopes, the typechecker's substitutions and
constraints are dead when the pass returns. The collector still finds that out by
tracing what is alive, again at every collection.

The generational mode (`compiler/RUNTIME-DESIGN.md` §9.1) removes part of that cost by
not tracing old cells again. A region removes it for one pass by not tracing at all:
the pass allocates from a bump arena, and when it returns the runtime copies out what
is still reached and drops the arena.

## 2. What a region is

```medaka-nocheck: the signature of withRegion alone; its body calls two externs that only the compiler's own modules may name
withRegion : RegionSite -> (Unit -> <e> a) -> <e> a
```

`withRegion site f` (`compiler/support/region.mdk`) is `f ()`. With `MEDAKA_REGIONS=1`
in the environment of a native binary, the cells `f` builds are taken from an arena,
and when `f` returns the arena is emptied after its result, and every cell reached
from outside the region, is copied out. Nothing is declared in a type, and no value
changes: a program prints the same with regions on and off, and a `Ref` or an array
that leaves a region is still the one cell.

It is two externs, `regionEnter : Int -> Int` and `regionLeave : Int -> a -> a`
(`stdlib/runtime.mdk`). The first takes a site number for the runtime's counters and
returns a token; the second takes that token and the value to return. The token is
the place of the `regionEnter` among the thread's calls not yet left, counted whether
or not a region was opened, so a `regionLeave` that is given another's token ends the
program with a message in every run, not only in the runs that open regions.

Both are internal externs (`internalExterns`, `compiler/frontend/resolve.mdk`): the
standard library and a project built with `allow-internal` can name them, a user
program cannot. §6 says why.

## 3. The runtime

The contract is the comment above `MDK_RGN_MAX_DEPTH` in `runtime/medaka_rt.c`. In
outline:

**Allocation.** While a region is open on its thread, `mdk_alloc_fields` and
`mdk_array_alloc`, which serve every cell emitted code builds, take the cell from the
region's arena behind one word that holds its size. Each nesting depth has its own
64 GiB stretch of one reservation (`MAP_NORESERVE`), so the depth of an address is a
shift, and at most 16 regions are open at once; a `regionEnter` past that opens
nothing. Pointer-free cells (a String, a Float, a ByteBlock) stay on the collected
heap: nothing in them is followed, so they need no copy. A value cell the C runtime
builds (`mdk_alloc`: the cells of `++`, of `arrayFromList`, a partial application)
also stays on the heap and is listed, because C code fills it with no barrier.

A cell of 1 GiB or more, and a cell the arena has no room for, also comes from the
heap and is listed, so a request that cannot be met fails as it does with no region
open.

While a region is open the thread's table of free lists is set aside, so the test
`mdk_alloc_fields` already makes of that table sends it to the arena. The free-list
hit, which is the path nearly every allocation of a program without regions takes,
therefore has no test for a region in it; a miss makes one before it refills.
`mdk_alloc` and `mdk_array_alloc` each test for a region; emitted code calls neither
for a constructor or a closure.

**Exit.** `regionLeave` copies out, to the enclosing region's arena or to the heap:

1. what its argument reaches;
2. what is reached from every older cell a store wrote one of the region's cells into.
   The store barrier lists those cells. It is the barrier the generational mode
   already has (`mdk_gc_wb_val` after `setRef` and `arraySetUnsafe`, `mdk_gc_wb` at the
   runtime's own stores); one flag, `mdk_wb_active`, turns its slow path on for either
   mode;
3. what the listed runtime cells hold;
4. what the runtime's statics hold (`mdk_rgn_fwd_statics`).

A cell is copied once: its size word becomes a forward to the copy. No code of the
program runs between the first copy and the end of the exit, so no stale address is
used. The arena is then empty and the next region of that depth starts at its base.

**The collector** scans every open arena, and the lists above, as roots. A collection
inside a region therefore still traces the arena; what a region saves is the tracing
of cells that died before the collection that would have found them, and the sweep.

## 4. Why the exit may move cells

The collector is conservative and never moves a cell, so it may guess what a word is.
The exit moves cells, so it may not: a word it takes for an address must be one, and
must be a cell's. Three things make that so. The prototype established none of them.

**It reads value cells only, and never their first word.** The exit reads arena cells,
listed runtime cells and cells the barrier listed. Word 0 of each is a header (a
constructor tag, an arity, a length, a dictionary's hash) and is skipped: every layout
of `runtime/medaka_abi.h` has its first value at word 1. Every later word is a tagged
immediate, an `Option` word, a cell's address, or a word that cannot be an address in
the arena (a closure's entry, the argument count of a partial application). Raw
machine words live in pointer-free cells, which are not read. Three allocations that
held raw words in scanned cells were changed for this: a boxed Float, and two
ByteBlocks of the process and stdio runtimes, are now pointer-free. The runtime's own
structs and scratch buffers moved from `mdk_alloc` to `mdk_alloc_private`, which is
the same heap allocation, not listed and not read; `mdk_gc_wb_private` is the barrier
after a store into one. A value that points into a closing arena at no cell of it
ends the program: an earlier exit missed a cell, and guessing would hide it.

**One thread.** Regions belong to the thread that opened the first one, the
program's. `regionEnter` on another thread opens nothing. The runtime's other threads
(the process launcher, the name lookup) are handed native copies of their inputs and
never a cell, so none of them allocates in or points into an arena. `process.submit`
makes its copies before it returns for this reason: the launch thread used to make
them later, from the program's lists, and a region left in between took the lists
with it.

**No value where the exit does not look.** A cell built in a region and kept past the
call that stored it, somewhere the exit does not read, is gone when the region is
left. The audit of `runtime/` found two statics that held a program's cells. One
was the queue of submitted processes, above, which holds none now. The other is the
forms cache of the file-bound check, which keeps the last eight grants it resolved and
compares the next grant with them cell by cell. The exit forwards those eight words.
Today every grant's first cell is static data or a cell the C runtime built, so the
listed-cell rule already keeps the cache right; the forward makes it right for a
grant built any other way. No other static, table or function-local static of the
runtime holds a cell that holds cells. Frames of the file-bound stack are C frames
inside the region they were pushed in. A recover scope, the one jump that leaves C
frames behind, is entered by the VM alone, after the mode has ended.

## 5. What a region asks of the code inside it

- **Barriers.** A store into a cell that is older than the region must be followed by
  the barrier. Emitted code and the C runtime do that; `runtime/vm/` does not, so
  loading a bytecode object ends the mode for the process, and doing so inside a
  region is fatal. `medaka run` and `medaka test` compile in regions and run the
  program with none. A binary whose emitter wrote no barriers never opens a region
  (`mdk_gc_barriers_emitted`).
- **Paired calls.** `withRegion` is the only caller of the two externs, and it calls
  both around `f ()`. Two things follow that the runtime cannot check. After the
  exit a frame uses the result and nothing else built in the region, because every
  other value of the region was local to `f`: a caller of the bare externs could keep
  a local across `regionLeave` and read an emptied arena. And a function that fills
  a cell it allocated, which writes no barrier (a constructor, an array builder, a
  tail-construction hole, the closures of a recursive group), has no region left
  open between the allocation and the fill: one entered in between was also left,
  and its result copied out, before the fill. So the cell and what fills it are of
  one region.
- **Foreign code.** C code linked through the FFI that keeps a cell in a static of
  its own is not followed.

## 6. Why it is internal

- The bare externs are unsafe: a value kept across `regionLeave` is a read of freed
  memory (§5). `withRegion` is safe to call, but its safety also rests on §4, which
  holds for the compiler and the standard library because they were audited, and
  for no foreign code.
- Where a region pays is a measured property of a call site (§7), and a region in
  the wrong place costs time and memory with no error. A public `withRegion` would
  be a performance annotation with no check behind it.
- The typed design (regions in types, or a checked `withRegion`) is still open, and
  a public untyped form would have to be kept beside it.

## 7. Sites

A region pays when its body allocates far more than it returns, its arena stays
under a few hundred megabytes, and no enclosing region runs a loop over it. It loses
when it wraps a whole-program pass: the arena then holds everything, and the exit
copies most of it.

| Site | Where | In `check` | In `build` |
|---|---|---|---|
| `ParseModule` | `parsedModule`, `compiler/driver/loader.mdk` | yes | yes |
| `ResolveModule` | `resolveModuleUnder`, `compiler/frontend/resolve.mdk` | yes | yes |
| `DesugarModule` | `desugarIn`, `compiler/frontend/desugar.mdk` | no | yes |
| `CheckModuleBody` | `checkBodyImpl`, `compiler/types/tc_module.mdk` | yes | yes |
| `EmitFunction` | each function of `emitFns`, `compiler/backend/llvm_emit.mdk` | no | yes |

The prototype tried seven more, around the whole-program passes of the emitter
(`core_pass.step`, `lowerProgramEmitPasses`, `dceFilter`, `dictPassModulesIfEnabled`,
`auditChunks`, `validateForEmission`, `planOver`). With them the emitter over the
compiler was 13% slower and its peak memory went from 4.5 to 12.1 GB. They are not in
the tree. `EmitFunction` is the prototype's site 8.

A new site is added to `RegionSite` with the next number, measured on and off with
`MEDAKA_REGIONS_SITES` and `MEDAKA_REGIONS_STATS=1`, and kept only if it pays.

## 8. What it measured

CPU seconds (user plus system), the mean of interleaved rounds with the range, on one
shared box; "base" is the commit this work started from. Report:
`archive/perf/2026-12-28-runtime-regions-in-the-compiler.gJN9M2/REPORT.md`.

`medaka check compiler/driver/medaka_cli.mdk` (520 modules), six rounds:

| | CPU-s | Peak memory |
|---|---:|---:|
| base | 21.63 (20.97 to 22.22) | 2,277 MiB |
| regions off | 21.10 (19.17 to 22.85) | 2,276 MiB |
| regions on | 15.59 (13.89 to 16.93) | 1,923 MiB |
| regions off, generational at 64 MiB | 18.38 (15.19 to 20.15) | 1,670 MiB |
| regions on, generational at 64 MiB | 16.65 (15.28 to 18.25) | 1,595 MiB |

The emitter over the compiler's own source, three rounds:

| | CPU-s | Peak memory |
|---|---:|---:|
| base | 67.86 (65.74 to 71.24) | 4,457 MiB |
| regions off | 67.09 (65.69 to 69.34) | 4,460 MiB |
| regions on | 60.21 (58.28 to 61.48) | 4,477 MiB |
| regions off, generational at 64 MiB | 65.00 (62.36 to 69.25) | 4,970 MiB |
| regions on, generational at 64 MiB | 60.00 (58.03 to 62.20) | 4,106 MiB |

Regions take 26% off `check` and 10% off the emitter, and both print the same bytes.
Off, the tree is not distinguishable from the base in CPU time; a `check` executes
0.13% more instructions.

In that `check`, 1,519 regions allocated 7.0 GB from arenas and their exits copied
0.53 GB of it out, in 2.1 s. The typechecker's site has 4.8 GB of the 7.0, and its
largest arena is 186 MB. In the emitter, 36,229 regions allocated 9.7 GB and copied
1.0 GB out, in 3.8 s.

## 9. The environment

Read once, at the first `regionEnter`:

| Variable | Effect |
|---|---|
| `MEDAKA_REGIONS=1` | regions are opened; without it both calls only count |
| `MEDAKA_REGIONS_VERIFY=1` | an arena's addresses are never used again and its pages are made unreadable at the exit, so the use of a cell that was not copied out is a fault, and a write of one into a cell ends the program at the write (a copy of many words into a cell is not looked at; a cell among them faults when it is read). For tests: a nesting depth has 64 GiB of addresses. With under 1 GiB of them left a call at that depth opens no region; a region opened with more left that then outgrows it ends the program |
| `MEDAKA_REGIONS_SITES=1,4` | only the regions of those sites are opened. A site is a number, or the name of a function the build made a site (§12), written without the `*` the build's variable takes. A listed site that no call named has a `regions-listed` line among the counters; a call on another thread than the regions', or after the mode has ended, is not seen |
| `MEDAKA_REGIONS_EVERY=N` | of the calls that would open a region, every Nth does: for running a program that enters a site very many times under the check |
| `MEDAKA_REGIONS_CENSUS=1` | without `MEDAKA_REGIONS=1`: no region is opened, and each site's calls and the bytes allocated inside them are counted and printed as the program ends (§12) |
| `MEDAKA_REGIONS_STATS=1` | counters on stderr as the program ends, a line for each site: its regions, the bytes their arenas handed out, the bytes their exits copied out, "alone", the bytes its calls put in arenas with the regions inside them counted, which is what its own arenas would hand out were no other site open, and "skipped", its calls that opened no region (16 were open, or `MEDAKA_REGIONS_EVERY` or the check passed the call over), which the other figures lack. A region is counted when it closes, so one the program ends inside is in no line |
| `MEDAKA_REGIONS_STATS_FILE=path` | the counters are added to the end of that file instead. The file is opened only when regions or the census are asked for: before a built binary holds itself to its effect row, and at the first `regionEnter` of one that does not hold itself. A file that cannot be opened is said on stderr |
| `MEDAKA_REGIONS_BREAK=N` | the exit skips one kind of cell it follows, for the test of the check: the cells the barrier listed (1), the result (2), the runtime's cells (3) |
| `MEDAKA_REGIONS_PROCESS=pid` | the variables above are read by the process of that number alone. A program it starts has its environment, and opens and counts nothing and adds nothing to its file. `medaka regions` sets it for each of its runs (§12) |

The mode needs the vendored libgc (8.2) and stays off without it, whatever the
environment says. It has run on Linux x86-64 only.

## 10. Engines

| Engine | `regionEnter` | `regionLeave` |
|---|---|---|
| native | `mdk_region_enter` | `mdk_region_leave` |
| VM | the same C functions; the mode is off once bytecode is loaded, so they count and check the token | |
| tree evaluator | `-1` | its second argument |
| WasmGC | `-1` | its second argument |

## 11. Tests

`test/regions_test.mdk` (nightly, the `compiler-breadth` job) builds the programs of
`test/regions_fixtures` and requires the same output with regions on, under the
check, under forced collections and with the generational mode and its check; that
each `MEDAKA_REGIONS_BREAK` value is stopped by the check; that nested regions give
the same whichever of their sites are opened; that a wrong token stops the program
with regions on and off, with what it printed before written out; that a child
submitted in a region is started with the arguments and the environment built there;
that an array of more than 1 GiB made in a region is the same array after it, and
one no heap can hold fails as it does with no region; that the check stops a program
at the write of a cell its exit missed; and that the compiler's `check` output, the IR it emits and a `medaka run`
are the same with regions on. `scenarios.mdk` there has one function
for each way a cell leaves a region. A new way (a new kind of store into an older
cell, a new static that holds a cell) needs a function there.

The same file builds `function_sites.mdk` with its functions made sites by the build
(§12) and requires: the same output with every function a region, in each of those
modes; the regions each function opened, none for two functions on a cycle or for a
forwarder the inliner took; that the forwarder chosen by name opens its region at
each call, and after `*` makes no site; that a site listed by name is the only one
opened, and a listed name no call gave is reported; that `MEDAKA_REGIONS_EVERY`
opens its share; the census's counts, and a listed site's bytes outside the other
listed sites; the counters in a file, for a program that performs `<Stdout>`
alone; and that a depth out of addresses under the check opens no more regions.
`alloc_bytes.mdk` there bounds `allocBytes` from both sides, with regions off, on
and checked, for a list that three exits copy and for copies that alternate with
cells built outside any region, begun at two places in the collector's block. Each
of its lines is `False` on one of the two earlier forms of the count.
`compiler/ir/core_region_sites_test.mdk` tests the pass on Core IR.

For what a profile reads, the same file requires: that a site's "alone" counts the
regions inside it, and once for a site entered again inside itself, whose
"deepest" the census gives; that the census counts a call the program ends inside
(`ends_inside.mdk`) and calls under more than 4,096 open ones, which also open
regions (`deep.mdk`); that the program's line gives the most the heap held and not
what it holds at the end (`drops.mdk`); that a process `MEDAKA_REGIONS_PROCESS`
does not name counts and opens nothing; and that a site's line counts its calls
that opened no region under 16 others (`chain.mdk`).

The same file profiles `placement.mdk` with `medaka regions` and requires the one
function its placement should hold, the same output from a build with that
placement, and the regions the build opened there. It profiles `reentered.mdk`,
whose loop runs through a function value, and requires that the function on the
loop is left out and named, and the function it calls placed; `starts.mdk`, and
requires that the program it starts is not counted; `chain.mdk`, and requires
the function under 18 others placed; `lost.mdk`, and requires the function a
dropped site had covered placed; `nested_short.mdk`, and requires the outer of
two functions that fall short together placed once the inner one is dropped;
and `unclosed.mdk`, and requires the function the program ends inside named. It
profiles `placement.mdk` under a file name with a space, and requires that a
build reads the placement and opens its regions, and under one with a comma,
and requires the functions named as left out.
`compiler/tools/regions_cmd_test.mdk` tests the choice on written reports, the
runs that measure and the rounds that choose among them, and
`compiler/driver/region_placement_test.mdk` the file and the check of names. What
`medaka build` does with a placement is in the merge tier, in
`test/build_cmd_test.mdk`: the file beside the entry, the two flags, the
environment, the warning, a file it cannot read, where the verb writes, and that
the heap it records is the program's and not the profiler's.

The nightly job `regions-soak` runs gates of the merge tier that put the compiler's
verbs over the most inputs with `MEDAKA_REGIONS=1` and the check on in every process
they start. A red there is read as a cell the exit missed first.

## 12. Functions made sites by the build

`MEDAKA_REGION_FUNCTIONS`, read by `medaka build`, makes functions of the program
region sites (`compiler/ir/core_region_sites.mdk`). A chosen function `f` becomes a
wrapper that enters a region, calls the function's body under another name and
leaves the region with the result, which is what `withRegion` does around a call.
A function that calls itself keeps its loop: the calls inside are the body's, and
one region holds them. The site is the function's name, `module.function`, passed
to `regionEnter` as a string below the level of types; the runtime counts and
switches a named site as it does a numbered one. The pass runs for a native build
alone: `medaka run` and a WasmGC build do not read the variable.

| Value | Chooses |
|---|---|
| `m.f` | `f` of module `m`, wrapped before the optimising passes, as if its source held the region: a call the inliner takes carries its region with it |
| `*m.f` | `f` as the optimising passes left it: its code is a normal build's, and a call the inliner took opens no region. These are the functions a census counts |
| `*` | every function the optimising passes left |

Several are separated by commas. A name that no top-level binding of the program
has makes no site, and the build warns of it (`W-REGION-SITE-UNKNOWN`) and goes on:
the placement is older than the program. A name with no module is such a name,
in a program of one file too. The check reads the source. It does not
see that the inliner took a function, which `*m.f` then makes no site of with no
warning, and it does not judge a site named by a generated symbol (a name with a
`$` before any `/`), which no source name stands for. The sites a build made are
the ones its run's counters name.

The functions are the program's top-level bindings. A method written in an `impl`
is not one and is never a site; what it allocates is counted at the site that
calls it. A copy of a method that an earlier pass made a binding of is a site,
under the name that pass gave it.

A function is left alone when it takes no argument, since a top-level value is
computed once, and when it is one of several top-level functions that call each
other in a cycle: each turn of a loop written that way would hold a frame and a
region open. A cycle through a call of a function value (an argument, a field, the
content of a `Ref`), or through an interface's method, is not seen, and such a
loop does run out of stack when a function on it is chosen.

### What a region holds

A region keeps every cell allocated inside it until it closes: its arena, and the
collected cells the arena refers to, because the collector scans an open arena as a
root. A region around a whole run therefore holds what the run allocates, not what
it keeps. `stdlib/json_test.mdk` allocates 3.6 GB and peaks at 295 MB; with a region
around its test runner it passed 8 GiB and was stopped. A site is safe to open only
if no one call of it allocates more than the program can hold, which is what the
census's "largest" says.

### The census

`MEDAKA_REGIONS_CENSUS=1` opens no region and counts, for each site: its calls that
are not inside another call of the same site; the bytes the collector handed out
inside them; the most one call took; and "outermost", the bytes of those of its
calls that are inside no call of another site `MEDAKA_REGIONS_SITES` lists,
whatever they call themselves. The outermost figures of the listed sites add up to
what the collector would hand out inside regions at all of them, with nothing
counted twice. "Deepest" is the most of a site's calls open at one time, over 1
for a function entered again inside a call of itself. Calls are counted however
many are open around them, and a call the program ends inside, as the last
request of a server that ends in `exit`, is counted with what it had allocated.
A `regions-program` line gives the bytes the program allocated and the most its
collector's heap held, read as each collection starts and as the program ends,
and a program built to hold itself to its effect row writes that line though it
enters no site. A build with `*` runs at about half speed, since every call
enters and leaves, so it is a build for the census and for tests, and the
program is built again with the sites chosen.

### The profile

`medaka regions <file.mdk> [-- <argument>...]` (`compiler/tools/regions_cmd.mdk`)
chooses a placement from runs of the program, each with the arguments given and an
empty standard input. It builds the program twice: with no site, and with `*`.

The build with no site is run once under the census, for the most the program's
heap holds. The build with `*` is no measure of that. A site holds its
function's frame until the call returns, so a loop that runs through a function
value holds a frame a turn there, and each frame keeps alive what its turn had let
go: a loop of 216,000 turns whose plain build's heap holds 34 MB held 696 MB
built with `*`. The process's own peak is no measure either: the kernel's
count of it outlives `execve`, so a small program reports the size of the
`medaka` that started it. Nor is the heap's size as the program ends: the
collector gives pages back after a collection, so a program that dropped a large
structure early ends with a small heap. The census reads the size as each
collection starts.

The build with `*` is then run for four things:

1. A census. The eligible sites are those no call of which allocated more than a
   budget, whose calls allocate a floor or more on average, and that were never
   entered again inside a call of themselves ("deepest" over 1). The last is the
   guard for the loop the pass does not see: a function entered again through a
   function value or a method is on such a loop in the profiled run, and a site
   there would hold a frame a turn in the built program, regions on or off. The
   verb names the functions it left out for it.
2. Runs with regions at the eligible sites. The census's bytes are the
   collector's, and they do not say what a region would hold: a cell that holds
   no pointer (a String, a Float, the bytes of a file) and a cell the runtime
   builds for itself (the cells of a list `++` builds, a partial application)
   are the collector's with a region open too (§3). So these runs read, for
   each site, the bytes its calls put in arenas, the regions inside them counted
   with its own ("alone", §9), and the bytes its exits copied out. The
   candidates are the sites whose regions held the floor or more each, held the
   share or more of the program's bytes together, and copied out a fifth or less
   of what they held. A site that returns most of what it builds gains nothing
   from a region and pays for the copy. A site with no line there closed no
   region: the program ended inside its calls, and the verb names it. The
   first run lists every eligible site. At most 16 regions are open at once (§3), so a call with 16 open
   around it opens none and its site's figures lack it ("skipped", §9). The
   sites with such a call are listed alone in a further run, where fewer regions
   are open around their calls, and so on until a run measures no site more, or
   for eight runs. The verb names the eligible functions no run measured whole.
   Sites that are each under 16 of the others in some call are measured by no
   run of this kind, and are among those named.
3. A census with the candidates listed. The chosen sites are the candidates that
   allocate the share or more of the program's bytes outside every other
   candidate, so a function whose cells a caller's region would hold is left out.
4. A run with regions at the chosen sites alone, for what each site's own
   arenas held and copied out with the others open. A site whose regions there
   fall short of step 2's limits is no candidate after all: a site inside it
   that is also called elsewhere, and so was chosen too, takes its cells. Steps
   3 and 4 are then made again without it, so that a function its calls had
   covered can be chosen in its place, until a round drops none. When several
   fall short in one round, a census with those listed says which have calls
   inside another of them; those are counted again among themselves, and so
   on down to the innermost, which goes first: a site around it may have
   fallen short only because its regions took the cells, and is judged again
   without it. What the verb prints and the file records of each site are the
   last run's. After eight rounds the verb writes the sites that held in the
   eighth and says that its figures are of a run with others open too.

A module is named after its file, and only an entry's file can have a name that
is no module's. A function with a name the placement file cannot hold, one with
a comma, a `*` or a tab in it, a space at an end, or 511 bytes or more (a report
cuts a name there), is left out before step 2 and named. Three cases are not
handled:

- An entry whose file's name holds a `$` has its functions taken for generated
  symbols, and they are left out with no line.
- An entry whose file's name holds a dot, or is a library module's (`list.mdk`),
  is named by the file's whole path, and so are its functions: its placement
  holds where it was written, and elsewhere the build warns of each name.
- A function with calls that returned and a call the program ended inside is
  judged by the regions that closed.

| Limit | Default | Reason |
|---|---|---|
| budget | an eighth of the most the program's heap held, and 1 MiB or more; `--budget <bytes>` sets it | the regions open at one time hold what the call of the outermost has allocated and the copies the inner ones left in it; the budget bounds the first, in the profiled runs |
| floor | 1,024 bytes a call, and a region | a call that allocates less frees less than its region's entry and exit cost |
| survival | 200 thousandths of what the regions held | step 2 |
| share | 5 thousandths of the program's bytes, held in step 2 and allocated outside the others in step 3 | a site under it is not worth its wrapper |

Each run must end with status 0. One that does not stops the profile with the
run's last lines on standard error, and no placement is written. A run of the
build with `*` that a signal ended is said to be of that build: a program whose
loop through a function value is long enough runs out of stack, of memory or of
time there and not when it is built plainly, and such a program cannot be
profiled (§13).
Sites the program's source placed by number and sites named by a generated symbol
are left out: the first are sites already, and a generated symbol is not the same
from one build to the next. The eligible names are one environment variable, so
past 120,000 bytes of them the sites that allocate most are kept. Each run names
its own process (`MEDAKA_REGIONS_PROCESS`, §9), so a Medaka program the profiled
one starts opens and counts nothing: the profile is of the one program.
The verb says when two of its censuses allocated amounts a twentieth or more
apart, since the runs are then not the same run.

The placement is a TOML file, `<file>.regions.toml` beside the entry unless `-o`
names another (`compiler/driver/region_placement.mdk`): `version = 1`, the program,
its arguments, the figures and limits of the profile, and a `[[site]]` table for
each function with its `function`, `calls`, `largest`, `held` and `copied`. A
reader needs `version` and each `function`, so a placement can be written by
hand. It refuses another version, a table that is no `[[site]]`, a `[[site]]`
with no `function`, a key that is none of a placement's, and a `function` that
is empty, holds a comma or a `*`, or begins or ends with a space, which the
build's variable would read as other names: each would otherwise be a placement
with other sites than its writer meant, and no word of it.

`medaka build` reads the placement beside the entry and gives each function to
the pass after `*`. `--regions <file>` reads another and `--no-regions` reads
none. `MEDAKA_REGION_FUNCTIONS` in the build's environment stands before the file
beside the entry, and a flag before both. A placement the build cannot read stops
the build. The functions are in the key of the build's stored units.

A placement holds for runs like the ones profiled. A budget read from a small
input lets a site through whose calls hold far more on a large one, and nothing
at run time bounds what a region holds (§13). So a region still opens only under
`MEDAKA_REGIONS=1`. Without it a program built with a placement pays a call and a
test at each site and prints what a plain build prints, and it holds a frame at
each site as it does with regions on. The profile's guard is of the profiled
runs: a run that enters a placed function again through a function value, where
the profiled ones did not, grows the stack by a frame a turn, and so does a
placement written by hand that names such a function.

### What it found

Report: `archive/perf/2026-12-30-regions-outside-the-compiler.9oq0Eb/REPORT.md`.

With every function a region under the check, 182 of the 183 files of `stdlib/`
report under `medaka test` what they report plain, and the 378 single-file programs
of `test/engine_fixtures` print what they print plain: 162 million and 2.3 million
regions. The file that differs is `stdlib/json_test.mdk`, for the reason under "What
a region holds". The compiler built with `*` checks its own source to the same
output under the check with regions at 761 of its functions, 3.1 million regions.
No run used a cell its region had freed. The sweep found one fault in the runtime:
`allocBytes` read the collector's count alone, so a region's cells were not counted.
It now counts a cell where it is built, in an arena or in the heap, and not again
where an exit copies it: each copy takes away what the place it went to counts for
it. The collector counts a block of small cells when the block is taken, not as each
is handed out, so the copies cannot be read off its total. An arena counts a cell as
its bytes and a header of 8 bytes, and the collector counts the size it rounds the
cell to. The two agree for a 24-byte cell; an arena counts more for a 16-byte cell,
and less for a cell of some hundreds of bytes, which the collector rounds up by as
much as a third. In the review's probes the figure with regions on ran from 22%
over the plain one, for arrays of one element, to 39% under it, for arrays of 100.

CPU seconds, the mean of interleaved rounds:

| Program | Sites placed | Share of its allocation | Plain | Regions on |
|---|---:|---:|---:|---:|
| PDS request driver, 9,000 requests | 1, around the request | 63% | 2.82 | 2.30 |
| the same | 18, from the census | 96% | 2.82 | 2.14 |
| the compiler's `check` of itself | 5, placed by hand (§7) | 77% | 24.89 | 15.05 |
| the same | 9, from the census | 94% | 24.89 | 14.44 |
| `stdlib/json_test.mdk` | 3, from the census | 4% | 4.98 | 4.95 |
| the same | 12, by allocation alone | 74% | 4.98 | 5.90 |

The compiler here is a `medaka build` of its source, which lacks the collector
headroom `./medaka` links, so its plain figure is higher than §8's and the two rows
compare placements with each other. Three of the census's nine sites enclose the
three hand-placed sites `check` uses; the other six are new, and the nine take 17%
less memory than the five.

The last row is the case for step 2. The JSON library's largest allocators return
what they build: regions at the twelve sites that allocate most copied 41% of their
bytes back out, and the program ran 18% slower. With the survival ceiling the
census leaves it three sites and no change in time.

### What the profile chose

Report: `archive/perf/2026-12-30-regions-profile-verb.NnAv04/REPORT.md`. `medaka
regions` with its defaults, on three programs. CPU seconds and peak memory, the
mean of five interleaved rounds:

| Program | Sites placed | Held in arenas, of its allocation | Copied out, of what was held | Plain | Placement, regions off | Placement, regions on | Peak memory in MiB, plain and on |
|---|---:|---:|---:|---:|---:|---:|---:|
| PDS request driver, 3,000 requests | 9 | 52% | 2% | 3.23 | 3.22 | 2.20 | 73 to 78, 74 to 89 |
| the compiler's `check` of itself | 9 | 93% | 8% | 26.48 | 26.26 | 15.83 | 1,946, 1,524 |
| `scripts/agent/template.mdk` over the checkout | 2 | 6% | 10% | 0.39 | 0.37 | 0.38 | 79, 82 |

The PDS driver's peak with regions on differs from run to run, over the range
given; the other two are means.

The share held is what the arenas of the placement's regions handed out, read
from the run with regions at the placement's sites. It is not the census's
figure. The census counts what the collector hands out inside a site's calls, and
for these three programs that is 96%, 94% and 86% of their allocation at the
sites a census alone would choose; a first form of the verb chose by it and
printed it as what the regions hold. The script shows the difference: it reads
1,795 files and splits them into lines, and the content of a file and a line cut
from it are Strings, which hold no pointer and are the collector's with a region
open (§3). Regions at the five functions that form chose held 13% of what the script
allocated, and the regions of `string.splitLines` copied out three quarters of
what they held.

For the compiler the verb chose eight of the nine functions the census of "What
it found" gave by hand. For the PDS driver it chose nine where the first form
chose 20: the budget, read from the heap of the plain build and not from the
process's peak, is 8.1 MiB where it was 10.8 MiB, and functions whose regions hold
a few bytes each because a site inside them takes their cells are dropped. The
nine run as fast as the 20 (2.20 against 2.26 CPU-s) with a lower peak (84 MiB
against 91 in the same rounds).

A placement costs nothing measurable with regions off, on all three. In the
compiler the nine functions and the five sites of its source (§7) together take
17.47 CPU-s, against 15.83 for the nine alone and 17.24 for the five alone: three
of the nine enclose three of the five, and each cell that leaves both is copied
twice. The rounds of those three overlap on a loaded box, so the order is a
reading and not a result.

The figures the verb prints are of the build with `*`, which allocates more than
the placed build because a site is a call the optimising passes do not take: the
PDS driver's nine sites held 432 MB in the verb's run and 408 MB in the build
with the placement, with the same 50,419 regions and the same bytes copied out.

A build that names every function a census of the PDS driver reported, 774 names,
draws no warning. The first form of the check warned of all 17 names of the
prelude, which it did not count among the program's modules.

## 13. What is not done

- **Default.** Nothing turns regions on. Turning them on for the compiler's verbs,
  as the generational mode's plan does after its soak, is a later decision.
- **Regions with the generational mode.** They remove the same cost. On `check`,
  regions alone are faster than the two together, and than the generational mode
  alone (§8); on the emitter the two together cost the same CPU as regions alone and
  less memory. Which the compiler should run by default, or both, is not settled.
- **The exit's copy** is 2.1 s of a 15.6 CPU-s `check` with regions on. A typed
  design could prove that a pass's result holds no cell of its region's temporaries
  and skip the copy; that is the case for types, and it is open.
- **macOS**, where the mode has not run, and **threads** other than the program's,
  which never open a region.
- **A profiled program that opens its regions itself.** `medaka regions` chooses
  the sites and `medaka build` places them (§12), and a region still opens only
  under `MEDAKA_REGIONS=1`. A program that turned them on for itself would run its
  placement on inputs the profile never saw. Four things it needs are not built:
  a bound at run time on what one region holds, past which its cells are the
  collector's, since the budget is a figure of the profiled runs; a rule for a
  site whose call reaches foreign code; a site that holds no frame when its
  function is entered again inside a call of itself, so that a loop through a
  function value, which the pass does not see and the profile sees only in the
  runs it was given (§12), costs nothing in the built program and can be
  profiled at any length; and a run on macOS.
- **The compiler on its own placement.** The compiler's five sites are written in
  its source (§7). The profile chooses nine functions for `check`, which are
  faster alone than with the five (§12). Building `./medaka` from a placement kept
  in the tree, with the five taken out of the source or left for the verbs the
  profile did not run, is not done.
- **Code that parks.** A region is the extent of a call on one thread. A handler
  that returns an `Async` value is over before its work runs, so a region around it
  holds nothing; the per-request region measured in §12 is around a synchronous
  handler. Regions for a task that parks are not designed.
- **A public surface.**
