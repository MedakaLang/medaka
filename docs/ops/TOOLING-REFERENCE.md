# TOOLING-REFERENCE.md — build cache, lint cache, editors, and the source layout

**Status:** REFERENCE — material that used to live in the repository README, kept
here so the README can stay a front door. The guide's
[tooling chapter](../guide/10-tooling-and-workflow.md) is the tutorial; this page
is the detail behind it.

## Building

`make medaka` needs clang and the Boehm GC. Linux development and CI use
`clang-21 lld-21 llvm-21 libgc-dev`, with `/usr/lib/llvm-21/bin` first on `PATH`,
`CC=/usr/lib/llvm-21/bin/clang`, and `MEDAKA_LLVM_BINDIR=/usr/lib/llvm-21/bin`.
Use [LLVM's package repository](https://apt.llvm.org/) when the distribution
does not provide version 21. macOS uses Apple Clang and `brew install bdw-gc`.
The build cache and rebuild stamps distinguish compiler and linker versions,
so switching toolchains rebuilds both emitter and CLI.
A warm tree rebuilds in one stage: an earlier `medaka`, kept under
`.medaka/builder/`, compiles the current source, and the result is also linked as
`./medaka_emitter`. `MEDAKA_TWO_STAGE=1 make medaka` rebuilds the emitter from
current source first and compiles `./medaka` with it, which is what CI and a
release do; an edit to the code generator or the runtime takes that path by
itself. The link inlines across modules only a few C runtime functions, so an
edit re-runs LLVM for the edited module's partitions alone;
`MEDAKA_LTO_IMPORT=full` restores lld's own import policy (a faster emitter by
about 4%, a slower rebuild). The builder keeps each module's typecheck result in
one store for the machine (`$MEDAKA_SCRATCH/medaka-module-store`) and reads it
back while the module's source and its imports' sources are unchanged, in any
worktree; `MEDAKA_MODULE_STORE=` (empty) turns that off, and deleting the
directory only costs the next builds their time. Outside CI the build also
lowers one LLVM module a source module, and lowers again only the modules that
read by name something an import tells otherwise, and its store serves a module
whenever what it observes of its imports is unchanged, whatever their sources
([design](../design/SEPARATE-COMPILATION-DESIGN.md)). `MEDAKA_BUILD_UNITS=0`
gives the whole-program build that CI links and a release ships, and
`MEDAKA_STORE_CUTOFF=0` the store keyed by sources. After an edit to function
bodies, to constants, or to signatures and import lists that no other module's
source names,
the builder lowers the edited modules from a check of what they import, against
the record its last emission left in the unit store, and says so in a `units:`
line; a module that read what an edited one tells otherwise is lowered with it
and named in that line. `MEDAKA_UNIT_PART=0` makes it check the whole program
again. An emission of the whole program over a store that holds a record of it
says why the record was not enough (`units: the whole program is emitted: ...`),
how many units have another key than at the last emission, and which modules
have another source or another interface digest; each emission also leaves
those lines, its seconds and its tree in `$MEDAKA_SCRATCH/medaka-build-notes`,
which is where to look for what real builds lower and why. Every build
ends with a line of its own there, behind the word `build:`: how many
stages it took and why, how stage A went, whether the cache gave it its binary,
and the seconds of each part. `python3 scripts/build_census.py` counts both
kinds of line by cause. A new worktree's binary comes from the build cache with the
record of the emission that made it (`.medaka/base-record`), so its first
build after an edit emits from a record too. A tree with
no builder takes one from the build cache when a build of `main`'s sources
stored it, and the record of that build's emission with it; failing that, the
builder of a worktree on its own line of work (`builder_kin` in
`test/lib/builder_share.sh`; `MEDAKA_BUILDER_KIN=0` switches that off); failing that
too, an edited tree takes the stored builder the box used last, which has another
code generator, and its build stands in one stage when that builder and the new
binary print the same stdlib package (`MEDAKA_BUILDER_LAST=0` switches that off).
How fast a one-stage build is depends on its builder, so a change
that makes the compiler build faster raises `BUILDER_GENERATION` in
`test/build_native_medaka.sh`: a tree's next build then replaces its builder,
from the cache or with one two-stage build. A cold tree
otherwise bootstraps the emitter from `compiler/seed/emitter.ll.gz` first, or
from a stored builder when the cache holds any. The checked-in seed carries no
LLVM target triple, so a cold build works on x86_64 or arm64 from the same
bytes. For a `medaka build` that uses the native emitter from outside the
checkout, `export MEDAKA_EMITTER=$(pwd)/medaka_emitter`. `make help` lists every
target.

## The runtime object cache

Every native build links a compiled copy of the C runtime
(`runtime/medaka_rt.c`). Because that object is identical for every program on
the machine, `medaka build` caches it by default rather than recompiling it each
time. The cache lives in `$MEDAKA_CACHE_DIR` if set, else
`$XDG_CACHE_HOME/medaka`, else `$HOME/.cache/medaka`, and holds one
`rt-<hash>.o` per distinct runtime build. The hash covers the `.c` source, the C
compiler and its version, and the exact compile flags, so a changed runtime or a
new compiler never reuses a stale object. It is safe to delete at any time. A
build ages out its own `rt-*.o` entries after 30 days and never removes anything
else from that directory.

- `MEDAKA_NO_OBJ_CACHE=1` disables the cache entirely (the runtime is compiled
  inline on every build).
- `MEDAKA_CACHE_DIR=<dir>` relocates it, for example to a per-job scratch
  directory in CI.
- An explicit `MEDAKA_RT_OBJ=<obj>` takes precedence over the cache.
- The object, and the archives of the runtime's other parts kept beside it, each
  have their SHA-256 in a `.sha256` file. One that does not match it, or has
  none, is compiled again.
- Every cache failure is fail-open: the build falls back to the inline compile.

A native build runs the C compiler `CC` names. With `CC` unset it runs the clang a
release package carries in `toolchain/bin` beside `medaka`, and in a checkout the
`clang` on `PATH`.

By default a native build links the program and the runtime through one ThinLTO
link, so the runtime's small helpers inline into the program. `MEDAKA_NO_LTO=1`
(any non-empty value) forces the plain, non-ThinLTO link instead, for a consumer
that needs a native runtime object, which `ld -r` can merge and ThinLTO bitcode
cannot (`test/diff_compiler_llvm_ffi_test.mdk` and the memcheck probe in
`pds/test/constant_time_signing.sh` are the two current consumers). A runtime
object produced by `--emit-rt-obj` follows the same switch, so `MEDAKA_RT_OBJ`
must be paired with the matching link mode: set `MEDAKA_NO_LTO` for both the
build that emits the object and the build that links it, or for neither.

That link keeps what it compiled in `thinlto/` under the same cache directory
(lld's `--thinlto-cache-dir`), so a program that is built a second time, by any
checkout, is linked from the kept objects and not compiled again: the binary is
the same bytes, and the build takes about half the CPU. lld keys an entry on
the module's bitcode, the symbols the link keeps of it and its own revision,
and prunes the directory itself (entries unused for 48 hours, and the oldest
past 1 GB). `MEDAKA_NO_OBJ_CACHE=1` turns it off with the runtime object cache.
It applies to an lld link only, so not on macOS.

A link that is not ThinLTO's (`MEDAKA_NO_LTO`, a profile without LTO, the probe
of `medaka test`) takes the lld that stands beside clang when one does, as the
ThinLTO link does: lld links the 190 objects of a compiler test's probe in a
quarter of GNU ld's CPU time. `MEDAKA_NO_LLD=1` (any non-empty value) keeps the
system's linker. macOS links with its own either way.

A binary `medaka build` makes carries the manifest of its `main` and, on Linux,
gives it to the kernel before `main` runs
([What the kernel holds](../advanced/effects-9-kernel-backstop.md#what-the-kernel-holds)).
`medaka build --no-confine` makes one that does not. `MEDAKA_CONFINE=off` in a
binary's environment runs it once without the kernel's part, and
`MEDAKA_CONFINE=require` makes it refuse to run where the kernel cannot hold
it. The compiler's own binaries and `medaka test` probes carry no manifest.

`medaka regions <file.mdk> [-- <argument>...]` chooses a program's region sites
([Run-time regions](../design/RUNTIME-REGIONS-DESIGN.md), §12). It builds the
program with every function counted, runs it several times with the
arguments given and an empty standard input, and writes the functions whose calls
allocate much and keep little to `<file>.regions.toml` beside the entry (`-o
<path>` for another place). It prints what the regions at those functions held
and copied out in the last of the runs. `--budget <bytes>` sets the most one
call of a function may allocate for the function to be chosen; the default is
an eighth of the most the program's heap held, and 1 MiB or more. A function
entered again inside a call of itself is never chosen, and the verb names the
ones it left out for that, as it names a function the program ended inside and
one whose module's name a placement cannot hold (a file name with a comma or a
`*`). The profile is of the one program: a program it
starts is not counted. The runs must end with status 0, and a placement holds
for runs that do the same work.

`medaka build` reads the placement beside the entry when there is one and
makes each function in it a region site. `--regions <file>` reads another
placement and `--no-regions` reads none; `MEDAKA_REGION_FUNCTIONS` in the
build's environment stands before the file beside the entry, and a flag before
both. A function the file names that the program no longer has draws the
warning `W-REGION-SITE-UNKNOWN`, and the build goes on without that site. A
placement changes no program's output. A region opens at a site only when the
binary runs under `MEDAKA_REGIONS=1`; without it the binary pays a call and a
test at each site. With it or without, a site holds its function's stack frame
until the call returns: a function that a loop enters again through a function
value or a method then holds a frame for each turn, and a long loop runs out
of stack. `medaka regions` places no function its runs saw entered again; a
placement written by hand, and a run unlike the profiled ones, have no such
guard.

`medaka test --native` compiles each test file into a throwaway probe binary,
which takes its own settings:

- `MEDAKA_TEST_CLANG_OPT=<level>` sets the probe's clang level. Probes default
  to `-O0` with no LTO, and `MEDAKA_CLANG_OPT` does not reach them. An explicit
  `-O0` is that same default. Any other level, such as `-O2`, links with the
  normal LTO detection. A no-LTO probe build ignores `MEDAKA_RT_OBJ`, because
  that object is ThinLTO bitcode. At `-O0` some tail-recursive shapes overflow
  the stack; `compiler/AGENTS.md` lists the ceilings.
- `MEDAKA_TEST_JOBS=<n>` caps how many `medaka test` runs
  `testAssertionCounts` (`stdlib/test_process.mdk`) starts at once, and the
  batch width of every fixture sweep in `test/compiler_cli_test_support.mdk`.
  It defaults to the number of processors available to the process (`nproc`,
  else `getconf`), or 4 when that cannot be read. `medaka test <dir>` divides it
  across the per-file children it runs at once. `test/run_gates.sh` gives a set
  value to each gate unchanged and divides the cores between the gates only
  when it is unset.
- `MEDAKA_TEST_GROUP_SIZE=<n>` is the most files one group probe holds; the
  default is 16. A `medaka test` run over several files compiles the files of
  one directory that hold only `test "…"` declarations (no doctest, no
  property) as members of one probe, so their shared imports are compiled
  once. Each file is still loaded, judged and reported by its own child, which
  uses the group's probe only when the group compiled exactly the source the
  child would. The members of a group start in one process, so a file whose
  tests do not all pass in the group's probe is built and run again on its
  own, and reports from that run. The files of one directory with nothing to
  run (no doctest, no property, no test) make a group of their own, of up to
  eight times as many files: nothing in it is run, and its build stands for
  the typecheck each of those files' children would do. A value under 2 turns
  grouping off. Grouping applies to the native engine alone and not under
  `--filter`.
- `MEDAKA_TEST_GROUP_NOTES=1` prints a note, with the build's report, for each
  group probe that did not build. Without it such a group is silent: its files
  build their own probes, as they do with grouping off.
- `MEDAKA_TEST_BUILDER=0` has every probe built whole by the tree's own
  emitter. Without it, in a development tree built from units (`make medaka`
  outside CI), the probe of a test of a compiler module is emitted by the
  tree's builder and linked from the units the build stored, so a run lowers
  and compiles the test's own modules alone
  ([design](../design/SEPARATE-COMPILATION-DESIGN.md), §7.3). Naming an emitter
  (`MEDAKA_EMITTER`), `MEDAKA_BUILD_UNITS` or `MEDAKA_NO_OBJ_CACHE` selects the
  whole build too, and so does a builder that fails on the probe, after a line
  on stderr.
- `MEDAKA_PERF=1` on a run over several files also prints the timing rows of
  each child that passed, after that child's output. A child whose group
  stands for its typecheck prints no `test-gate … elaborate` row.

## The run cache

`medaka run` on the VM engine keeps the bytecode it prepared for a program, and
the next run of the same program executes it without checking or lowering
anything. The cache lives in `run/` under the same directory as the runtime
object cache, as two small files per program. An entry is found by a hash of
everything the bytecode depends on:

- the `medaka` binary (the sources it was built from, and its file's path, size
  and modification time);
- the flags given to `run`, the entry file's path and the directories its
  imports are searched in;
- the text of every module the program loads, the standard library's included;
- the project settings the loader read for those modules, and
  `MEDAKA_VM_LINK`.

So an edit to the program, to a module it imports or to its `medaka.toml`, a
new flag or a rebuilt `medaka` prepares the program again. The program's own
arguments are not part of the key. Warnings the first run printed are printed
again by the runs that reuse its bytecode.

- `MEDAKA_NO_RUN_CACHE=1` disables it. `make` and `test/run_gates.sh` set this,
  so a test or gate always prepares the program it runs.
- `MEDAKA_CACHE_DIR=<dir>` relocates it, with the runtime object cache.
- A run with `--json`, with `MEDAKA_PERF`, `MEDAKA_STAGE_COUNTS` or
  `MEDAKA_VM_LINK_REPORT` set, with a target profile selected, of a program
  read from standard input, or one that reported a stale interface file neither
  reads nor writes an entry.
- The directory keeps at most 512 programs; past that the oldest half is
  removed. It is safe to delete at any time.
- Every cache failure is fail-open: the run prepares its program as it would
  with no cache. An entry whose bytecode, warnings or header changed on disk no
  longer matches the digest it was written with, and is prepared again.

## The check store

`medaka check <file.mdk>` keeps what it found of each module that checked
clean, and the next check, of that file or of any other program that holds the
module, does not check it again. The store lives in `check/` under the same
directory as the run cache: the files of each version of a module under
`checked/`, a module's declarations without their bodies under `heads/`, by
its text, and under `observed/` a hash of what its importers read. A version
is found by a hash of:

- the part of the `medaka` binary's sources that a check is made by: the
  checker, the front end, the loader and the store itself, and the code
  generator that compiles them, 266 of the 617 files of the compiler and
  the library, and no linter, formatter, test runner or language server. A
  compiler built again after an edit elsewhere reads what the one before it
  wrote; an edit to one of those files starts every module again;
- the module's own text;
- what the module can read of each module it imports: signatures, types,
  interfaces and instances, and the body of a definition that has no signature.
  The body of a signed function, a comment or a private helper is no part of
  it, so an edit there checks the edited module again and none of its
  importers;
- the prelude and the settings its project gives the checker.

The check still reads every source file, so it reports an unreadable one as it
did. A module it serves it does not parse: it loads the declarations kept for
that text, bodies left out. A module is parsed when it is checked again, when
a module it imports is, and when the store holds nothing that says the names
in its bodies were resolved against what its imports are now and under the
answer its project gives on internal primitives (`allow-internal`). Warnings a
module's first check printed are printed again by the checks served from the
store, at the path the module has in the program being checked.

- A module with type errors of its own is stored with them when no module it
  imports, however far, has an error: the checks served from the store print
  its errors again, and it is checked again when its text changes. A module
  that imports one with an error is never stored, and is checked again each
  time. Nor is a module with a syntax error or an unresolved name, which stop
  the check before any type is checked, or a module whose check leaves a type
  undetermined.
- `MEDAKA_NO_CHECK_STORE=1` turns it off, and so does `MEDAKA_NO_INTERFACE=1`.
  `make` and `test/run_gates.sh` set the first, so a test or gate that grades
  `check` always checks.
- A module edited since its last check is checked again, and whether the
  modules that import it are served is known only then. When enough modules
  import the edited ones, the check first starts a second `medaka check` of
  the edited modules alone, which leaves the store what it finds; the check
  then serves their importers without reading their sources again. The second
  process prints nothing, and is told what to check by
  `MEDAKA_CHECK_EDITED_FIRST`, which the check sets itself: a check that finds
  it set says so, gives no report of its file and exits 2.
- `MEDAKA_CHECK_STORE=<dir>` names another directory; `MEDAKA_CACHE_DIR=<dir>`
  relocates it with the other caches.
- `check --json`, a check under a target profile (`--target`, or `[target]` in
  `medaka.toml`) and a check of a program whose modules are all the standard
  library's neither read nor write it. Nor does a check with `MEDAKA_PERF` or
  `MEDAKA_STAGE_COUNTS` set, unless `MEDAKA_CHECK_STORE` names its store: a
  measurement is of a check. Timing `check` some other way (`perf`,
  `valgrind`)? Set `MEDAKA_NO_CHECK_STORE=1`. `check <dir>` and `check --changed`
  check each file in a process of its own, which does.
- `medaka test <file.mdk>` reads it too, when every test of the file runs in
  a compiled probe (no property, no interpreting engine, no target profile):
  it runs `medaka check` of the file as a child, and a clean check stands for
  the check the test run would make itself. Anything else the child reports,
  the test run checks and reports itself, in its own words. The probe is built
  from a program its emitter checks without the store.
- The directory keeps at most 16,384 module versions; past that the oldest
  half is removed. It is safe to delete at any time.
- A store that cannot be read or written leaves the check as it is with none.
- A compiler can say which part of its sources a check runs only while its
  sources are the ones it was built from, so any `medaka` command that finds
  them unchanged records a digest of that part in `.medaka/check-maker` at the
  repository root, and a check that starts after the next edit reads it there.
  A compiler with no record names itself by all its sources.

## The performed log

`MEDAKA_PERFORMED_LOG=<file>` makes a run append one line to `<file>` for each
call of an extern that has an effect row, so that a test can compare what a
program performed with the manifest `medaka manifest` prints for it. Both a
built binary and `medaka run` write it; the file is created when absent and
never truncated, and a file that cannot be opened ends the run with exit 1.

```
log 1
begin
call	readFile	=cfg/a.txt
call	readFile	=cfg/../secret.txt
refused
call	putStrLn
end
```

- `call`, the extern's name, then the text of each String argument its row
  names, in the row's order, each after `=`. Fields are tab-separated. A
  control byte or a backslash is written `\xHH`. A text longer than 4096 bytes
  is cut, and its field begins `+`.
- `refused` follows a call that was not made: a granted authority refused it,
  it was given a name holding a NUL, or it is a file call whose path the
  system failed to walk.
- `begin` and `end` bracket a program run by the VM or the tree evaluator. Under `medaka run` the
  lines outside them are the compiler's own calls.

A child process inherits the variable and appends to the same file. The gate
that reads the log is `compiler/tools/containment_gate_test.mdk`.

## The rules a program gives the kernel

`MEDAKA_CONFINE_RULES=1` makes a built binary, and a run under a policy, say
on standard error each file rule it gives the kernel before the program
starts: what the rule lets through, and the file or directory it is on.

```
medaka: rule: read list at /usr
medaka: rule: read at /srv/app/cfg/a.txt
medaka: rule: list write remove make at /srv/app/out
```

- The words are `read` (a file), `list` (a directory), `write` (a file that
  is there), `remove` and `make` (entries of a directory) and `start` (a
  program). A rule on a directory holds for everything under it.
- They are the rights the profile asks for. A kernel that does not know one
  of them drops it, so the line is the same on every kernel.
- The first lines are the system's own programs, libraries and devices,
  which every held program is given. The rule on a held run's temporary
  directory is not listed.
- The lines say what the profile asks for, and are said before the kernel
  takes it. Nothing is said where no profile is made (`MEDAKA_CONFINE=off`,
  a system that cannot hold the program). A program that is refused its
  profile after the rules are made, as the seventeenth inside sixteen is, has
  said them.

`test/exec_bound_test.mdk` reads these lines to pin which directory a
pattern is ruled on.

## The async stall report

The async scheduler runs on one thread, so a task that makes a blocking call (a
file read, `runCommand`, a blocking sleep) holds up every other task.
`MEDAKA_ASYNC_STALL_MS=N`, with `N` a positive integer, makes the runtime write
a line to standard error when more than `N` milliseconds pass between two waits
of the scheduler while a task is kept waiting on a descriptor (a socket, a
pipe):

```
medaka: async stall: <T> ms between two waits of the scheduler; the longest stretch, <S> ms, began at the extern `<name>`
```

`<S>` runs from one extern call to the next, so it includes any computation
after `<name>` returns. A gap in which no extern was called ends `of the
scheduler; no extern was performed in between`. Unset, empty, `0` or anything
else leaves the report off, which is the default.

The limit: a program none of whose tasks waits on a descriptor never calls
`ioWatch`, so nothing is reported for it. A wait that ends during the gap for a
reason of its own (its deadline passed, say) does not count as kept waiting.

## Projects and `medaka.toml`

`medaka new myproj` creates `myproj/` containing `medaka.toml`, `main.mdk`,
`.gitignore`, `README.md` and `AGENTS.md`, which has the commands and the points
that trip up someone new to the language. The manifest is minimal:

```toml
[package]
name = "myproj"
version = "0.1.0"
entry = "main.mdk"
```

Its presence marks the project root: `medaka run` and `medaka check` with no file
argument resolve `entry` from the `medaka.toml` in the cwd (walking up), and
`import` paths in any file under the project tree resolve relative to the root.

## Checking a change

```sh
medaka check --changed                      # what differs from HEAD, and what depends on it
medaka check --changed --since origin/main  # a branch's whole change
```

`--changed` checks the `.mdk` files under the working directory that differ from a
commit, `HEAD` unless `--since REV` names another, and those git does not track.
Each is checked with the files of its project that depend on it. A `medaka.toml`
that changed counts as a change to every file of its project. It exits 1 on an
error. [MCP.md](MCP.md) § "Checking a change" describes the answer.

In a repository with no commit yet, or on a new branch with none, the comparison is
with the empty tree, so every file git does not ignore is in the change, and the
answer's first line says so. A `--since` that names no commit is an error there too.

## Testing against a changed copy of the library

`MEDAKA_ROOT` names the directory that `./medaka` reads the library and the C runtime
from, and a changed copy is tested there. The copy holds `stdlib/` and `runtime/` and
nothing else: the compiler is the `medaka` you start, on every engine, and the one a
test starts through `test_process.medakaBin` unless `MEDAKA` names another.

From the top of a checkout that is built:

```sh
copy=$(mktemp -d)
cp -r stdlib runtime "$copy"

# The control: unchanged, every test passes.
MEDAKA_ROOT="$copy" ./medaka test --engines native,vm "$copy/stdlib/list_test.mdk"

# The change.
COPY="$copy" ./medaka run - <<'EOF'
import env as Env
import fs.{editFile}
import string.{replaceOnce}

main =
  resultOrPanic
    "edit"
    (editFile
      "\{Env.getOr "COPY" ""}/stdlib/list.mdk"
      (replaceOnce
        "partition p xs = partitionOnto p xs [] []"
        "partition p xs = partitionOnto p (reverse xs) [] []"))
EOF

# The same command again: one test fails, on each engine.
MEDAKA_ROOT="$copy" ./medaka test --engines native,vm "$copy/stdlib/list_test.mdk"

rm -r "$copy"
```

Run the control first. A test that fails there says nothing of the change, and a test
that still passes after the change does not notice it. Name the test file in the copy,
not the checkout's: a test reads its siblings from its own directory.

`--engines native` and `medaka build` read `stdlib/` and `runtime/`, `eval` and `vm`
read `stdlib/`, and `wasm` reads `test/wasm/run.js` as well. A root that lacks one of
them is refused before the first test, with the name of the missing file. The `runtime/`
has to have the native ABI of the compiler, which is checked too.

## Formatter, doc, and lint flags

```sh
medaka fmt path/to/file.mdk          # read-only: report unformatted files, exit 1 if any
medaka fmt --write path/to/file.mdk  # rewrite in place; names each file it rewrote
medaka fmt --check src/              # explicit form of the default
medaka fmt --stdout one_file.mdk     # print to stdout (single file only)
```

The formatter parses, re-prints, and verifies the output reparses to the same
AST. Line comments (`--`) and block comments (`{- … -}`, nesting) are preserved.

`medaka doc path/to/file.mdk` writes one `## name` section per public
declaration with the inferred type signature and any `--` doc comments directly
above it; inside a project the file argument may be omitted.

`medaka docs <topic>` prints Medaka's own documentation from the files installed
with the compiler: a library name (`list.sortOn`, `sortOn`), a module (`json`), a
guide page (`effects-and-io`), a diagnostic code (`P-FOR-WHILE`), or words, which it
searches for. Several matches are listed with the topic that selects each. No match
exits 1 with the closest topics. With no topic it lists the pages and the modules.

```sh
medaka lint path/to/file.mdk       # lint one file
medaka lint src/                   # lint a directory (recursive)
medaka lint                        # lint the whole medaka.toml project
medaka lint --fix file.mdk         # apply safe autofixes in place
medaka lint --deny=rule-name f.mdk # treat a rule's findings as errors (exit 1)
medaka lint --disable=r1,r2 src/   # turn rules off (or --only=r1,r2)
medaka lint --cache src/           # skip files whose content is unchanged
medaka lint --changed              # only the findings added since the last commit
medaka lint --changed --since main # only those added since another commit
```

The linter flags style issues the formatter deliberately will not change because
they alter a definition's shape: an immediate `match` on a bare parameter (to a
multi-clause definition), hand-written `Eq`/`Ord`/`Debug` (to `deriving`), and
re-implemented stdlib functions; a cross-file rule flags structurally duplicated
function bodies across modules. Rules are warnings by default (exit 0); `--deny`
promotes a rule to an error. Adding a rule is one function plus one registry
entry in `compiler/tools/lint_registry.mdk`.

`medaka lint` does not typecheck: a file with an unknown name or a type error can
have no finding. `medaka check` checks it.

A `medaka-lint.toml` says what the files under its directory are held to, so that
`medaka lint` gives everyone the same verdict, a commit hook and CI included:

```toml
internal = true                    # run the internal-scope rules
baseline = "lint/baseline.toml"     # as --baseline; `gated` rules may not fire
exempt = "lint/exempt.toml"         # as --exempt
outside = ["fixtures"]              # paths these settings do not reach; `dir/*` is the directories in dir
```

Every key may be left out, and the paths are relative to the file. The nearest one
at or above a file is the one that holds it.

`--cache` (opt-in) reuses the previous run's results for every file whose
content is unchanged. Results are keyed on a hash of the file's contents (never
its mtime) and of the compiler binary, so editing a rule or rebuilding the
compiler invalidates the cache. Cross-file rules still run in full on every
invocation. The cache lives in `.medaka/lint-cache/` next to `medaka.toml`, is
safe to delete, and `medaka new` gitignores it. `--cache` is a no-op alongside
`--fix` and `--json`.

## Editor setup

`medaka lsp` speaks LSP over stdio. It provides:

- diagnostics, for the open files and what they import; a file that git or another
  program changes on disk is read again when the editor reports it
- hover, signature help, inlay hints and semantic tokens
- completion, which `.` also asks for: the fields of a value, the exports of a module
- go to definition, references, highlights, document symbols, workspace symbols
- rename, over the project and with the unsaved text of open files; it is refused where
  `medaka_rename` refuses ([MCP.md](MCP.md))
- code actions: a fix that a diagnostic or a lint finding carries, an import for a
  missing name, and `source.fixAll.medaka`
- formatting of a file or of the declarations in a range, and folding ranges

### VS Code / Cursor

`editors/vscode-medaka/` provides syntax highlighting through a TextMate grammar
and connects to `medaka lsp` for diagnostics. From the repository root:

```sh
ln -s "$(pwd)/editors/vscode-medaka" ~/.vscode/extensions/medaka
ln -s "$(pwd)/editors/vscode-medaka" ~/.cursor/extensions/medaka   # Cursor
```

Restart the editor. To install as a VSIX instead, run `vsce package` inside
`editors/vscode-medaka` (after `npm install -g @vscode/vsce`) and `code
--install-extension` the result.

### Neovim (nvim-treesitter)

```lua
local parser_config = require("nvim-treesitter.parsers").get_parser_configs()
parser_config.medaka = {
  install_info = {
    url = vim.fn.expand("~/medaka/tree-sitter-medaka"),
    files = { "src/parser.c", "src/scanner.c" },
  },
  filetype = "medaka",
}
vim.filetype.add({ extension = { mdk = "medaka" } })
```

Copy the highlights query, then run `:TSInstall medaka` inside Neovim:

```sh
mkdir -p ~/.config/nvim/after/queries/medaka
cp tree-sitter-medaka/queries/highlights.scm \
   ~/.config/nvim/after/queries/medaka/highlights.scm
```

### Helix

Add to `~/.config/helix/languages.toml`:

```toml
[[language]]
name = "medaka"
scope = "source.medaka"
file-types = ["mdk"]
roots = []
comment-token = "--"
indent = { tab-width = 2, unit = "  " }

[language.grammar]
source = { path = "~/medaka/tree-sitter-medaka" }
```

```sh
mkdir -p ~/.config/helix/runtime/queries/medaka
cp tree-sitter-medaka/queries/highlights.scm \
   ~/.config/helix/runtime/queries/medaka/highlights.scm
```

### Zed

Create a language extension following the
[Zed extension docs](https://zed.dev/docs/extensions/languages), point
`grammar.repository` at `tree-sitter-medaka/`, and set `file_types = ["mdk"]`.

### Rebuilding the tree-sitter grammar

```sh
cd tree-sitter-medaka
npm install
npx tree-sitter generate   # regenerates src/parser.c
npx tree-sitter test       # run corpus tests
```

## Source layout

The pipeline stages, in order: lexer, parser, AST, desugar, resolver, type
checker (which runs exhaustiveness checking per `match`), then either the
tree-walking evaluator or Core IR lowering followed by an emitter (LLVM text IR
through `clang`, or WasmGC for the playground). `AGENTS.md` carries the
authoritative stage table.

```
compiler/
  frontend/   lexer, parser, ast, desugar, resolve, marker, exhaust
  types/      typecheck, annotate, repr, private_mangle
  ir/         core_ir, core_ir_lower, core_ir_sexp, dce
  backend/    llvm_emit, wasm_emit, trmc_analysis
  eval/       eval (tree-walking interpreter, dict-passing dispatch)
  driver/     loader, diagnostics, build_cmd, medaka_cli
  tools/      printer, fmt, lsp, doc, doctest, test_cmd, repl, new_cmd, check
  support/    compiler-private mini-stdlib
  entries/    per-stage probe entry points
  seed/       emitter.ll.gz, the IR seed for cold bootstrap
stdlib/       runtime.mdk (extern catalog), core.mdk (prelude), list, string, array, ...
runtime/      medaka_rt.c, the C runtime with Boehm GC
test/         run_gates.sh, diff_compiler_*.sh gates, *_fixtures/, *_goldens/
tree-sitter-medaka/   grammar.js, generated parser, highlight queries
editors/vscode-medaka/   VS Code / Cursor extension
```

The stdlib reference is generated: [docs/stdlib/index.md](../stdlib/index.md).
Conventions for adding primitives are in [stdlib/README.md](../../stdlib/README.md).
