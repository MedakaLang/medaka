## [B-STALENESS] Staleness guard mechanics

`checkSourceStaleness` emits the warning with `ePutStrLn`, and nothing else in the tree prints it
(`grep -rn 'may be stale; rebuild' compiler/` finds exactly one call site, inside that function).

The guard hashes the source tree only when a stat walk says it changed. `driver/source_stamp.mdk` records the fingerprint in `<root>/.medaka/source-stamp` (gitignored) beside a signature of every source file's path, size and modification time, and reuses it while the signature matches. A walk whose newest file was modified in the current second is not recorded, so an edit made in the same second as the hash is seen. Deleting the file only costs one hash. This took a dev-tree `medaka --version` from 30 ms to 10 ms.

`medaka run` on the VM has a second cache, the run cache (`docs/ops/TOOLING-REFERENCE.md` § "The run cache", `docs/design/INTERPRETER-DESIGN.md` §3.7): the bytecode a run prepared, under `run/` in the cache directory, keyed by the binary's identity and every loaded module's source digest. `make` and `test/run_gates.sh` export `MEDAKA_NO_RUN_CACHE=1`; a `./medaka run` typed by hand uses it. When a hand-run result looks impossible, repeat it with `MEDAKA_NO_RUN_CACHE=1` before debugging anything else.

The prelude interface `stdlib/core.mdki` is rewritten by `make medaka` (and by CI's `setup-medaka`); its key is the hashes of `runtime.mdk` and `core.mdk` plus the compiler identity (the binary's baked fingerprint), not `.medaka.srcstamp`; a stale file makes the check family fall back to the core pass (exit 1 under `MEDAKA_STRICT=1`), and `MEDAKA_NO_INTERFACE=1` disables the load. `test/stage_counts_test.mdk` asserts it is `fresh`.

The elaborated-prelude file `stdlib/core.mdke` is a second staleness surface with the same key: stale makes `run`/`build`/`test`/`check-policy`/`manifest`/`repl` elaborate core again, silently when missing and with one `prelude trees stale: …` stderr line per verb (exit 1 under `MEDAKA_STRICT=1`) otherwise; a fresh `core.mdke` beside a missing or stale `core.mdki` is the same stale line (component `interface …`), since the tree arm needs both files; the counters line is under the digest and is checked against the rows; the `medaka_emitter` child has no baked fingerprint, so it takes the compiler identity from `MEDAKA_PRELUDE_COMPILER`, set by the spawning `medaka`.

The declarations file `stdlib/core.mdkd` is a third staleness surface with the same key: a stale or missing one makes the prelude-loading verbs parse and desugar the runtime and core texts again, one `prelude decls stale: parsing stdlib/core.mdk (<component>)` stderr line per verb (exit 1 under `MEDAKA_STRICT`).

## [B-STDERR] Warning-on-stderr, both directions load-bearing

Measured on a deliberately stale `medaka run`: stdout carries the program's value alone, exit 0,
and `head -1` on stdout returns that value — never the warning. This cuts both ways: don't build a
freshness probe around stdout/exit code without `MEDAKA_STRICT=1`; do suspect staleness (not a
regression) when an empty-stderr gate goes red (#1421) or an MCP result grows `staleBinary`
(`buildSources` threaded into `runMcpServer` / `noticedResult`,
`compiler/tools/mcp.mdk`, a second graded channel for the same warning).

## [B-STRICT-TWO-ARM] PR #1645 incident

Staleness is computed against `<exeDir>/compiler`. A two-arm differential comparison shares one
compiler tree by construction, so the older arm's baked fingerprint can never match the source
sitting beside it — that's not a stale binary, it's the guard doing its job on a layout it wasn't
designed for. Measured 2026-08-15 on PR #1645: the first differential run reported total
divergence for exactly this reason before the cause was understood.

## [B-NO-EDIT-DURING-BUILD] Lost rebuild, 2026-08-14

A `.mdk` edit made after `make medaka` begins — even just a comment — produces a binary that
silently lacks the edit and whose baked stamp no longer matches the tree on disk, tripping the
staleness guard on every subsequent probe (or, without `MEDAKA_STRICT=1`, silently measuring the
stale arm). Measured 2026-08-14: one full rebuild lost to this.

## [B-BORROW-EMITTER] mtime vs provenance history

The build used to decide emitter staleness by **mtime**, which `cp` (a borrow) inverts — that
inversion is where the spurious "lagging seed" scares originated. The current mechanism checks a
separate `.medaka_emitter.srcstamp` provenance stamp beside the emitter binary; `cp` doesn't copy
it, so `build_native_medaka.sh` always reports "provenance unknown" for a borrowed emitter and
rebuilds it from current source anyway (`test/build_native_medaka.sh:212-221`, the "fresh
bootstrap, or copied in from another tree" branch covers both cases identically). A prior version
of this doc described borrowing as a "warm start" in one clause and then stated, in its very next
clause, the mechanism that defeats a warm start — a self-contradiction now corrected in the main
text.

## [B-NO-BORROW-ISOLATED] Two-agents-one-tripped, 2026-07-16

In the same 2026-07-16 session, one worktree-isolated subagent ran `cp <other-tree>/medaka_emitter
.` and tripped the auto-mode isolation classifier. The denial was stateful: it carried forward and
blocked every later `make` the agent attempted, including a clean cold-bootstrap entirely inside
its own worktree — and the agent's stated reasons for the successive denials even contradicted
each other ("you are in another agent's worktree" → "bare `make` risks the shared main checkout").
A second subagent in the same session borrowed the emitter the same way with no issue at all —
the failure is real but not reliably predictable, which is why the remedy is "never do it" rather
than "do it carefully."

Separately, the "~31s cost either way" figure in the main text used to read **~4s** until
2026-07-16 — an ~8× understatement that had propagated into new code verbatim before being
caught and re-derived.

## [B-CI-UBUNTU-ONLY] / [B-DUAL-PLATFORM] mitigation note

Since #2533, a macOS smoke (`.github/actions/macos-smoke`) runs nightly and on PRs touching
`runtime/`, the build driver, the bootstrap scripts or the release scripts — neither run is a
required check, and neither runs the gate suite. A macOS-only break outside those paths still
merges green and is caught the next night at the earliest; a manual macOS smoke test before
tagging a release remains the backstop (tracked as #549).

## [B-NO-BORROW-ISOLATED] — build-cost measurements (2026-09-08)

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

🚨 **[B-NO-BORROW-ISOLATED] In a worktree, never `cp` an emitter from another tree — just
`make -C <your-absolute-worktree-path> medaka`.** A fresh worktree has no `./medaka_emitter`
and that is FINE. Three cases, measured on this box (Debian 13, 12-core/32GB) on
2026-09-08, with both links on module-partitioned ThinLTO (#2725, #2752; see "PARALLEL
CODEGEN" in `test/build_native_medaka.sh`), each with `time sh test/build_native_medaka.sh`:
  - **cache-served fresh worktree** (no `./medaka`/`./medaka_emitter` present, cache live) —
    **1s**, the usual case: the build cache serves a binary another tree already built from
    this exact source, and only the FIRST worktree at a given source state pays a real build.
    Unaffected by the codegen path. ⚠️ That cache holds **32 entries** (`MEDAKA_BUILD_CACHE_MAX`,
    a deliberate policy sized for concurrent multi-session use, not the accidental 8 an earlier
    revision of this file described, #2781) — a session doing enough forced rebuilds can still
    evict its own emitter entry and pay a full seed bootstrap on the next "fresh worktree"
    (measured against the old cap, same session: **68s**), but a miss caused by eviction now
    reports distinguishably from a first-ever miss, so that cost is legible instead of a
    mystery 1s→90s jump.
  - **warm forced full rebuild**, `FORCE_EMITTER_REBUILD=1 MEDAKA_BUILD_CACHE_DIR=` with the
    emitter already present — **96s / 89s** on a cold `$MEDAKA_SCRATCH` ThinLTO cache, **43s**
    once that cache holds this exact source. Interleaved against the 8-partition default it
    replaced, same hour: 99s / 90s, which could not reach a warm figure at all before its
    cache keys stopped carrying the per-build `mktemp` path. Box load moves all of these
    30–40% run to run; compare arms interleaved, never across sessions.
  - **cold, cache forced off** (no `./medaka`/`./medaka_emitter` present, forcing the seed
    bootstrap) — **89s** with a warm ThinLTO cache. `test/bootstrap_from_seed.sh` still links
    the seed and `emitter2` with plain `clang -O2`, which is where that time goes.
  ⚠️ A one-module edit costs the floor (partitioning + the partition compiles) plus the edited
  partition and its importers. Measured, warm cache, one-line edits: `compiler/tools/lint.mdk`
  — **19s of stage-B link against a 14s no-edit floor, 7 of 117 ThinLTO cache entries
  rewritten**; `compiler/frontend/desugar.mdk` — 18 entries, and stage A legitimately rebuilds
  because it is in the emitter's closure. Anything per-build that reaches the LTO unit destroys
  this: the build-provenance stamps did until they moved to their own non-LTO translation unit,
  and cost every entry while they did. Keep them out.
So the worst case is a few minutes, not the stale "~31s" figure, which is off by an order of
magnitude. Cold exceeds warm-forced by the seed bootstrap, the only ordering physically
possible; a cold figure BELOW the warm-forced one means the cache or an existing emitter was
live during the measurement. Borrowing an emitter does not even save the rebuild
(only the seed step). Reading another tree can trip the isolation classifier into a denial
that blocks every later `make`. Rationale + the `[B-BORROW-EMITTER]` measurement: the
`sprint-orchestrator` skill.

## [B-ISOLATION-COMPOUND] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

🚨 **[B-ISOLATION-COMPOUND] `cp` is NOT the only trigger (#1148, OPEN, ~32 occurrences across 5
sprints).** In an isolated worktree the classifier also refuses ordinary compound shells that
never leave your tree — `cd X && …`, `;`-chains ending in `echo $?`, heredocs, a `for` loop,
`python3 - <<EOF`, a pipe feeding `git` its args, a redirect combined with `-C`. ⇒ **One plain
command per Bash call; multi-step work goes into a script file, with any mandatory redirect
([D-BUILD-PIPE]) INSIDE it** — "drop the redirect" is not available to you.
⚠️ **That is mitigation, not immunity: a bare, foreground, correct-cwd `make medaka` has been
denied too.** When it is, the tell is the program name, not the work — **`sh
test/build_native_medaka.sh` (the literal body of the `medaka:` target) succeeded first try in
the session where four `make medaka` forms were refused**, so reach for it before concluding
anything. EnterWorktree is a dead end (your cwd already IS the worktree). If the build is
denied every way, you are BLOCKED: stop and report. Do not degrade to source-only work — a
no-build agent's "no such site exists" is not a finding. The denial SOMETIMES carries forward
across a session and sometimes does not; it is not predictable and not testable.

## [B-RELPATH-DENY] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

🚨 **[B-RELPATH-DENY] `medaka fmt --write <relative/path>` / `medaka lint <relative/path>` can
be silently denied too (#1823)** — a DIFFERENT mechanism from `[B-ISOLATION-COMPOUND]` (#1148):
this fires on a single, plain, non-compound command, keyed on path *form* (relative vs.
absolute), and the denial message is generic, not the isolation-specific phrasing. The
identical command with an absolute path succeeds immediately. ⇒ Always pass absolute paths to
`fmt`/`lint`, per `[T-WORKTREE-PATHS]`'s general advice.

## [B-CI-UBUNTU-ONLY] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

⚠️ **[B-CI-UBUNTU-ONLY] Every REQUIRED check runs on `ubuntu-latest`; macOS gets a smoke, never
the gate suite** (#2533). The smoke (`.github/actions/macos-smoke`: cold seed bootstrap,
`check`/`run`/`build` on inline programs, dist smoke) runs NIGHTLY (`nightly.yml` `macos-smoke`,
red files a `known-red` issue) and on a PR only when it touches `runtime/`, the build driver,
the bootstrap scripts or the release scripts (`.github/workflows/macos.yml`'s `paths:`), not
required either way. ⇒ **A macOS-only break anywhere else ships green and surfaces the next
night.** Derive the non-Linux jobs, don't trust this list:
```sh
grep -rn "runs-on" .github/workflows/*.yml | grep -v ubuntu-latest   # the macOS jobs, nothing else
```
Still smoke-test by hand on macOS before tagging a release (#549).

Two platform facts: emitted LLVM IR carries **no target triple** (seed cold-bootstraps on x86 or
arm from the same bytes); the compiler's stack comes from a **256 MB GC-aware worker pthread**
in `runtime/medaka_rt.c`, not a link flag — fine under Linux's default 8MB `ulimit -s`.

## [B-ONE-STAGE] One stage by default, 2026-12-22

`medaka` runs as the emitter when started as `medaka_emitter` or under
`MEDAKA_EMITTER_MODE=1` (`compiler/tools/emitter_cmd.mdk`, `runtime/medaka_cli_gc.c`).
`test/build_native_medaka.sh` therefore keeps an earlier `./medaka` as the builder
(`.medaka/builder/medaka_emitter`, with the digests of `compiler/backend` and `compiler/ir`,
and of those and `runtime/`, that it was built from) and has it compile the CLI graph.
Stage A is not taken.

What it trades: `./medaka`'s machine code comes from the builder's code generator. Its
behaviour is the tree's source either way. The stdlib package linked into it is always
emitted by the tree's own compiler: a one-stage build links the last build's package
object (`.medaka/package/`), has the new binary emit the package again when the emitter's
sources or the stdlib moved, and links a second time only when that object differs.

The link's import policy (`MEDAKA_LTO_IMPORT`, default `hot`): lld imports no function
across partitions except seven `always_inline` functions of the C runtime, so a partition's
ThinLTO cache entry survives an edit to any other module. A hub edit's rebuild went from
247 to 130 CPU-seconds for a 4% slower emitter; the measurement is
`archive/perf/2026-12-23-link-import-policy.wsJy5Z/REPORT.md`.

Two things had to follow for a unit's object to depend on its own text alone
(`archive/perf/2026-12-24-link-invalidation.5pEtVt/REPORT.md`):

- lld keys a module's cache entry on the whole of each module it imports from. The seven
  functions therefore stand first in `runtime/medaka_rt.c`, with the ABI constant every
  program reads, and the build compiles that file as two modules (`-DMDK_HOT_ONLY`,
  `-DMDK_HOT_ELSEWHERE`). An edit to the rest of the runtime compiles the rest.
- lld imports a variable's definition whatever the import limit is. A unit's top-level
  cells and trap site tables are `weak` (`sharedLinkage`, `compiler/backend/llvm_emit.mdk`),
  which is the one thing that stops it. `MEDAKA_UNIT_IMPORTS=<file>` lists what each unit's
  object still reads; `test/selfcompile_unit_build.sh` requires the list to be empty.

When the code generator forces two stages (changed 2026-12-24): the package object and
the CLI image must come from one code generator, since they share the layout of what the
runtime reads from both. Until then any edit under `compiler/backend` or `compiler/ir`
took two stages. Now a builder whose code generator is not the tree's is still taken for
one stage, and the build checks what that assumes. The binary a one-stage build links is
the tree's emitter, passes and runtime included, and it emits the stdlib package; the
builder emits the package beside the link from the same sources. When the two texts
differ the build starts again with two stages (`codegen_unvouched` in the build script).
When they are the same, the package linked is the text both code generators print, so
image and package still come from one, and one stage stands.

The check is made in every build whose builder has other passes than the tree's, because
a stdlib edit may bring the first use of something the two lower differently. For a
builder that differs in `runtime/` alone it is made once: an emitter is a program on the
runtime (it prints a float literal with the runtime's `floatToString`), and the builds
after an equal comparison do not ask again. The comparison is with the builder's text
from the same sources, not with the package linked, which an earlier build made from
earlier sources (a merge of `main` that brought a runtime edit and a stdlib edit once
took one stage and then two, 183 s; it is 60 s).

What one stage leaves untried is the tree's code generator on the compiler's own source:
an edit that changes how the compiler's code is compiled and not how the stdlib's is
leaves `./medaka`'s machine code the builder's. `MEDAKA_TWO_STAGE=1` asks for the tree's
own, CI always takes it, and the fixpoint gates compile the compiler with the tree's
emitter whatever built `./medaka`. A one-stage binary that a builder with other passes
printed is not stored in the shared build cache.

The builder's generation (2026-12-24): once a builder with other passes was kept for one
stage, nothing replaced a tree's builder, and a one-stage build is as fast as its builder
is, because the unit store's keys, the program record and the module store are the
builder's code. A tree therefore built with the emitter logic of whatever commit last
took two stages there. `BUILDER_GENERATION` in the build script is raised by a change
that makes a compiler build faster; a kept builder with an earlier generation in
`.medaka/builder/generation` is replaced by the next build that may leave one (a later
one stays, so switching back to an older branch costs nothing): it takes
the box's stored builder of this generation, or goes two stages with the old builder
doing stage A. The generation is in the stored builder's key. Each new builder starts its stores empty, so raise it for a
measured win only.

Stage A of a two-stage build outside CI is the builder's work too
(`stage_a_by_builder`): it compiles the tree's CLI a unit at a time and that binary is
`./medaka_emitter` for stage B. After an edit to `compiler/backend` that is the edited unit
where the emitter compiling itself printed and partitioned its whole graph (a backend edit
152 and 161 s that way, 112 and 115 s this way). `MEDAKA_STAGE_A_UNITS=0`,
`FORCE_EMITTER_REBUILD=1` and CI give the other way, and so does a tree the builder
cannot compile.

The builder changes only when a two-stage build outside CI finishes. That is deliberate:
what the builder keeps between runs is keyed on its identity.

When the box has no builder for a tree's code generator (2026-12-25): the tree takes
the builder of a worktree on its own line of work, with that tree's kept package and the
record of its last emission (`builder_from_kin`; the rule is `builder_kin` in
`test/lib/builder_share.sh`). The box's builder is of `main`'s sources because any tree
may take it. A worktree's builder is of its own earlier state, edits included, so it is
handed on only where taking it leaves the taker where the giver already is: the two
HEADs are one commit or one is an ancestor of the other, and the older of them is in no
main's history (both trees are on one branch that has not merged; a leftover worktree of
a merged branch is in every later tree's history and does not count), or the builder is
stamped `main` in `.medaka/builder/sources`, a stamp that holds the builder's digest. It must also have the taker's code
generator, so that the build is one stage with nothing to compare. A new worktree of a
branch with its own code generator built in 84 s after one edit and builds in 14 to 20
(`archive/perf/2026-12-25-builder-from-kin.pBaEme/REPORT.md`). This is the script's
doing, under that rule and with the stamps read before and after the copy; a builder or
an emitter copied by hand is still [B-NO-BORROW-ISOLATED].

A tree with no builder for its code generator takes one from the box's build cache
(`builder-<code generator>-…` under `$MEDAKA_SCRATCH/medaka-build-cache`): a `medaka`,
the stdlib package it was linked with and that package's key, stored by a two-stage build
of a tree whose `compiler/`, `stdlib/` and `runtime/` are those of a first-parent commit
of `origin/main` (`test/lib/builder_share.sh`). No other tree stores one, because the
stored front end compiles trees it was not built from. The taken builder may be a few
commits older than the tree: what it refuses in an edited tree is reported as that
tree's error, with `MEDAKA_TWO_STAGE=1` named as the way past it, and what it refuses in
a tree whose sources are main's sends the build to two stages. A cold start outside CI
takes the newest stored builder, of any code generator, as its first emitter in place of
the seed's; stage A rebuilds the emitter from the tree's source, and falls back to the
seed when that emitter is too old for it. An emitter the seed bootstrap made is the
tree's own emitter already, so it compiles `./medaka` and stage A is not taken
(`FORCE_EMITTER_REBUILD=1` takes it).

When neither the box nor a worktree has a builder of the tree's code generator
(2026-12-25): an edited tree with no builder takes the stored builder the box used last
(`builder_take_last` in the build script; the choice is `builder_stored_other` in
`test/lib/builder_share.sh`; `MEDAKA_BUILDER_LAST=0` switches it off). Its code generator
is another, so the build treats it as it treats a builder kept from before the tree's
code generator moved: one stage, the comparison of the stdlib package, and two stages
when the texts differ. A key the tree keeps for its
package is dropped when such a builder arrives, because that key was never compared
with it. Until a one-stage build by it has stood (`.medaka/builder/untried` is there
meanwhile), what it refuses, and a link that fails on what it printed, also start the
build again with two stages: a tree that renames a runtime function the compiler's own
program calls is one whose link fails. A tree whose sources are main's does not take it: its two stages store the
builder, the record and the `./medaka` every later tree takes. This helps a new tree
that edits the code generator without changing the IR of the stdlib (94 and 99 s became
23 and 29). It does not help in the window after main's code generator moves: a builder
of an earlier main is a whole earlier compiler, and the merges between change the
package text whether or not the code generators agree
(`archive/perf/2026-12-25-builder-last-used.wTRu8E/REPORT.md`).

The ThinLTO link names the C runtime through a symbolic link in the partition directory.
Bitcode carries the name its source was given, and a partition that imports from the
runtime is keyed in lld's cache by the runtime's bytes, so under an absolute path no two
worktrees shared a cache entry.
Measurements of all three: `archive/perf/2026-12-23-new-worktree-builds.mlt9AS/REPORT.md`.

What it keeps is the module store (`compiler/driver/module_store.mdk`): each module's
typecheck result, served on the next run when the module's source and the sources of
everything it imports, directly or not, are unchanged. The default is one directory for
the box, `$MEDAKA_SCRATCH/medaka-module-store`. `MEDAKA_MODULE_STORE=<absolute dir>`
moves it, an empty value turns it off, and deleting the directory only costs the next
builds their time. Entries are addressed by their key and not by a source path, so every
tree with one builder is served what any of them checked, and two versions of a module
each keep their entry. Nothing in the compiler deletes an entry: the build script
removes, once a day, the files no build has read for more than two days. The key does
not say which project a module belongs to, which is sound only because the builder's
emit is the store's one writer and compiles one project. Only the builder emit of a
one-stage build uses it by default. With the box's store holding its commit, a new
worktree's first build after one edit took 1:00 and 69 CPU-seconds
(`archive/perf/2026-12-23-box-module-store.LJWrTw/REPORT.md`). The first emit over an empty store (a new
worktree, or the build after a two-stage build replaced the builder) costs about 20% more
CPU than an emit without a store; a rebuild after a leaf or typechecker edit then costs 14
to 28 CPU-seconds less, and one after an edit to a module nearly everything imports gains
little, since every importer is checked again.
Measurements: `archive/perf/2026-12-23-module-store.O1looO/REPORT.md`.

Measured the day it landed (4 codegen jobs, shared box at load 8-10): a leaf edit
4:47 / 699 CPU-s on `main` to 1:22 / 101 CPU-s; a type error reported in 6 to 30 s where
the old path fell through to a seed bootstrap. Report: `archive/perf/` under
`2026-12-22-build-speed`.

## [B-UNITS] Units by default outside CI, 2026-12-24

`test/build_native_medaka.sh` builds the CLI a unit a source module and turns the module
store's cutoff on unless it runs in CI or `MEDAKA_BUILD_UNITS=0` is set
(`docs/design/SEPARATE-COMPILATION-DESIGN.md` §6 has the reasoning). Measured on
`6b78930e0e04`, `make medaka` after a one-string edit to `types/tc_unify.mdk`: 21 to 23 s
against 52 to 53 s whole-program; after a comment in `support/util.mdk`: 19 to 20 s against
55 to 56 s; every cache empty: 184 s against 208 s
(`archive/perf/2026-12-24-units-by-default.sjsdVF/REPORT.md`).

What to know when something looks off:

- The box's `./medaka` and CI's are two links of one source. A defect that shows only on
  the box may be the unit path: rebuild with `MEDAKA_BUILD_UNITS=0` and compare before
  suspecting the change. `sh test/selfcompile_unit_build.sh` (nightly, about five minutes
  here) builds the CLI from units into a scratch path and compares the IR it prints for
  the compiler with the emitter's.
- The first build after a two-stage build lowers every unit, since a unit's key holds the
  compiler that lowered it. The build lowers in two processes, which peak near 6 GB
  together; `MEDAKA_UNIT_JOBS=4` is 16 s faster there and peaks near 10 GB.
- After an edit to bodies alone the builder does not run its front end over the program: it
  lowers the edited modules against the record of its last emission
  (`docs/design/SEPARATE-COMPILATION-DESIGN.md` §7) and prints a `units:` line, 3 to 4 s
  where the whole emission takes 12 to 14. `MEDAKA_UNIT_PART=0 make medaka` is the build
  without that; a binary that differs between the two is a defect in the record path
  (`archive/perf/2026-12-24-emit-from-record.yAQYjq/REPORT.md` has the comparison script).
- A unit hands on nothing of a function its module does not export, unless a body it
  hands on, a forward or an interface default mentions the function
  (`docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.4). So a new private function lowers one
  unit (15 to 19 s where it took 32 to 62; `archive/perf/2026-12-24-private-names.DNDYji/REPORT.md`).
  A unit refused with "unbound variable" or an undefined reference for a name of another
  module is this rule gone wrong: `MEDAKA_UNIT_HIDE=0 make medaka` builds without it.
- The unit store is one directory for the box (`$MEDAKA_SCRATCH/medaka-unit-store`), swept
  of what no build read for two days. Deleting it costs the next build its time only.
- A build that names another entry (`MEDAKA_LINK_ENTRY`, the oracles) is one module as
  before, emitted by the tree's own emitter, which reads no store.

