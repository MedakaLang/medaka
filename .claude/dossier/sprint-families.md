# Sprint families — rules that only apply to one kind of sprint

A rule that cannot be stated without naming the sprint's kind of work lives here, not in the
general sprint skills, so a sprint of another kind never pays for it. `sprint-plan` step 3 routes
a planner here when the sprint is one of these families. A retro adds a section or a line here
when its proposal fails the generality test (`.claude/agents/sprint-retro.md`, routing question
2). A family with its own series runbook keeps its rules in that runbook instead.

## Visibility or move migration

**The census is a name list**, not a per-row class narrative: it misses field reads, aliases and
names a sibling borrows through its subject's imports. Slices classify by un-exporting, running
the strict directory test, and reverting what breaks. When the first slice defers a row class for
a structural obstacle, the orchestrator strikes that class from the remaining packets and sends it
to Val, rather than letting each slice re-probe it. (R35 migration: 1 of 48 M3 rows landed over
four slices.)

## A §7 exit criterion that demands dead-code deletion

"Delete X, with a fixture that can fail" can be unfalsifiable as written: if the dead path is
already unreachable everywhere the tree can drive it, no fixture can go red before the fix, and
no fixture can prove the deletion safe. **Pre-license a second discharge form in the criterion
itself**: an N-way build differential (the code path forced live / forced dead / as-is, compared)
showing the path is unreachable by construction is an equally valid close, stated as such up
front. (`predicate-slots` paid 3 full rebuilds and 298 assertions to show the literal form was
unmeetable, then stopped mid-sprint for Val to accept the only evidence that existed.)

## A lint-rule drain

**Size the drain from the rule's own scanner**, run over every root the rule will lint, not from a
planning grep: three rules undercounted 2-3x (rule 160 vs ~71, backtick 1067 vs ~691, doctest 63
vs ~34). The packet's refusal ceiling is a re-plan trigger, not a failure.

**A drain fixes the dead name or restates the sentence.** Deleting the backticks is not a repair
(~425 such edits were redone); the packet says so.

**Byte-pinned files are not drainable.** Every drain packet lists them: the
`pds/test/constant_time_*.sh` manifests and the `source_pins` in `docs/findings/*/summary.json`
pin source bytes; the list is `test/pinned_paths.txt` (derived, drift-gated). A drain that
commits with `--no-verify` also skips hook check 6, so run it by hand. (lint-rules-6-comments: four
pinned files edited, `constant_time_signing` and `constant_time_public_key` red.)

## Core pass / IR-node migration

**Dump the lowered form before cutting packets.** For every literal, guard and extern the passes
will match on, dump what lowering actually produces on the cut binary, and list which lanes
(typed, untyped, prelude-free wasm) reach the pass. Three premises were wrong in
`core-pass-inline`: lowered `True` is a constructor `CVar`, not a literal; `otherwise` is a global
the arms still needed; and the untyped LLVM lane lost inlining. Each cost a packet or a contract
amendment.

**A pass that substitutes or moves expressions across binders gets a rebinding matrix in its
packet**: a pending atom whose name a later tuple-`let` rebinds, a read of a pending name that the
pattern rebinds, and the keep path, each with an engine fixture checked on eval, native and wasm.
Emit-identity over the self graph proves nothing about shapes the compiler's own source lacks.
(`core-known-constructor`: the R1 block walk applied pending atoms before a tuple-`let`'s names
were bound, so native and wasm printed 10112 for 100112; only the end review caught it.)

**A perf-pin packet's numeric bar is derived from the failing run's own number**, not only main
versus sprint. (`core-pass-pipeline`: a "within 0.05 of main" bar compared 3.66 with 3.68 while the
queue read 3.69 against a ceiling of 3.68, so the worker refused correctly and bought nothing.)

**Count with the pass's own output, and state the motive as a built program.** A survey that gives
admission counts takes them from the pass's dump, never from a separate walker. (`known-calls-are-core-facts`:
the survey's walker skipped the first argument of every node, so its 632 admitted locals became 660 when the pass
ran.) A contract that justifies a pass by a trap must name a program that traps on the cut binary: its "null
dictionary" motive had none, and the sprint's value was Wasm parity. This is the existing `sprint-plan`
relayed-premise rule applied to a survey, not a new rule.

**A pass that adds a node or a data cell moves positional pins and import closures; the marking
slice owns them.** (`core-static-data`: static data cells minted through `emitConstDictCell`
shifted the positional `dictcell..N` pins in `test/dict_fixtures` (the grader reports only the
first failing row per fixture, so the fix round found two more rows than the first red showed),
and the new module entered three `test/arch_goldens` closure files. Both were left to the end
review.) Name `diff_compiler_dict_semantics_ir` and `arch_boundaries` in the marking slice's packet
and bless the closure goldens there (`ARCH_PINS_WRITE=1`, trailers `Arch-Growth-Override` and
`Arch-Pin-Raise`, one per added line of a closure golden; the tool should print them: #5247). Archive scripts under `archive/perf/` are listed in `test/CI-COVERAGE-TOOLS.txt`
in the commit that adds them.

**A slice that widens an inliner's size or shape budget runs the backend-shape gates in its own
checks:** `diff_compiler_tmc_parity`, `diff_compiler_engines_part1`, `diff_compiler_llvm_typed_ir`
and `wasm_edge_corpus`. The last runs nightly only, so no pull request or merge-queue run reports
it. (`core-known-monad`: counting `CLam`/`CDecision`/`CList` in `coreSize`
exposed a latent wasm tail-call limit at base, an entry at a non-root group member; no slice ran
those gates, so a CI run over every gate found it.)

**An IR-pinning fixture must survive the inliner, and its golden is blessed only after reading that
the subject is still in it.** (`core-known-monad`: `dict_clamp` and `disp_arg_prim_compare` were
blessed with the call or dictionary capture they exist to pin already erased, and needed a rewrite.)

**A pass that rewrites occurrences before both emitters changes what `compiler/backend/*_test.mdk`
pins:** the packet runs `medaka test compiler/backend` (not only `compiler/ir`) and greps the old
shape across `*_test.mdk`. (`stdlib-owed-rulings`: `extern_lower`'s partial-builtin saturation
moved `bc_emit_test.mdk:891` and `extern_requirements_test.mdk:105`; the second stayed masked behind
the first for one pipeline cycle, MedakaLang/medaka#5528.)

## Runtime-edit and pinned-hash sprints

Family: a sprint that edits `runtime/medaka_rt.c` (allocator, GC, stdio). First sighting:
`alloc-size-and-kind` (#5074, PR #5078, 2026-11-10).

- **Every resync conflicts on the probes' pinned hashes.** Another sprint's re-pin of
  `scripts/mcp_bench/prototypes/stdio_lease_probe.py` (`SOURCE_HASHES`) and
  `docs/findings/mcp-runtime-stdio-lease/summary.json` collides with a sprint that moved the runtime. Resolve
  by taking the sprint side for the probe, then recompute `record_sha256` over the merged
  `{source_pins, patches}`, rebuild `medaka`, and run the lease replay's `verify_lease` directly (the
  `process_authority` parent-fd guard fails as root). Say so in the PR body. Pins left in the
  `stdio_descriptor` / `stdio_authority` probes and `verify_lease`'s `stdlib/core.mdk` pin are tracked in #5092.
- **A runtime slice raises `diff_compiler_emitted_code_floor`.** The runtime is statically linked, so new allocator
  code grows the `bintrees` binary (21,504 -> 24,248 bytes here). Run that gate in the slice; if it reds, measure
  the merge-base binary, attribute the delta to named symbols, and raise the ceiling with the reason in the gate header.
- **An allocator or GC gate that claims a bug class names a mutant for it at a cadence that can see it.**
  `MDK_GC_STRESS=1` collects only just before a refill, so every lazy sweep follows a fresh mark and cannot see
  free-list retention; the rows that carry the claim run at N > 1, and a mutant (`mut_ptrfree_skip_top` style)
  must go red on them. A mutant that goes red on one row is thin evidence for the whole gate.
- **A new gate's cost row costs three CI cycles** (guess shard, `make gen-ci`, unnarrowed dispatch, ingest with
  `--allow-missing-job-wall`, `medaka gate balance && make gen-ci`) until #5093 gives it a first-class path.
  Start that dispatch as soon as the gate's rows are final, not at the end of the fix round.
- **A gate slice whose mutant no available knob can redden is a refusal by design.** The plan states the knob it
  needs and files it first. `alloc-inline-hit-path` (2026-11-10) cut S-incr-guard-row, and `MDK_GC_STRESS` (a full
  stop-the-world `GC_gcollect`) cannot interleave a mutator between mark and the push-other-roots scan, so
  `mut_no_incr_guard` stayed green on every row (#5091).
- **A codegen-changing `cpatch` arm needs a stage-C emitter, and `base` is not comparable on `check`.** `arms.py`
  leaves `<work>/<arm>/medaka_emitter` as the stage-A copy emitted by the live emitter, so `emit` and the emitter half
  of `build` measure an unpatched emitter until it is rebuilt by hand. `base` is unstamped (stale prelude every
  run, single-module link, no 128 MiB heap object): use `cmt_emit` as the `check` reference.
- **A native owner API that signals, kills or reaps is tested against kernel state, not cached state.** The packet
  lists "the owner's state already changed behind its back" (reaped by a foreign waiter, ECHILD, EPERM, a leader that
  moved out of its group) as numbered acceptance lines, each with a mutant. Sighting: `mcp-runtime-06-owned-group`
  (#5226, PR #5240, 2026-11-11): `mdk_process_signal` trusted `state == RUNNING` and sent `kill(-pgid)` to a reused
  pid's group (review F1, S0), while every mutant of the slice was green.
- **A fix packet that edits a function a sed-based mutant anchors on re-runs the mutant row and names the anchor.**
  Same sprint: the `runtime_c_abi` mutant deleted the old 7-argument forward, which the catalog no longer used, so
  it stopped testing the live path and the merge tier would have reddened (review F2). A later fix moved the
  `kill_leader` line a row anchored on, which failed with "did not apply".
- **A resync in this family repins the stdio-lease record twice if a runtime edit follows it.** Repin last, after the
  final `runtime/` or `stdlib/core.mdk` edit (#5274 tracks a one-command tool).

## Scope and registry keying (prelude identity)

Family: a sprint that changes which declaration a bare name means, or which constraint row an import
carries, in `compiler/types/`. First sighting: `tc-s0-1-the-prelude-is-a-module` (#5212, PR #5217, 2026-11-11).

- **The prelude has two identities.** `core` in the definer and export tables, `""` in the fn-side qual
  constraint tables and in `selfDeclArities` (#5224). A census or packet that locates a row by key probes both
  keys: the census looked for `("core", f)`, the rows were under `("", f)`, and the first definer slice was
  refused. A new reader of a qual table forms its key through `qualKey` (in `tc_env.mdk`); it never compares a held module
  id with a row's module directly.
- **A packet in this family states its premise per engine** (`check`, `run`, `run --engine vm`, `build`, wasm),
  each with a measured verdict. `run` resolves bare names in the eval engine and builds its module frames from
  impl-method names, outside `compiler/types`, so a typechecker fix does not move it (the first scope-class
  slice was refused for that). The shadow gate grades check, run and build only (#5223); vm and wasm are probed
  by hand until it gains the columns.

## Accepted-means-runnable (a rule over clause-bearing binders)

Family: a sprint that adds a static rule or a representation over declarations that carry clauses (arity,
contiguity, defaults, variant update). First sighting: `tc-s0-2-accepted-means-runnable` (#5213, PR #5246, 2026-11-12).

- **The packet enumerates the declaration constructors that carry clauses by reading them from `ast.mdk`**
  (`DFunDef`, `DLetGroup`, `DImpl`, interface defaults, `let`/`where` groups), one acceptance line and one probe
  each. "Four binder forms" let top-level `let rec` (`DLetGroup`) through: the rule was green on four forms and
  the native binary printed a heap address on the fifth (end review F1, S0).
- **An "all engines agree" claim lists, per parameter-pattern form (constructor, guard, or-pattern, literal), the
  fixture that covers it.** The multi-clause default fixtures covered a match-arm guard and plain constructors, and
  an or-pattern parameter trapped on every compiled engine (F2, S1).
- **The report names the tests that encode the old behaviour** (`rg` the old expected string or exit status across
  `*_test.mdk`): `bc_vm_test` expected the VM's old private trap and nobody ran it; the unnarrowed CI found it.

## A per-module cost (count-linear) sprint

Family: a sprint that removes work repeated per module (rebuilt tables, whole-pool scans) and is judged by whole-process instructions at two module counts. First sighting: `check-cost-follows-the-module` (#5252, PR #5279, 2026-11-12).

- **A packet for a transform on a repeated cost names a measured count first**: calls per module at two module counts, from the census, for the exact function the transform touches. A census "excess" column is not a count term. S-acc-tables-a assumed the prelude was the repeated part of `buildEnvMM` (+777M "excess") and the real cause was each module's own import fan-in, so the transform cut 9.4M against a ~390M floor, and S-acc-tables-c assumed the front rows were small and cut 48.8% against a required 50%. Both were refusals with measurements, so the ship rule worked and the waste was the packet.
- **Judge the ship floor on whole-process totals from one in-tree binary**, never a row delta whose base came from a copied binary. S-once-per-prelude's row delta (214M) read "cleared by a hair" while the sprint's own whole-process totals said -1,175M; the review caught it by arithmetic (REVIEW F2).
- **Run `test/typecheck_compiler_source.sh` last**, after the final import edit. A slice that is clean when it runs it can still add the line that grows `typecheck.mdk` (S-acc-rule F1, red at the unnarrowed run).
- **The cost record is delivered as text and filed by a session that can write it.** A subagent, an orchestrator that is itself a subagent included, is refused a file named `REPORT.md` (`import-cost-served-modules` NOTES 41; `perf-record.md` was accepted). The contract names no `archive/perf/` path (the guide allocates a dated, `mktemp`-suffixed directory); the orchestrator leaves the record's text plus evidence under the sprint's `closures/perf-report/` and never asks another agent to write the file for it. The dispatching session files it per `archive/perf/README.md` as a docs-only change once the user has agreed (an agent's refused write is not passed to another session without the user).

## A binding over a C library (a stateful foreign handle)

Family: a sprint that wraps a C library through the FFI and keeps a handle or pointer across calls. First sighting: `sqlite-ffi-core` (sprint branch `sprint/sqlite-ffi-core`, 2026-11-24); a family note needs one.

- **A re-read of code that reads handle state before the first step** (column count and names, a cached schema, an errno-like value) **includes a row where ANOTHER connection or process changes that state between prepare and step.** REREAD-DB read the site and rated it S3; the end review ran an `ALTER TABLE` from a second connection and found wrong values at exit 0.
- **A by-name read that returns another column's value at exit 0 is S0 whatever the size of the window.** The same site was rated S3 ("microseconds") by one reader and S0 by the next; the rating follows the answer, not the odds.
- **A probe for a path-taking open lists the trailing-component cases (`x/`, `x/.`, `x/..`, `.`, `..`) beside the literal ones**, graded on "no file or directory created". Dotted literals do not type-check against an effect row (#5333); build them as `root ++ suffix`, which the effect checker admits.
- **A runner builds its probe in the project and runs it natively and under valgrind.** Factor the probe helpers into one shared module before the second probe is written; the duplicate-body hook only sees copies staged together (#5335).

## Name-identity / generated-names sprints (the NM series)

Family: a sprint that changes how a name is spelled, minted or resolved (`$`-spelled generated names, sentinels, module ids). First sighting: `names-nm1-generated-names` (sprint branch `sprint/names-nm1-generated-names`, 2026-11-24); a family note needs one.

- **A contract claim that a name's behaviour is fixed or unaffected cites a probe per route the name reaches**: a scalar and a non-scalar operand (`/=` at Int and at a list), a parameter spelled like the name, the prelude-free emitter drivers (`wasm_emit_main`, `llvm_emit_main` bind no `otherwise`), and every engine (check, run, vm, build, wasm). Three of five refusals in names-nm1 came from one narrow probe.
- **The contract lists the consumers of a printed spelling in §5**, native_props re-lexing printer text among them: the printer's lexability fix was a missed consumer in names-nm1.
- **A slice that touches a file consumed raw runs the gates `medaka gate explain` names for it**, not a search by reading. Four readers of `stdlib/runtime.mdk` without `desugar` were missed by a read-through and found by the merge train (names-nm1 FIX-5).
- **A census for a change in a verb's shared path drives every file class the verb handles** (doctest-bearing, prop-only, test-only, no examples) **and prints driven/total per class**; a class at 0 driven is listed as uncovered in the report. names-nm7's census drove doctest files only, and 557 prop-only and test-only files were never driven: the end review found a regression in the native prop probe of a prelude-shaped file there (comparator: #5428; the class split is the census script's input, not a tool gap).
- **A contract claim that a rule placed in a shared resolver or drive is inherited by every door cites a probe per door**, executing doors (`run`, `vm`, `build`, snapshot `evalOf`) included. names-nm7's "every `resolveFile` door inherits the prelude-target rule" was false for those four, so S-prelude-target-once was refused with nothing landed (the same shape as the nm1 bullet above). The same holds for a verdict MOVED to one stage: name the doors that skip that stage (`medaka test --engines eval` skips typechecking, MedakaLang/medaka#5592) and probe the shape on them with the change applied (names-nm14: three sightings; stopgap until MedakaLang/medaka#5526 closes, then delete this sentence).
- **A slice that changes the KIND a scope answers for a spelling (names-nm11: catalog externs `ScopeOther` -> `ScopeValue`) greps the readers of that kind (`/= ScopeValue`, `methodBound`, `ladderMarkCtx`) and probes a user declaration spelled like the moved name through `check`, `run`, `run --engine vm` and `build` before the slice lands.** names-nm11's first slice named the reader (`tc_module.mdk`) and the probe (`intToString`) as "for review"; the end review confirmed an S0 three slices later (a user interface method spelled like an extern printed `conv-int` under `run`, `5` under vm and native), and the census had no file of that shape. Tool route for the door list a probe covers: MedakaLang/medaka#5526.
- **A slice that changes which names an import form binds lists, by one `rg` per engine, every table that binds that fact on its own** (resolver and `visibility`, the typechecker mirror, eval `memberCells`, `private_mangle` `ctorMemberEntry`/`bareCtorMemberEntry`, LSP `refindex` rows), **and its sweep's carrier classes include inline programs in `test/*.sh` heredocs and `*_test.mdk` constructor patterns of the old arity.** names-nm12: S-ctor-member-rule's first dispatch was refused because check accepted while eval and `private_mangle` still bound the plain member's constructor; its R1 was 12 import lines in `diff_compiler_check_cli_modules.sh`; `desugar_test.mdk` (old-arity `ERecordCreate _ _`) surfaced only in review. Same shape as the names-nm3 definer-table miss. **A slice that changes a diagnostic's text, or which pass rejects a spelling, defines its C2 class as "a row of ANY test file", not "of a file the slice edits", and runs `rg -n '<old message text>' test compiler` over `*_test.mdk` and `test/*.sh`** (tool route for the site list: MedakaLang/medaka#5411). names-nm13: `diff_compiler_check_test.mdk` pinned the base's `unbound variable NT` and went red on the merge train, a file no packet named; the same shape recurs in the module-walk family (packages-every-test, `diff_compiler_test_native_test.mdk`).

## A module-walk or package-graph sprint

Family: a sprint that changes how the loader walks modules, resolves roots or spells paths (`compiler/driver/loader.mdk`). First sighting: `packages-one-name-one-root` (MedakaLang/medaka#5353, MR !17, 2026-11-25).

- **A load census runs every entry in both spellings, absolute and relative** (the relative-path arm): a path-spelling move is verdict-neutral to the absolute census (the relative one moved 707 rows at head, 0 after the fix).
- **A probe row that claims "an import means the same whoever loaded the module" runs with the imports in both orders** (p1/p1b, pc): three S0s were order-dependent and no one-order row saw them.
- **The census cannot see manifests or fixtures written at run time.** The packet lists the run-time writers (`scratchProbeManifest`, the test generators) and sweeps them by hand: a fixture manifest holding `allow-internal = true` reached the queue and reddened `diff_compiler_internal_extern` cases 19/20 (second sighting, `packages-git-sources`). Stopgap until the tool issue "gate sources: native gates that write medaka.toml at run time list no manifest reader" lands: list the manifest reader modules in the gate's `sources` by hand. A sweep verdict for a scratch root built from links or copies of `compiler/` directories (`ln -s`, `cp -R`; third sighting, `packages-one-file-one-package`: `diff_compiler_snapshot_wasm_input`, `diff_compiler_wasm_single_traversal`) is run, not read: run the gate by name (`sh test/run_gates.sh '<name>'`). Delete this clause when the tool issue closes.
- **A native gate's `sources` can omit compiler modules its test file imports** (`diff_compiler_lsp_test.mdk` pins the entry-trust predicate and `internalTrustedRoots`, yet `loader.mdk` and `diagnostics.mdk` were not under its `sources`; `packages-every-key` F6), so preflight and a narrowed pipeline are blind to a trust-rule change until the train. Same class as the run-time manifest writers note above; tracked at `MedakaLang/medaka#5519`.
- **Enumerate every in-tree caller that passes explicit roots before a packet defines "the stdlib root" positionally**: two callers were found only at the refusal moment.
- **A reader that decodes a value (TOML escapes) guards at the decode, or never prints the decoded text.** The packet greps every consumer of the decoded field (`dlPath`: the `formFaultText` arms, the old rename remedy's value text, `sourceOf`; the profile name in `selectProfile`) instead of fixing the review's one site at a time. Five sightings in `packages-one-manifest-reader`: a NUL passing the existence check, an escaped newline forging a diagnostic line, the old rename remedy's value text, a quoted dependency key, `[target] profile`.
- **A slice that adds a driver module raises each `test/arch_goldens/closure.*.golden` that holds its importer (`grep -l`); the land commit carries one `Arch-Pin-Raise` per added line** (the red shows only at land when the agent worktree's history is shallow and no remote completes it; `core-static-data`, `packages-every-key`).
- **A probe battery for a judgement over manifest keys has, beside one-fault trees, a tree with faults of several keys in one manifest (run on every verb; F1: a `[target]` fault hid three others on `check/run/build/doc`) and a tree whose names collide with key names (a library called `allow-internal`; F9).** A pin for "a verdict does not depend on the verb" is a row over the multi-fault tree. Sightings in `packages-every-key`: F1, F5, F9.
- **A slice that changes the scratch probe's printed text (`medaka test`'s generated entry) greps the old spelling over `test/*_test.mdk` and `compiler/**/*_test.mdk` before review**: the census by gate missed `diff_compiler_test_native_test.mdk` (`packages-every-test`, two rows asserting `/dt_<name>.mdk:` red on the train; the gate's `sources` omission is MedakaLang/medaka#5530).
- **A slice that adds or DELETES a module-level `Ref` (any module: names-nm13's origin-trace tap deletion took `frontend.resolve` from 3 to 1) carries its `test/arch_goldens/cells.golden` row in the slice commit, and a rise also a column-0 `Arch-Pin-Raise:` trailer**; a contract line "cells.golden unchanged" is a prediction the slice re-derives (`packages-every-test`: `printedNotes` made it wrong and `arch_boundaries` found it on the train).
- **A packet that threads a new fact through a walk record or an internal guard names the fact's neutral value and its result type in §3**: an exported constant (`noClasses`) and a named record (`EntryTrust`), never a bare `(Bool, X)` pair or a literal like `TrustClasses TrustNoProject []` written at each caller. Eight callers each wrote the literal and the pair travelled unnamed, and fixing STYLE 1 and 5 was most of the 94-minute fix packet (`packages-every-manifest`, MedakaLang/medaka#5536 is the related tooling note on unattributed local reds).

## Editor-server (LSP/MCP) sessions sprints

Family: a sprint that changes what `medaka lsp` or `medaka mcp` remembers between messages (a ledger, an owner table, a cache) or which files it judges and publishes (`compiler/tools/lsp.mdk`, `lsp_publish.mdk`, `mcp.mdk`). First sighting: `packages-every-server` (MedakaLang/medaka#5502, MR !96, 2026-11-30).

- **A slice that changes what the server remembers states its acceptance as a session table.** Rows = one or two open documents of one project x open, change, close, leave a file, restate, fix the manifest on disk; each row is run on the base binary (red) and on the head. S-lsp-publish's single-transition rows passed while review F1, F2, F3 and F5 and the re-read's L1 and L2 sat in the cells no row covered.
- **A fix to that ledger re-runs the whole table.** FIX-3 attempt 1's retract-on-leave rule fixed L1 and regressed O7 and M2 (the sprint's FIX-3 attempt-1 refusal report); a rule probed on the one cell that motivated it is a prescribed mechanism.
- **The cost row is taken at many open documents (n = 80 and 160), not the one-document median**, and a resync that touches `lsp.mdk` or `mcp.mdk` runs `stage_counts` and `diff_compiler_lsp` by name: main's editor-session cache collided with the sprint's `Docs` and ledger at resync 5, and the discriminating row was red on `stage_counts` under a mutation that unthreaded the cache.
- **A ledger rule that several projects can state about one shared file (a manifest) has a session row per pair (two projects, one clean, one faulted) and per question class.** Class each fault constructor as reader-independent or root-dependent before the pins slice is cut (`rootDependent`, `compiler/driver/package_graph.mdk`). `packages-editor-ledger`'s S-ledger-pins pinned the rule from one project's side and the end review's R1 and R2 found ED6 (REVIEW F1).
- **A slice that changes how a URI or path argument is read names every door that builds or consumes one: `rg -n 'uriOfPath|docsPut|pathOfUri|uriLocalPath' compiler -g '!*_test.mdk'`, each hit classed input or output, and its table has four MCP `file` columns: absolute, `./`-relative, bare, and a colon in the first segment.** `packages-every-uri`: S-uri-local's first dispatch was refused because `medaka_references` and `medaka_type_at` build their input as `uriOfPath <relative file>`, and the bare and colon cases cost the F1 fix packet (the colon one an S0 regression the end review found).
- **A slice that makes a reader look up by a canonical key names the reader's type chain in §4 and licenses its signature cascade.** `ledgerKey` is a `canonicalizePath` (`<FileRead>`) and the readers are typed pure: `rg -n 'String -> Option String' compiler/driver compiler/tools` finds `plRead` in `diagnostics.mdk`, the `loader.mdk` read callbacks, the `refindex.mdk` read and parse callbacks and the location builders; the naive edit fails with `performs <FileRead> where only <> is allowed`. `packages-one-file-one-document`'s contract said "everything lives in `lsp.mdk`" without opening those types, and S-reader-by-key's first attempt was refused (its re-dispatch licensed the signature rows, 17 in `loader.mdk` with no line growth, and a modified-row LEG A exception).
- **A close or change re-analysis packet derives its expected-rows table from a spike of the rule run on the cut's instruments, and censuses the in-tree close rows itself.** Every analysis restates the reader's own URI (`main []`), so a dirty close cannot publish nothing, a close sends the stale statement before the correction, and the in-tree row "a closed module shows the fault its importer still states" (`test/diff_compiler_lsp_test.mdk`) moved: `packages-one-file-one-document`'s F1 attempt 1 was refused on three wrong cells.
- **A rule that changes what a re-analysis compares (what the readers read before and after) states the comparison for all three messages, `didOpen`, `didChange` and `didClose` (`handleDidClose` is the twin of `publishEdit`), and the contract's table has a close row per cell of the edit table; a refusal that amends a contract row hands the re-dispatched packet an in-tree row pinning the amendment, shown red under its mutation.** The cut's base-vs-spike comparison lists REMOVED or relocated publications as their own class before the added ones (a removed clearing is [W-QUIETER]). `packages-readers-on-change`: S-change-readers v1 was refused on rv1 D2, a removal the table called "adds"; the end review's S0 was the close comparing the closed buffer with disk while the edit compared with what the readers read.
- **A walk-count acceptance names the primitive it counts (directory opens) and is re-measured after the land-time resync.** Main's `pathEntryExists` turned 9 to 2 directory opens into 0 opens and a 23 to 5 count of syscalls naming a `medaka.toml` path; the MR quotes the re-measured figure (`packages-editor-ledger`, `probe-out/walks-resync.txt`).

## Stdlib surface additions and changes (a new module, new names, a changed extern result or error text)

Family: a sprint that adds a module to `stdlib/`, moves one in, or adds public names. First sighting: `stdlib-owed-additions` (MedakaLang/medaka#3149, MR !26, 2026-11-26).

- **Name every pin by path in the contract.** A packet that adds a stdlib file names its pins in §5: the `stage_counts` lint_probe pairs and the error-quality `resolve` goldens that list candidate modules and names (`unknown_module.out`, `forgot_import.out`). The commit that moves `stage_counts.golden` carries `Arch-Pin-Raise: stage_counts.golden: <reason>`. Stopgap until MedakaLang/medaka#4882 (stdlib-file pins no tool derives) lands; then delete it.
- **A stdlib module that starts importing another module changes the closure of every program that reaches it, and no compiler edit explains the pins that move.** stdlib-seq: `map`, `set` and `string` import `seq`. Contract F13 said no `test/arch_goldens` file moves (from "no slice edits `compiler/`"); the prototype ran `make snapshot-check` and a dry preflight. Moved: `test/arch_goldens/stage_counts.golden` (12 probes, 59 rows; `Arch-Pin-Raise:` trailer), nine `test/check_json_fixtures/*.check_json.golden` file lists (one `stdlib/seq.mdk` entry each), the counts and one notice line of `test/diff_interface_onoff.sh`, `test/pinned_paths.txt` (rule iv of `test/pinned_paths.sh`: a pinned importer pulls the new module into the constant-time closure; the red is `diff_compiler_lint_baseline`), and a `check --json` file-list row of `compiler/driver/diagnostics_test.mdk` that `main` added after the cut. The first pipeline was red on two shards and the fix packet was refused twice, each time for rows its list lacked. At the cut, run `sh test/run_gates.sh diff_interface_onoff stage_counts diff_compiler_check_json diff_compiler_lint_baseline` on the prototype tree (`diff_interface_onoff` is about 10 minutes) and write the contract's pin list from what moved, not from the absence of a compiler edit. A packet for the pins states classes plus that census, never rows: C0, the closure gains exactly the new module; a counter rises once per pass or process that visits it (measured: `check --target` typechecks each module in a second pass, `test` runs a parent and a native child). The brief's stop on `compiler/` names compiler source and licenses by class a `*_test.mdk` expectation that moves with the closure, or the sprint stops on a one-string edit (it did). Related: MedakaLang/medaka#4882 (stdlib-file pins no tool derives). Sighting: stdlib-seq; not a promotion.
- **A module moved into `stdlib/` joins the cross-file lint roots**: dry-run the `git mv` plus `sh test/diff_compiler_lint_baseline.sh` at plan time. A duplicate against a pinned sibling is reported on the pinned side, and a `test/lint_path_exempt.toml` row for that sibling silences every copy of its bodies, so inline instead.
- **Run proposed names through the x-to-Y name regex and the container-accessor family at `test/diff_compiler_stdlib_conventions_test.mdk:43`** before the surface table goes to Val.
- **A limit, cap or "no verdict moves" claim is a plan-time command.** Choose a numeric ceiling for a stdlib parser or walker after a whole-tree census of every in-tree corpus and generator that feeds it (JSON: the max nesting of every `.json` and `.jsonl`; a depth-2003 corpus row was missed), and after measuring the `medaka run` window: calls cap at 25000 frames with no TCO. The contract states the window it measured. Sighting: stdlib-approved-owed; not a promotion.
  `docs/guide/11-writing-scripts.md` § 'Limits of `medaka run`' pins the `run` overflow edges of
  `csv.parse`, `diff`'s `editScript` and `fs`'s `walkDir` and states where `json` stops, and
  `test/guide_scripts_test.mdk` holds those numbers: a slice that moves what overflows under `run`
  names both files in its Surface and re-measures the rows (sprint stdlib-defects, FIX-3).
- **A new walk or writer carries its degenerate rows in the packet.** Probe a recursion over a container under `medaka run` at `capacity + n` of 12,000 elements, not at position 1 or 301 elements. A function that writes to `dst` lists the dst forms as test rows: `""`, `.`, a trailing `/`, `//`, an existing file, a dangling symlink, and a path one and two levels below each non-directory form (`file/x`, `dl/x`, `dl/x/y`): a leaf-first or parent-first recursion answers those through the ancestor, so the ancestor's new verdict can replace a base `Err` the contract says keeps its text. Sightings: stdlib-approved-owed (three dst variants found in three rounds), stdlib-approved-fills (REVIEW F1: `makeDirAll` below a dangling link changed `ENOENT` to `EEXIST`; the packet's rows stopped at "under a file"; fixed in FIX-A).
- **A change to the text an `Err` carries lists every renderer of that text at plan time and rules, per renderer, whether the new text shows**: CLI verbs, LSP, MCP, the playground host, program-output goldens, and values a library builds from it (`expectGolden`). The surface review covers names and signatures only: the planner's AD11 put the errno token into the `medaka` CLI's own diagnostics until the dispatching session overruled it after the cut (a slice, S-diagnostic-text: 72 wraps in 24 files), and review F7 still needed a ruling on one renderer. The ruling carries a two-arm CLI output as its `Checked-at:`.
- **A changed extern's census is `rg -nw <extern>` over the whole tree** (embedded programs in `*_test.mdk` strings, C tests, the VM extern table, `compiler/tools/`), run at the cut and again at every resync. Misses here: `bc_vm_test.mdk:1238`, `extern_test.c:423`, the `check_policy` stub, `net_async.mdk:127`. Sighting: stdlib-io-error-codes; not a promotion.
- **A new instance on a prelude head is attacked with a program-local instance of the same head.** The "no accepted program changes" argument counts prelude instances only. The orphan rule lets a program that declares `X` write `impl Semigroup (Option X)` (or `Arbitrary (Result X Int)`); at base that was the one unifying instance of a goal like `Semigroup (Option ?a)` and determined `?a` (`docs/spec/DICT-SEMANTICS.md` T4), and a new generic instance makes the goal ambiguous (loud, with an annotation hint, on run, build and vm). The contract probes it two-arm, single-file and through an import, one per head, and states the exception in C1 and C2 instead of claiming none. Sighting: stdlib-prelude-owed (contract F4 false; review S1-1, ruled spec-correct); not a promotion.
- **A prelude instance lifts `diff_compiler_ir_size` arm A, and the contract lists it.** Native codegen emits every prelude instance method into every program (no dead-instance elimination, MedakaLang/medaka#5404 (prelude instances emitted into every program)): nine instances added 34 definitions and about 1,137 IR lines, taking the tiny program from 14,630 to 15,767 against a 15,000 ceiling, and the first slice's checks did not run the gate. Name it in §6's expected moves with the licence in the gate's own header (re-measure, raise, comment); its failure text says "do not raise the ceiling", which is aimed at re-emission bloat. This sprint raised it to 20,000. Sighting: stdlib-prelude-owed; not a promotion.
- **A new `impl Foldable` lists the interface's defaulted methods in the packet** (`foldMap`, `foldUntil`, `length`, `isEmpty`: `rg -n -A16 '^export interface Foldable' stdlib/core.mdk`) and gives each of them, and the functions that go through them (`any`, `all`, `elem`), the same size row the packet gives `fold`, or an override. A packet's enumerated list of operations is not the contract's "every operation". Sightings: stdlib-approved-owed (S-foldUntil-overrides: five containers overridden after the fact, for allocation), stdlib-random-heap-hash (REVIEW F1, S1: `any`, `all` and `elem` on a heap of 100,000 overflowed `medaka run`; FIX-1). A lint rule demanding the two overrides was proposed by the retro and not filed: an override alone does not give the `run` window (`any` over a 100,000-element `Array`, whose impl overrides `foldUntil`, overflows `medaka run` at `ae4f76180`; the heap passes because its walks are chunked), so the size row is the check.
- **A test file that reaches an extern the eval arm refuses is native-only as a whole file.** `medaka test --engines eval` refuses the whole file (`uncapableExternsMsg`, `compiler/tools/test_decls.mdk`), so a contract cannot require a suite row EvalAndNative and also require rows reaching `osEntropyBytes`, `readFile`, `listDir` or `runCommand`. Plan the split at the cut: the capability-reaching rows go in a sibling like `random_secure_test.mdk` with a `NativeCapability` roster row, the contract names its pins (a `stage_counts.golden` lint_probe trio with `Arch-Pin-Raise:`, the roster row and floor block, two snapshots), and a row that mixes a window check with a capability call is split, not moved. Sightings: stdlib-approved-owed (S-fs-additions asked for an eval arm; `fs_test` is `NativeCapability`), stdlib-random-heap-hash (S-random deviation, FIX-R1, residual row fixed in FIX-3).
- **A 100,000-element row in a `*_test.mdk` needs a run-safe list builder, and no test sibling can import another's.** `tabulate` in `stdlib/heap_test.mdk` is private to that file. A verbatim copy reds cross-file `rule-duplicate-body` on both files, and a copy with a changed constant is a disguised twin. The contract either lists a shared builder as a SURFACE row for Val's review (options in MedakaLang/medaka#5473 (two test siblings carry the same chunked list builder)) or says that each file declares its twin: a named chunk constant and a comment naming the other file. Sighting: stdlib-container-fills (S-map-unions deviation 1, STYLE 1, REVIEW F7, FIX-C); not a promotion.
- **A `stdlib/*.mdk` edit runs `stdlib_wasm_suite` and `diff_compiler_fmt` by name, and the packet names the three places a text change leaves.** `medaka gate explain stdlib/<m>.mdk` prints `FULL blast-radius:stdlib/*` plus whole-tree gates and names neither red gate of packages-every-link's MR !77 (`stdlib_wasm_suite`: heavy, needs `sh test/wasm/build_wasm_oracle.sh --modules-only`, then `medaka test --engines wasm stdlib/<m>_test.mdk`; `diff_compiler_fmt` passes only after its oracles are built). A module's `*.lextok.golden` moves with `sh test/capture_goldens.sh --frozen lextok --only <m>` (the bare family capture leaves it), and the doctest line numbers sit in `stdlib/<m>.test.golden`, which `rg -g '*.golden' test` misses. In stdlib code a `where c = arrayGetUnsafe i arr` runs before an `| i >= n` guard: native discards the value, Wasm traps, so put the read under `| otherwise`. A slice that adds a module-level value (+1 `$f.init.<module>` per fixture importing the module) or any function or impl method to a stdlib module the modules corpus loads (the dead-code pass keeps an impl whole: stdlib-seq's lockstep walks in `map` and `set` added 5 functions per fixture reaching their `Eq`/`Ord`, 7090 against 7085) runs `sh test/wasm/diff_wasm_emitted_size.sh` as a §6 acceptance line against `MODULES_FUNCS_CEIL`, never "ceilings only if it reds" (it needs the Wasm emitters: `sh test/wasm/build_wasm_oracle.sh`; stopgap for MedakaLang/medaka#5584 (emitted-size gate declares no sources), delete it when that closes), and a slice that writes a doc comment names `diff_compiler_doc_stdlib_reference` (a parameter named in prose must appear on the rendered page); `gate explain` names neither. Stopgap until MedakaLang/medaka#4059 (gate explain lists no gates for blast-radius paths; R2 was filed as a comment there, `FILED-packages-2026-11-29.md`) (gate explain names the sources-matched gates under FULL; `stdlib/*.test.golden` joins `diff_compiler_fmt`'s `sources`) is filed and lands; then delete it. Sightings: packages-every-door (FIX-5 red until FIX-7), packages-every-link (job 18471312310 and 18471312316), stdlib-sibling-and-runner (MR pipeline 3130660953: `diff_wasm_emitted_size` over its ceiling by 1, `diff_compiler_doc_stdlib_reference`), stdlib-seq (REVIEW S1-1).
- **Generated data in a stdlib module every program imports is read by every consumer of literal text, not only by the four engines.** The case tables (one literal of about 39 KB per module, holding U+0001-U+0003) reached two pre-existing defects the contract's four-engine probe could not see: the Core IR sexp reader did not invert the printer's `\u{HH}` and `\0` escapes (`escPair` and `unquote` in `compiler/ir/core_ir_sexp_parse.mdk`; `compiler/ir/core_ir_sexp_test.mdk` corpus cell), and the Wasm emitter recursed once per literal byte (`strBytesGoW`, `wasm/diff_playground_input` liftoff rows on the 400 KB playground stack). Both showed first in the MR pipeline after slice 2, and the first fix was refused for the second site. The slice's packet names `medaka test compiler/ir/core_ir_sexp_test.mdk` and `sh test/run_gates.sh wasm/diff_playground_input` (`gate explain` prints FULL for `stdlib/*` and names neither), and its rows include a control-character field and a literal longer than the longest the tables hold. Sighting: stdlib-unicode-case; not a promotion.
- **A cost budget for a per-character walk is stated in `instructions:u` of a like-for-like program, never wall ns, and a fix packet over the walk quotes the pre-fix head's instruction row as its comparator.** Wall budgets (native 38.75/32.5 ns, vm 58.75/50.0, run 58.75/61.25 µs per code point) read as three breaches on a box at load 9-20 and were each withdrawn by instructions (head -3..+1% of slice 2, 4% under the planner's prototype). FIX-A..FIX-E carried budgets copied from a slice report that had applied the +25% twice, so FIX-A's +10..30% passed. Copy a budget from the contract; measure arms built from `git archive` of the revision, never the orchestrator's long-lived tree (MedakaLang/medaka#5552 (long-lived-tree binary runs about 4 M more instructions)). Sighting: stdlib-unicode-case; not a promotion.
- **A contract that adds or changes a stdlib module's exports writes its approved rows into `SURFACE.md`, and its exit check is `python3 -I scripts/sprint-surface-check.py <base> <head> <SURFACE.md>`, which must print `verdict: EXACT`.** A sprint that removes or renames names cannot print EXACT (the checker counts every removal a discrepancy, MedakaLang/medaka#5604 (sprint-surface-check cannot approve a removal)); its §7 states the exit as exit 1 plus byte equality of stdout with the output recorded at the cut, and EXACT at the final head is a hard stop (a removal is missing). Stopgap for that issue; delete this sentence when it closes. stdlib-char-ascii-names AD6.

## A mechanical caller sweep (one rename across many files, one commit per file)

Family: one name changes across many callers, and the packet commits one file per row. First sighting: `stdlib-char-ascii-names` (MedakaLang/medaka#5582 (SPRINT stdlib-char-ascii-names), MR !247).

- **The cut commits each row class through the hook on a throwaway branch**, with `git commit -F` and the hook on, then deletes the branch: a source with a snapshot, one with a `.lextok.golden`, a file in a project outside the hook's `CROSS_ROOTS` (`parsec`, `pds`, `sqlite3`), a `*_test.mdk`. An uncommitted prototype diff never meets the hook: the hook refused any commit staging `parsec/lib/parser.mdk` over 14 cross-file `rule-duplicate-body` errors that were already on `main` (MedakaLang/medaka#5585 (hook refuses out-of-root file), fixed by a ratchet), the sprint stopped for 11 hours at row 4, and the same dry commit would have shown the recipe below failing.
- **Each row's pins are blessed and staged in that row's commit, with no pathspec.** `.githooks/pre-commit:318` refuses any commit while a `test/snapshots/*.md` file has an unstaged diff, before `PRECOMMIT_SNAPSHOT_DEFER` is read, and `git commit -- <paths>` runs the hook on a temporary index that hides staged pins; DEFER skips only the snapshot-check suite. 'Bless every pin first, then commit per file' cannot pass (rev 1 refused).
- **A sibling test that drives the VM or a built program itself (`compiler/tools/vm_run_test.mdk`, which reaches `runCommand`) runs natively, whole file**: `medaka test --engines vm` on it prints 'could not build ... for the VM' (the VM twin of the stdlib family's eval-arm bullet). A contract names `--engines <e>` for a file only if the cut ran that file under `<e>`.
- **Count replacements from the prototype's `rename.py` output, not from a recalled total** (58, not 70).

## Engine-parity (VM v3 series)

Family: a sprint that changes how a value read compiles on the bytecode VM and pins parity with eval. First sighting: `interp-v3-5-vm-parity` (MedakaLang/medaka#5363, MR !36, 2026-11-26).

- **A slice that changes how a value read compiles lists the consumer positions its probe must cover**, including the entry's own result (`main` returned as a value) and a guarded recursive position. The end review found `main` as the entry's value (VM exit 1, eval exit 0) after nine per-slice probe shapes had none that made it the result.
- **A parity fixture whose branch is guarded on `args ()` or input is run with the arguments that take it**, one row per taken branch, and the report says which branch each row ran. `vmp_main_self_read` guarded on `args ()` and the gate ran it with none, so the taken branch never ran.

## A sprint that enrols a gate while landing on GitLab

Family: a sprint whose slices add a `test/gates.toml` row while work lands through the GitLab merge train. First sighting: `interp-v3-5-vm-parity` (MR !36, 2026-11-26). Delete this section when MedakaLang/medaka#5369 closes.

- **The contract owes the cost row as the last item before arming `mr.sh land`.** Take the shard's timing artifact from the first MR pipeline, run `sh test/gate_cost_ingest.sh --allow-event local --allow-missing-job-wall <report>` after filling the report's four empty provenance fields with that pipeline's real identifiers (Val's option 1a, 2026-11-26), then `medaka gate balance && make gen-ci && sh scripts/gitlab_sync_shards.sh --write && medaka gate verify`, and commit with a `Gate-Budget-Override: uncosted:<name>` trailer. Do not unregister the gate: `medaka gate verify` refuses the orphaned test file.

## Interface files (per-module `.mdki`) sprints

Family: a sprint that writes, serves or keys the per-module interface files under `stdlib/`. First sighting: `interp-v3-6-stdlib-interfaces` (MedakaLang/medaka#5388, MR !43, 2026-11-27).

- **Count and list the module files with `find stdlib -name '*.mdki'`**, never `ls stdlib/*.mdki`. `stdlib/crypto/` holds 4, so the top-level listing gave 52 where the tree has 56 (55 modules plus core; `runtime.mdk` has no file by design). The orchestrator's own miscount reached a ruling and the reviewer refuted it.
- **A slice that edits `interface_files`, `module_interface`, `module_interface_sexp`, `serve_policy` or `interface_frame` adds those files to `diff_interface_onoff`'s `sources` in `test/gates.toml`.** `sources` is not the derived `shard` field. A packet that forbids touching `gates.toml` says "shard and cost rows", never the whole file: the serve-check-mech packet's ban forced review finding F2 into the fix round.
- **A packet's key or relocation claim runs the stamped and the unstamped compiler.** Under an unstamped process `interface verify` reads a module file stale (compiler) while core's reads fresh; a claim proven on one build only is half proven.
- **A claim that nothing reads a served module's bodies is a universal negative: it names every row of the consumer census that reads that module's declarations, and the prototype runs the refusal-bearing gates and one program that reaches a refused built-in through a stdlib body.** `import-cost-served-modules`: the census row for `check --target` said it reads the desugared decls of all modules, the contract said nothing does, and 257 + 203 identical programs (no `--target`) could not contradict it; the first implementer found `runCommandOk` (stdlib `io`) running a subprocess under heads (MedakaLang/medaka#5606 (no target fixture reaches a refusal through a stdlib body)).
- **A door's heads or 'will serve' predicate is only a necessary condition of the drive serving a module** (the drive also keys on import identities, so a module downstream of a test sibling's subject is checked). The acceptance includes `check` and `check --json` of every `stdlib/*_test.mdk` by absolute path on both arms, and one MCP check of one of them: 5 of 38 siblings gave an internal error at the slice-3 head (review F1, S1) and no corpus, gate or probe held a sibling.

## Eval value-shape sprints (the bare-keyed eval tables)

Family: a sprint that changes what an eval table is read for (`ctorFieldOrdersRef`, `ctorToTypeRef`) or the `VRecord`/`VCon` shape. First sighting: stdlib-run-and-props (MedakaLang/medaka#3479 (run crashes on derived Eq over a record type), 2026-11-27).

- **A table keyed by bare constructor name is unique only as far as `mangleCtorCollisions` renames.** The packet's collision probe uses each spelling the mangler leaves bare (`rg -n 'keepsTestSpelling' compiler/types/private_mangle.mdk`; before the sprint's FIX-1 it was `Pass`/`Fail`), in two user modules, through both drivers (`evalModulesWith`, `cevalModules`) and `medaka test --engines eval`. A name the mangler renames proves nothing: the slice probed `Rec` and passed, and the end review found the S0 with `Pass`. Sighting: stdlib-run-and-props; not a promotion.
- **A change that makes a never-read table load-bearing lists the old tests that pin "never read".** For `ctorFieldOrdersRef` those were `test/registry_keying_ratchet.sh` (the "tree driver never seeds" block), `compiler/types/private_mangle_test.mdk` (it pinned the exemption) and the row of `test/diff_compiler_wasm_single_traversal_test.mdk` that pinned the panic of MedakaLang/medaka#4689 (interpreted typed emitters panic on a default-method fixture). The census is `rg -n 'ctorFieldOrdersRef|<each issue number the slice closes>' test/ compiler/types/*_test.mdk`. Sighting: stdlib-run-and-props (three of the merge request's four red pipelines were such pins); not a promotion.

## A change to how the prelude renders text (`Debug`, `Display`, the derived wraps)

Family: a sprint that changes what `debug` or `display` print, or the wrap helpers generated code calls. First sighting: stdlib-wasm-suites (MedakaLang/medaka#5434 (derived rendering counts brackets inside string literals), 2026-11-28).

- **Code `desugar` generates reaches core as `$core.<name>`, and resolve looks that alias up in core's exports only** (`unboundVarErrors`, `compiler/frontend/resolve.mdk`), so a private helper fails `make medaka` with "the module aliased as `$core` does not define". A probe that names a private core binding bare from a user file takes another lookup path and proves nothing: probe by editing desugar and running `make medaka`. A mechanism that needs the export names its `docs/stdlib/inventory.json` row in the contract (as `derivedDisplayWrap` has one), which is a surface row for Val's review, or it stays inside core's own impls. Sighting: stdlib-wasm-suites (S-core-wasm-stack-and-quotes refused on its first dispatch); not a promotion.
- **`Display` and `Debug` share `derivedDisplayWrap` and desugar's `wrappedFieldCall`, so a quote-aware scan moves `Display` unless the two are split.** "No other rendering moves" is attacked with a hand-written `impl Debug` that returns arbitrary text (`debug (Raw s) = s`) through each changed wrapper on four engines, because a census of the tree cannot see user impls; and each character of an allow-set the scan uses (the openers before a literal) is witnessed by a printer found with `rg`, not listed from memory. Sighting: stdlib-wasm-suites (REVIEW S2-1, fixed over FIX-B and FIX-D; REREAD S3-1); not a promotion.

## A sprint whose new rule accepts what the committed seed rejects

Family: a sprint that changes what the compiler accepts (an init-cycle rule, a typing rule) and then lets a stdlib module the compiler itself imports rely on it. First sighting: `stdlib-constants-not-cycles` (MedakaLang/medaka#5527, 2026-12-01).

- **At the cut, apply the retired-workaround form to the stdlib file the compiler imports and run `sh test/bootstrap_from_seed.sh`.** A contract writes "no seed refresh owed" only with that run's PASS cited. `seed-health` warning on drift is a different fact from the seed being able to build this tree: it fails exactly when the committed seed cannot build a working emitter, and the contract's premise read it the other way (the merge-request pipeline went red on slice 4's push).
- **If the run fails, the contract owes `sh test/refresh_seed.sh` twice plus `sh test/bootstrap_from_seed.sh`** at the slice that relies on the rule and once more at the final head. A resync after `main` re-mints the seed is a two-step bootstrap: `main`'s seed plus the merged compiler plus `main`'s old-form stdlib builds an emitter that knows `main`'s new externs; the sprint's stdlib is then built with that emitter; then re-mint twice. Taking `main`'s seed alone cannot build the sprint's stdlib, and the sprint's seed cannot build `main`'s new code.
- **Land the slice that retires the workaround last**, so the earlier slices stay buildable from the committed seed.
