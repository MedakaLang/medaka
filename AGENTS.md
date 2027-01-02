# AGENTS.md

Orientation for AI agents working on **Medaka**, a pragmatic functional language that
**self-hosts to a reproducing fixpoint**: the whole pipeline is written in Medaka
(`compiler/*.mdk`) and compiles via a native LLVM backend
(`compiler/backend/llvm_emit.mdk` → text IR → `clang`; C runtime `runtime/medaka_rt.c` +
Boehm GC) to an OCaml-free `medaka` binary. The OCaml reference compiler was removed
2026-06-26 (tag `oracle-frozen`).

**This file is a *router*: trigger → rule → command.** It is loaded into every session, so
every byte is a per-session cost. Rationale, measurements and incident history live in
`.claude/dossier/` (index: `.claude/dossier/README.md`), keyed by the same `[TAG]`s. **Adding
here? Add the rule and the command; put the story in the dossier.**

**Sprints:** `.claude/skills/sprint-plan/SKILL.md` → `.claude/skills/sprint-orchestrator/SKILL.md`
→ `.claude/skills/sprint-packet/SKILL.md`. Codex: [.codex/SPRINT.md](.codex/SPRINT.md). Pi:
[.pi/SPRINT.md](.pi/SPRINT.md). Claude project memories:
`/root/.claude/projects/-root-medaka/memory/MEMORY.md` (consult when relevant).

> ### ⚡ Editing `compiler/`? Read [`compiler/AGENTS.md`](compiler/AGENTS.md) first.
> The laws a placement or contract must satisfy: [`compiler/ARCHITECTURE.md`](compiler/ARCHITECTURE.md);
> the plan: [`compiler/ARCHITECTURE-PLAYBOOK.md`](compiler/ARCHITECTURE-PLAYBOOK.md). `types/typecheck.mdk` may not grow (D1, #4200).
> Thirteen quadratics so far, all one shape: a `List` used as a set or a map.
> `check` is **GC-bound**; `build`/CI is **clang-bound** — don't conflate them.

## Pipeline

*Dossier: `.claude/dossier/pipeline.md`.* `compiler/` is ONE project (`compiler/medaka.toml`):
`frontend/ types/ ir/ backend/ eval/ driver/ tools/`, plus `support/` (compiler-private
mini-stdlib), `entries/` (per-stage probes), `seed/` (LLVM IR seed for cold bootstrap).

`medaka run` follows lexer → parser → desugar → resolve → typecheck → Core IR →
bytecode → VM. Select the tree evaluator with `medaka run --engine eval`.
The driver is `compiler/tools/run_cmd.mdk` and the VM executes in `runtime/vm/`.

- ⚠️ **[P-DESUGAR-FIRST]** `desugar.mdk` runs before resolve/typecheck. Sugar-shape checks must
  run on the raw AST (`checkGuardExhaustivenessWith`, `compiler/frontend/exhaust.mdk`).
- ⚠️ **[P-EXHAUST-IN-TYPECHECK]** `checkMatchExhaustive` is called from
  `compiler/types/tc_infer.mdk`, once per `EMatch`; it sees only core patterns.
- ⚠️ **[P-NO-MARK-PASS]** `markWithPrelude` (`compiler/frontend/marker.mdk`) is NOT on
  `check`/`run`/`build`/LSP — those mark inside typecheck per binding group
  (`markGroupClauses`, `tc_mark.mdk`), so no production verb sees an `EMethodRef`. The file stays live for
  `preludeStandaloneShadows`, `declRefs`, `localBoundNames`.
- ⚠️ **[P-TEST-SIBLING]** A compiler-internal test is a `foo_test.mdk` sibling of `foo.mdk`
  (`foo.test.mdk` does not load). The suffix is excluded from the source fingerprints and the
  snapshot corpus. Run with `medaka test <file>`; if no entry imports it, name it in the
  Makefile's `test:` target ([W-MODULE-BLIND]). A sibling sees its subject's private names; a non-test module cannot import a `*_test` module.

Key support files: `compiler/driver/loader.mdk` (dep walk, `medaka.toml` walk-up),
`compiler/driver/diagnostics.mdk` (accumulating errors), `compiler/driver/build_cmd.mdk`,
`compiler/ir/core_ir_lower.mdk`, `compiler/backend/wasm_emit.mdk`,
`compiler/types/repr.mdk` (type representation and renderers),
`compiler/tools/{fmt,lint,lsp,doctest,test_cmd}.mdk`. CLI conventions:
`docs/ops/CLI-CONFORMANCE.md`. `compiler/tools/mcp.mdk` = `medaka mcp`, 6 tools — **prefer it
over grep/Bash** (`docs/ops/MCP.md`).

**Stdlib:** `core.mdk` is the **only auto-prelude**; `runtime.mdk` is the extern catalog.
**"Does the stdlib have X" → grep [`docs/stdlib/all-names.md`](docs/stdlib/all-names.md)** (generated; modules by purpose: `index.md`).
Doc-comment register: `stdlib/README.md` § "Writing documentation".

Imports: `import map.{Map, get}` · `import map.*` · `import map as M` (then `M.get`, `M.Map`,
`M.empty`). `import m.{f} as A` is rejected.
- ⚠️ **[P-IMPORT-BINDS]** Every import but `as` also binds the module's qualifier, its last
  path segment in CamelCase (`hash_map` → `HashMap.`, `crypto.sha256` → `Sha256.`). Bare
  `import map` binds only `Map.`, and brings `map`'s `impl`s into dispatch scope. `import a.b`
  reads the module `a.b` when there is one, else the name `b` of `a`. Compiler source and the
  stdlib it imports are compiled by the seed, so they cannot write a derived qualifier until
  `compiler/seed/` is refreshed from a compiler that has it.
- ⚠️ **[P-PUBLIC-EXPORT]** `import m.{X(..)}` needs `public export data X` in `m`. Plain
  `export data` exports the type abstractly ("exports no constructors … exported abstractly").

## How work lands: `main` is PROTECTED

*Dossier: `.claude/dossier/workflow.md`, `.claude/dossier/ci.md`.*

**[W-PR-FLOW]** Every change goes through a PR (`git push origin main` → `GH013`). Zero
approvals; checks are the gate.
```sh
git checkout -b <topic>; git push -u origin <topic>; gh pr create --fill
sh scripts/pr.sh watch --number N    # wait: until required CI is green on the head
sh scripts/pr.sh land --number N     # arm auto-merge; wait until merged AND on main
```
🚨 **[W-PR-WAIT]** Waiting on a PR is ONLY `pr.sh watch|land`, as one background Bash call
(subagent: foreground `--timeout 540`, re-run on exit 7). Never hand-roll a `Monitor`, loop,
`sleep`+`gh`, or `gh pr checks --watch`: each one missed a red check, a mid-run conflict or a
queue bounce. They exit on the FIRST event with a `verdict:` line: 0 GREEN/MERGED, 1 RED,
2 CONFLICT, 3 QUEUE_FAILED, 4 HEAD_MOVED, 5 CLOSED, 6 STUCK, 7 TIMEOUT, 8 NOT_ON_MAIN.
🛠️ **[W-PR-HELPER]** Also `overlap`/`body`/`receipt`/`complete`, and `sh test/preflight.sh --vs-base <gate>` (was a red gate red before this branch?); see `docs/ops/PR-HELPER.md`.
**[W-GITLAB-INTERIM]** The GitHub org is restored (2026-12-11): work lands on GitHub again, through
[W-PR-FLOW]. GitLab (public; remote `gitlab` = `git@gitlab.com:medakalang/medaka.git`) carried
development from 2026-11-23 until then and is not a landing path. Its `main` is never force-pushed or
rewritten, and that period's commits write issue refs as `MedakaLang/medaka#N`. `scripts/mr.sh` is its
helper (`status|jobs|log` read a merge request); `pr.sh` is GitHub-only. While `.gitlab-ci.yml` is in the
tree, after `medaka gate balance && make gen-ci` also run `sh scripts/gitlab_sync_shards.sh --write`
(`test/pr_helper_test.sh` reds on a drifted copy). Details: `.claude/dossier/gitlab.md`, `docs/ops/MR-HELPER.md`.
- **[W-CHANGELOG]** A PR touching `compiler/`, `stdlib/`, `runtime/` or `editors/` adds
  `changes/<PR|slug>.<kind>.md` ([`changes/README.md`](changes/README.md)) or a commit trailer
  `Changelog: none (<reason>)`. Check: `sh test/changelog_check.sh`.
- **[W-ARCH-TRAILERS]** Commit-message trailers (not PR-body lines) opt out of the architecture
  ratchet: `Arch-Growth-Override:`, `Arch-Pin-Raise:`, `Hooks-Field:`. See `test/arch_ratchet.sh`.

- **[W-REQUIRED-CHECKS]** Required checks live in a repo **ruleset**. The
  `…/branches/main/protection` endpoint 404s "Branch not protected", which is misleading.
  Derive the list:
  ```sh
  gh api repos/MedakaLang/medaka/rulesets --jq '.[]|select(.enforcement=="active")|.id' | while read -r id; do
    gh api "repos/MedakaLang/medaka/rulesets/$id" --jq '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context'; done
  ```
- 🚨 **Any new `.sh` anywhere in the tree can red a shard.** An unenrolled gate silently never
  runs. Enrol it in `test/gates.toml`. ⚠️ **[W-SHARD-DERIVED]** `shard` is derived by
  `medaka gate balance`, not chosen by you. A hand-edited `shard` reds the required
  `ci-gen-drift`. A brand-new gate has no cost row, so `balance` refuses and that check reds,
  and you **cannot defer it**. Before merge: enrol with any open row, take a cost sample, run
  `medaka gate balance && make gen-ci`, commit both. Carry a
  `Gate-Budget-Override: uncosted:<name>` trailer. If the CI run concludes `failure`, run
  `test/gate_cost_ingest.sh` on the shard's timing artifact directly. Details: the `gates`
  skill and the dossier ([W-SHARD-COST]).
- 🚨 **[W-MODULE-BLIND]** A module outside every entry's import closure is invisible to
  `make medaka`, `make check-self`, `test/typecheck_compiler_source.sh`. Name it in the Makefile's `test:`.
- **[W-SHARD-NEUTRAL]** Executor rows `gates_1`…`gates_8` mean nothing. Read a failure's
  registry `area`, not its row name. Thematic row names are retired.
- ⚠️ **[W-THIRD-CONSUMER]** `test/preflight.sh` and `medaka gate explain` select a diff's gates by
  each row's `sources`/`corpus` in `test/gates.toml`. A gate that should have run and did not
  is a row to correct; a path no row names widens a PR to the full suite.
- ⚠️ **[W-PROJECT-BY-MANIFEST]** A dir with `medaka.toml` outside `compiler/`/`test/` is a
  project. It needs a floor gate under `<project>/test/` and a `test/gates.toml` entry, and
  nothing in preflight. `test/diff_compiler_project_enrolment.sh` checks all three. An
  unmapped path widens every PR to the full suite.
- **[W-SOUNDNESS]** `soundness` is required because `make medaka` does not gate on type errors.
- **[W-MERGE-QUEUE]** The queue tests your PR on top of `main` plus everything ahead of it.
  You don't need to keep your branch up to date. ⚠️ **[W-MERGE-EXIT-CODE]** `gh pr merge`'s
  exit code and `autoMergeRequest` carry no signal, and arming can lapse silently; `pr.sh land`
  reads `isInMergeQueue` and re-arms.
- 🚨 **[W-GH-WRITE-VERIFY]** A `gh` write can succeed while writing nothing; read it back.
  `-f body=@file` writes the literal text `@file`, so use `-F`. `gh issue edit --body-file`
  **replaces** the whole body, so to append, read the body, concatenate, then write. A
  `--jq .body` read adds one trailing newline (`head -c -1`). Safe body write:
  `gh api -X PATCH repos/OWNER/REPO/pulls/N -F body=@file`.
- ⚠️ **[W-QUEUE-FROZEN]** An enqueued branch is frozen; later pushes can miss `main` (#1213).
  Verify with `git merge-base --is-ancestor <sha> origin/main`. Stale vs fresh check-runs in
  `statusCheckRollup`: compare `started_at` with your push time.

**What to work on → GitHub Issues**, not a doc:
```sh
gh issue list --label "S0: silent wrongness"      # always start here
gh issue list --label "ws:soundness" --state open # ws:soundness|language|tooling|wasm|diagnostics|testing|release|perf|stdlib|typecheck
gh issue list --label "needs-repro"
gh issue list --label known-red                   # check BEFORE diagnosing a red gate — usually not your break
```
- **[W-SEVERITY]** `S0: silent wrongness` → `S1: loud breakage` → `S2: misleading` →
  `S3: friction & debt`. Soundness outranks release.
- ⚠️ **[W-QUIETER]** A fix that makes a defect **quieter** (loud → silent) is a severity
  INCREASE. If a fix turns "returned nothing" into "returns something", that something is
  untested by construction, so test it from the spec.
- ⚠️ **[W-EFFECT-CLAIM]** The effect claim covers what a program asks its runtime for. Its OWN
  call over its row or bound is an S0; what a started program or foreign code reaches is not, and
  the kernel profile is a frozen backstop, not hunted. `docs/design/HOST-AUTHORITY-DESIGN.md` §13.
- ⚠️ **[W-VERIFIED-VS-REPRO]** Reproduce before you fix. Closing an issue as already-fixed is a
  good outcome.
- `.claude/workstreams/` holds per-workstream domain knowledge; read the one for your labels
  first. `.claude/ORCHESTRATING.md` is the orchestration playbook.

## Build & test

*Dossier: `.claude/dossier/build.md`.*
```sh
make medaka                 # warm: one stage, compiled by a kept earlier `medaka`; cold: bootstraps from compiler/seed/ first
MEDAKA_TWO_STAGE=1 make medaka   # the tree's own code generator compiles ./medaka (what CI does)
./medaka run yourfile.mdk
make -C /abs/worktree medaka   # in a worktree (cwd resets between calls)
```
- 🚨 **[B-STALENESS]** Every `./medaka` run compares a baked source fingerprint
  (`compiler/**.mdk` + `stdlib/**.mdk`, minus `*_test.mdk`) with disk
  (`checkSourceStaleness`). Default is a warning; `MEDAKA_STRICT=1` makes it `exit 1`.
- 🚨 **[B-STDERR]** That warning goes to **stderr only**, and a stale binary still exits 0 with
  a plausible stdout. Never probe freshness via stdout without `MEDAKA_STRICT=1`. Suspect it
  when an empty-stderr gate reds for no reason, or when MCP returns `staleBinary`.
- 🚨 **[B-STRICT-TWO-ARM]** Don't set `MEDAKA_STRICT=1` on both arms of a two-arm differential
  over a shared tree. Assert freshness once, or give each arm its own tree.
- ⚠️ **[B-ONE-STAGE]** A default build's `./medaka` is this tree's source compiled by the
  builder under `.medaka/builder/`, and `./medaka_emitter` is a hard link to it: it is the
  emitter by its name or under `MEDAKA_EMITTER_MODE=1`, so never copy it under another name.
  Two stages are taken in CI, under `MEDAKA_TWO_STAGE=1` or `FORCE_EMITTER_REBUILD=1`, and after
  an edit to `compiler/backend`, `compiler/ir` or `runtime/` that changes the IR printed for
  the stdlib (the build finds that out itself); an edit there that does not leaves `./medaka`'s
  own machine code the builder's, so ask for two stages to try a code generator on the
  compiler. A tree the builder rejects fails
  with its diagnostics; if this tree's compiler would accept it, build once with
  `MEDAKA_TWO_STAGE=1`.
- **[B-UNITS]** Outside CI `./medaka` is linked from units, one LLVM module a source module,
  so an edit rebuilds only the units it reaches. CI and a release link the whole program;
  `MEDAKA_BUILD_UNITS=0 make medaka` gives that binary (`docs/design/SEPARATE-COMPILATION-DESIGN.md`).
  There `medaka test` of a `compiler/` file links its probe from those units, emitted by the
  builder; `MEDAKA_TEST_BUILDER=0` builds the probe whole with the tree's own emitter, as CI does.
- 🚨 **[B-NO-EDIT-DURING-BUILD]** The fingerprint is baked when stage A starts. Edits made
  during `make medaka` are silently missing from the binary.
- **[G-BUILD-RACE]** Concurrent `medaka build` is safe. Two `make medaka` runs in the same
  worktree are NOT (#1141).
- 🚨 **[B-NO-BORROW-ISOLATED]** Never `cp` an emitter from another tree; just
  `make -C <abs-worktree> medaka`. A fresh worktree is usually cache-served (~1s). A forced or
  cold rebuild costs ~1.5 min. Timings: dossier. [B-BORROW-EMITTER]: `sprint-orchestrator` skill.
- 🚨 **[B-ISOLATION-COMPOUND]** (#1148) In an isolated worktree the classifier refuses compound
  shells (`cd X && …`, `;`-chains, heredocs, `for`, pipes into `git`, redirect + `-C`) and any
  command with the word `eval` in an argument (`--engines eval`, a grep pattern). **One plain
  command per Bash call**; multi-step work goes into a script file ([SC-SCRIPT]). If `make medaka` is
  denied, try `sh test/build_native_medaka.sh`. If every form is denied, stop and report. Don't
  degrade to source-only work.
- 🚨 **[B-RELPATH-DENY]** (#1823) `medaka fmt --write`/`lint` on a relative path can be denied.
  Always pass absolute paths.
- **[B-ENV]** clang + `make`/`patch` (`make medaka` builds the patched libgc in
  `runtime/bdwgc` and links it first; the installed `libgc-dev` / `bdw-gc` is the fallback); `node` ≥24 for
  wasm/sqlite/playground; `gh` 2.101+ from `cli.github.com/packages`. No opam/dune.
  **[B-BOX]** Dedicated Debian 13 x86_64 box, 12 cores/32GB, repo at `/root/medaka`; build
  natively (ignore `scripts/docker-dev.sh`).
- ⚠️ **[B-DUAL-PLATFORM]** Every script must run on Linux AND macOS (`stat -c %Y`/`stat -f %m`,
  `pkg-config`/`brew --prefix bdw-gc`). ⚠️ **[B-CI-UBUNTU-ONLY]** Required checks are
  Linux-only (#2533). The macOS smoke runs nightly and on `runtime/`/build/release PRs, so a
  macOS-only break elsewhere ships green. Smoke-test macOS by hand before a release (#549).

### ⚡ THE AGENT LOOP: `make preflight` — never the full suite locally

*Dossier: `.claude/dossier/gates.md`.*

**[L-PREFLIGHT]** Before building or running gates: `medaka fmt --write` + `medaka lint` on
touched `.mdk`, then re-`git add`. If you changed fmt/lint/syntax, redo that with the new
binary. Then:
```sh
PREFLIGHT_DRY=1 sh test/preflight.sh               # derive the gate set; runs nothing
make preflight                                     # gates + oracles derived from YOUR diff
sh test/run_gates.sh 'diff_compiler_parse*'        # targeted (multiple patterns OK; no braces)
sh test/run_gates.sh --build '<pattern>'           # the same, building the oracles they read first
sh test/build_oracles.sh --for --list '<pattern>'  # derive oracle names only
sh test/build_oracles.sh --for 'diff_compiler_*'   # oracle build: ~20 s from the tree's units, ~2 min whole
FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one <name>
```
- ⚠️ **[L-DERIVE-ONLY]** `--list` must come immediately after `--for`. Reversed, it silently
  BUILDS.
- **[L-SHARED-BOX]** The box is shared. ❌ No bare `sh test/run_gates.sh` or
  `FORCE=1 sh test/build_oracles.sh`.
- 🚨 **[L-FOREGROUND-CEILING]** preflight on `compiler/backend/*`, perf_scaling or engines can
  pass the 600s ceiling (`exit 143` is the ceiling, not a hang). Knobs: `PERF_N`,
  `ENGINE_JOBS`, `ONLY=<glob>`. Background it and poll.
  ⚠️ **[L-NO-FULL-NOT-FIXPOINT]** `PREFLIGHT_NO_FULL` doesn't skip a backend diff's fixpoint. **As a
  subagent, wait on a background job within your turn**, because its notification goes to
  your dispatcher.
- ⚠️ **[L-BLAST-RADIUS]** On `stdlib/*`, `compiler/support/*`, `compiler/entries/*`, preflight
  IS the full suite. Push and let CI run it. A full local run is justified only for backend,
  support or `core.mdk` changes, a same-subsystem merge, or a CI failure you can't reproduce.
- ⚠️ **[L-PREFLIGHT-IS-FILTER]** The merge queue is the authority. A narrowed shard can be green
  having run nothing. To check what actually ran:
  `gh api repos/MedakaLang/medaka/actions/runs/<id>/jobs --paginate --jq '.jobs[]|"\(.name)\t"+([.steps[]?|"\(.name)=\(.conclusion)"]|join(" | "))'`.
- **[L-PHANTOM-SKIP]** "phantom skip: oracle/binary not built" means nothing was built (it
  counts as FAILED), not a regression. 🚨 **[L-SELFPROC-CARVEOUT]** Except for
  `diff_compiler_selfproc` on a compiler-source change: build `check_all_main`,
  `eval_modules_main`, `eval_typed_modules_main` with `--build-one`, then require
  `sh test/diff_compiler_selfproc.sh` to say "N ok, 0 failing" ([T-LEGA-GOLDEN]).

### Gates
```sh
make test               # in-language suite (doctests, props, `test` blocks)
make gates              # full differential suite — CI's job, not yours
make docs-links         # every cited path exists
make agent-doc-symbols  # every backticked symbol in agent docs resolves
make docs-index         # regenerate docs/README.md (generated — never hand-edit)
```
- 🛠️ **[G-SKILL]** A gate is red, or you're adding one? Load the **`gates` skill**
  ([G-LIST], [G-PIN-DRAIN], [G-DRAIN-INVISIBLE], [G-PARALLELISM], authoring). Check
  `known-red` first.
- 🚨 **[G-MUST-FAIL]** `test/diff_compiler_must_fail.sh` has **inverted polarity**: each
  fixture pins an OPEN bug, so RED is healthy. Never delete or repoint a fixture to make it green.
- **[G-STALE-ORACLE]** `run_gates.sh` refuses stale oracles (`NO_STALE_CHECK=1` overrides).
- 🚨 **[G-GOLDEN-CAPTURE-UNGUARDED]** Golden capture and `--bless` have no staleness guard.
  After any merge or rebase, rebuild oracles before capturing ([WT-GOLDEN-ENSHRINES]).

### Pre-commit hook (`.githooks/pre-commit`)

*Dossier: `.claude/dossier/tooling.md`.* It runs over staged `.mdk`, excluding `test/`.
Reinstall: `cp .githooks/pre-commit "$(git rev-parse --git-common-dir)/hooks/pre-commit"`.
`--no-verify` bypasses it. With `medaka` unbuilt, it refuses (exit 1, #437); `MEDAKA=<path>` points it at a binary.
- **[H-FMT]** `medaka fmt --write <abs path>` then re-`git add` (bare `fmt` is read-only). The
  tree is not fully fmt-clean; to see the current set: `make fmt-clean-census`.
- **[H-LINT]** Run `medaka lint <file>` on what you touch: `medaka-lint.toml` gives it the hook's
  and CI's verdict. `medaka lint --changed [--since <rev>]` prints only what your change added,
  findings across files included. A `gated` rule may not fire; a `baselined` one may not pass its
  count. `--only`, `--disable` filter first, so they can hide a failure. Suppress with
  `-- lint-disable-next-line <rule>`. `--fix` bails on decls with interior comments. Rules:
  `medaka lint --list-rules`, never a hand copy. New rule: `add-lint-rule` skill.
- **[H-SNAPSHOT]** Check only: `make snapshot-check`. Bless with
  `sh test/snapshot_bless.sh --bless <file>` and stage `test/snapshots/`.
  **[H-SNAPSHOT-NEW]** For a new source file use `--new` (suite-wide), then re-run the check.
  **[H-SNAPSHOT-UNSTAGED]** It reads the working tree. **[H-DEFER]**
  `PRECOMMIT_SNAPSHOT_DEFER=1 git commit` skips the snapshot check only.
  🚨 **[H-DEFER-VS-GUARD]** Bless and stage goldens LAST.
- **[H-REGISTER-UNSTAGED]** Lint (check 2) reads the working tree: `git add` every edit before committing. CI twin `test/diff_compiler_lint_baseline.sh` is authoritative.
- **[H-LEXTOK]** Stale `.lextok.golden` → `sh test/capture_goldens.sh --frozen lextok`.
- **[H-LINT-BASELINE]** / **[H-COMMENT-REGISTER]** Per-file count ratchets that may only fall;
  the comment register is the `rule-comment-*` rules. Regenerate with
  `sh test/diff_compiler_lint_baseline.sh --write`, never by hand.
- **[H-EDIT-CHECK]** A Claude Code session checks each `.mdk` file after an Edit or Write of
  it, in the background (`.claude/hooks/check-after-edit.py`: the file and its imports, by its
  checkout's `./medaka`). Errors arrive as a reminder; silence means none, or no built binary.
  Dependents are not checked: `./medaka check --changed`. Off: `MEDAKA_NO_EDIT_CHECK=1`.
- **[H-EMOJI-SHOUT]** A commit may not ADD a 🚨/⚠️/🔒 line, or a run of 3+ ALL-CAPS words, to a
  `.mdk` comment (check 6 lints HEAD vs staged). Rewriting a sigil line counts as adding one.

### Debugging

🛠️ **[D-SKILL]** Load **`debug-pipeline`** for probes ([D-CHECK-JSON], [D-TYPES-FLAG],
[D-CORE-IR-TYPED], [D-CORE-IR-TRAP], [D-KEEP-IR], [D-EMITTER-CLI]) and the two-arm recipe
([D-TWO-ARM], [D-TWO-ARM-RUNTIME]). Silent traps:
- **[D-RUN-VS-BUILD]** `run` and `build` share the typechecker, so their agreeing is not
  corroboration.
- ⚠️ **[D-GATE-OVERRIDE]** Some gates hardcode their binary, so a two-arm run reports
  "identical". Derive which ones take an override (`debug-pipeline`).
- ⚠️ **[D-CHECK-STORE]** `medaka check <file>` serves modules an earlier check found clean
  (`~/.cache/medaka/check`). Timing or profiling `check`: `MEDAKA_NO_CHECK_STORE=1`
  (`docs/ops/TOOLING-REFERENCE.md` § The check store).
- 🚨 **[D-BUILD-PIPE]** `medaka build`'s exit code doesn't survive a pipe. Redirect to a file,
  read `$?`, then read the file.
- 🚨 **[D-TWO-ARM-STDLIB]** A binary resolves stdlib from `exeDir`, not cwd. For a `stdlib/*`
  target, give each arm its own tree or its own `MEDAKA_ROOT`.

Writing a diagnostic: `compiler/ERROR-QUALITY.md` + `compiler/DIAGNOSTIC-CODES-DESIGN.md`.

## The website — <https://medaka-lang.dev>

*Dossier: `.claude/dossier/website.md`; procedure: `playground/README.md` § Deploying.* The
playground is the site: static Cloudflare Pages, compiler in WasmGC. Deploy:
`bash playground/deploy_cloudflare.sh`.
- 🚨 **[WEB-PREVIEW-SILENT]** The deploy must pass `--branch`. Without it, it publishes a
  preview and exits 0. Verify the origin:
  `curl -sS -o /dev/null -w '%{http_code}\n' https://medaka-lang.dev/dist/array.mdk`.
- 🚨 **[WEB-SITE-FILE-LIST]** `build_site.sh` copies an explicit file list. Keep its
  fail-closed check against `main.js`.
- 🚨 **[WEB-STALE-DIST]** It ships whatever `playground/dist/` holds. Before deploying: run
  `bash playground/build_playground_wasm.sh`, `rm -rf playground/site`, deploy, then compile
  a probe against the live wasm.
- 🚨 **[WEB-EDGE-STALE-HEADERS]** A `playground/_headers` change for a file whose bytes did
  not change is not served: the edge revalidates (304) and keeps the headers it cached, and a
  COEP page then refuses an un-headered worker with an empty console and no error. After a
  deploy, run a real program on the live origin, not just `curl -sI`:
  `node test/visitor_battery/tools/browser_battery.mjs https://medaka-lang.dev/ <out-dir> 01_`
  and read the console text (the battery's `ok` only means Run re-enabled).
- ⚠️ **[WEB-OG-ABSOLUTE]** `og:image` is absolute, so preview origins show no card. That's
  expected.
- ⚠️ **[WEB-SH-IS-A-GATE]** preflight executes any new `.sh` under `playground/` unless it is
  listed in `test/CI-COVERAGE-TOOLS.txt`. Unlisted, it once ran a live deploy.

## Traps

*Dossier: `.claude/dossier/traps.md`.*

- ⚠️ **[T-EMITTER-BENCH]** Measuring an emitter change? Read `benchmark-emitter` first.
  Rebuild twice with `FORCE_EMITTER_REBUILD=1 make medaka`; run `test/refresh_seed.sh` twice
  after a codegen change.
- ⚠️ **[T-PERF-HUNT]** Slow stage or red `perf_scaling`: read `perf-hunt` and profile
  **allocation**. `whenL False (expensiveCall …)` still evaluates its argument.
- **[T-PERF-REPORT]** New measurements and dead ends use an independent report directory:
  [filing guide](archive/perf/README.md). List: `rg --files archive/perf -g REPORT.md`.
- ⚠️ **[T-DISPATCH-LOADER]** A dispatch bug that shows only via the loader is usually the
  EVAL DRIVER. Regressions go in the `eval_modules_fixtures` rows of
  `test/diff_compiler_eval_test.mdk`.
- ⚠️ **[T-EVAL-LOCKSTEP]** `evalModulesWith` and `cevalModules` are parallel drivers; fix both.
  Cross-module tables key per module, never by bare name.
- 🚨 **[T-GLOBAL-TABLE]** For a new global table or AST ctor, add a fixture showing that
  unrelated code still behaves. Audit every `_ =>` arm. Key tables by scope (`<iface>@<slot>`).
- ⚠️ **[T-FIXTURE-LINES]** Goldens pin `file:LINE:COL`, so keep fixture edits
  line-count-neutral or re-derive the golden.
- ⚠️ **[T-PERRUN-COMMENTS]** #829: after `fmt --write` on a comment-bearing record decl, diff
  the result by eye.
- ⚠️ **[T-COMMENT-REGISTER]** A comment states a constraint the code can't show. No history,
  PR litigation or emoji shouts in source. An issue number points at a live constraint; a
  provenance tag is a finding. A relocation pointer names a repo-relative path. Rubric:
  `docs/design/STYLE-RUBRIC.md`. Census: `make comment-census`.
- ⚠️ **[T-SHARED-CORPUS]** Adding, moving or deleting a fixture enrols you in every gate that
  reads that directory. Enumerate them all (`test/wasm/*.sh` included).
- ⚠️ **[T-SNAPSHOT-SELF]** Compiler source is in the snapshot corpus; bless it in the same PR
  with `sh test/snapshot_bless.sh --bless <path>`.
- ⚠️ **[T-LEGA-GOLDEN]** A top-level-binding change in a LEG A module
  (the `MODULES` list in `test/capture_goldens.sh`) moves
  `test/selfproc_goldens/legA/<module>.golden`. Re-capture with
  `sh test/capture_goldens.sh --frozen selfproc_legA`; the diff must be additive-only.
- 🚨 **[T-LEGA-REBASE]** A rebase silently blends the LEG A golden. Never hand-resolve; re-derive:
  ```sh
  BASE=$(git rev-parse origin/main); git checkout "$BASE" -- test/selfproc_goldens/legA test/snapshots
  make -C "$PWD" medaka && sh test/capture_goldens.sh --frozen selfproc_legA
  sh test/snapshot_bless.sh --bless <moved source file>; git diff -- test/selfproc_goldens/legA test/snapshots  # additive-only
  ```
- **[T-STDLIB-IMPORT]** Default to the stdlib; a compiler-private twin needs a measured penalty
  (Ir, not wall) cited in its suppression. Never `.*`-import two modules with colliding names.
- **[T-TUPLES]** Tuples are `__tupleN__`-headed `TApp` spines, not `TTuple` (`archive/design/TUPLE-TYPE-CONSTRUCTOR-DESIGN.md`).
- **[T-ERRORS-ACCUM]** Errors accumulate in `compiler/driver/diagnostics.mdk`. No early exits.
- **[T-MAIN-ZERO-ARG]** `main = …` is a value; `main () = …` is an error on `run`/`build`.
  `main = 1 + 2` is a valid probe.
- **[T-LAMBDA]** Multi-arg lambdas are `x y => body`.
- **[T-PRELUDE-DICT]** Only the typed pipeline dict-passes the prelude. Untyped eval is "first
  impl wins", so `pure` needs types.
- **[T-GUARDS]** Match guards and `Pat <- e` guards lower natively (`compiler/EMITTER-GAPS.md`).
- **[T-WORKTREE-PATHS]** In a worktree, always use absolute paths.
  **[T-WORKTREE-REFS]** `.git` is shared, so pin `BASE=$(git rev-parse HEAD)` at task start
  (`.claude/workstreams/HARNESS.md` H-2).
- **[T-LAYOUT-SPEC]** `docs/spec/LAYOUT-SEMANTICS.md` is layout ground truth. A token stream
  the parser can't consume is a parser bug.
- **[T-PHASES]** Open phases are in `PLAN.md`; completed 1–97 are in `archive/PLAN-ARCHIVE.md`.

## Language, tests, skills, docs

- **[DG-IDIOMS]** Use idioms where they read better: sections `(+ 1)`, `(2 * _)`, `|>`,
  `[lo..=hi]`, `{ r | f = v }`. Unary `!` is Ref-deref; `not` negates.
- ⚠️ **[DG-REMOVED]** `function`, `let mut`, backtick infix, `record`, let-else, named impls,
  `default impl` and `@Name` are hard parse errors. let-else gives a generic "unexpected
  `else`". Full table: `docs/spec/SYNTAX.md` § "Removed — do not use".
- 🚨 **[SC-SCRIPT]** A throwaway script (an edit of files, a census, a report from JSON or
  `git`) is written in Medaka: load **`medaka-script`**. Throwaway Python (`python3 -c`, a Python
  heredoc, a scratch `.py`) is refused by a hook, and a shell heredoc is not the way round it.
  Python is only for what Medaka cannot do, and the script then says so on a line
  `# python-because: <what Medaka cannot do here>`; the reasons are read. An edit is one call:
  ```sh
  ./medaka run - <<'EOF'
  import fs.{editFile}
  import string.{replaceEach}

  main = resultOrPanic "edit" (editFile "docs/spec/SYNTAX.md" (replaceEach [(r#"old"#, r#"new"#)]))
  EOF
  ```
  Each old text must be there once, else nothing is written and the error says where it nearly
  is; where a heredoc is refused, the program is a file, `./medaka run <abs>.mdk`. One that
  reads and reports is a `.mdk` file in the scratchpad:
  `./medaka run --policy scripts/agent/read.toml <abs>.mdk` holds it to reading files and
  starting `git`; one that needs more runs under a copy with the lines added.
- 🛠️ **[WT-VEHICLE]** Before writing a test, load **`write-tests`** to pick the vehicle. The
  default is native: a doctest, `prop`, or `test` in a `*_test.mdk`. A shell gate needs a
  `shell-because:` header. 🛠️ **[WT-SKILL]** Then load **`gates`** for authoring ([WT-STEPS],
  [WT-DASH-PRINTF], [WT-TIMEOUT], [WT-AWK-INTERVAL]).
- 🚨 **[WT-GOLDEN-ENSHRINES]** A golden records what the engine DID. Decide the correct answer
  from semantics before `CAPTURE=1`/`--bless`.
- **[SK-TABLE]** Match the task to a `.claude/skills/` playbook before planning
  (`.claude/hooks/skill-triage.py` nudges this). Each skill's description says when it applies.
  ⚠️ **[SK-HARDEN-NARROW]** A `type_error` that also threads through
  resolve/eval/desugar/AST is **add-language-feature**, not **harden-typechecker**
  (`.claude/workstreams/TYPECHECK.md`).
- **[DOC-INDEX]** `docs/README.md` is the generated doc index. Most used: `docs/spec/SYNTAX.md`
  (ground truth for syntax), `docs/spec/language-design.md` (may describe unimplemented
  features), `compiler/BOOTSTRAP.md`, `compiler/EMITTER-GAPS.md`,
  `archive/design/STAGE2-DESIGN.md`, `compiler/RUNTIME-DESIGN.md`, `compiler/PERF-RESULTS.md`.
