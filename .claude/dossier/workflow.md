## [W-PR-FLOW] Every change goes through a PR

No further narrative beyond the rule itself — kept in full in AGENTS.md.

## [W-PR-HELPER] Prefer `scripts/pr.sh`

Hand-rolled `gh` writes and `gh pr merge` exit codes carry no signal for the shapes #1212/#1213
record. The raw commands remain documented in AGENTS.md because the failure explanation still
matters; the helper just makes the verified-correct sequence one command instead of a
hand-rebuilt ritual.

## [W-PR-WAIT] One waiter, not a poll per incident

Through 2026-10, waiting on a PR was taught as a set of hand-built `Monitor`/until-loop recipes.
Each recipe was patched after the incident it missed:
- "alarm on the first fail, not all-terminal" (#630)
- "a merge watcher must also watch CI-red-while-OPEN"
- "`gh pr checks` exits nonzero on pending, so `|| continue` swallows red"
- "a conflicting PR reports no checks, which reads as pending"
- "a two-call state read fakes a bounce" (#1393)
- "a dequeue can be a real queue failure or a spontaneous lapse; read the merge_group run"

Agents sometimes used `pr.sh watch`, which then watched only check-runs until all were
terminal. They sometimes rebuilt a recipe from memory, and each rebuild dropped a different
clause.

`pr.sh watch|land` (2026-10-22) folds every clause into one loop over one GraphQL read, with a
distinct exit code per event. The rule is now "use the waiter", not "remember six clauses". A
recipe that is not written down cannot be half-remembered. The PreToolUse hook
`.claude/hooks/pr-wait-guard.py` denies a Bash/Monitor command that loops, sleeps or `--watch`es
over a PR-state read. One-shot reads pass, and `PR_WAIT_OK=1` is the escape hatch.

## [W-REQUIRED-CHECKS] Deriving required checks

The `…/branches/main/protection…` endpoint 404s with `"Branch not protected"`, which reads
exactly like "nothing is required here" — it does NOT mean that; required checks live in a
repo RULESET instead. That single 404 is also the reason `git push origin main` fails with a
*rules* message (`GH013`) rather than a permissions one — the two facts share one root cause
(rulesets vs classic branch protection).

This section used to claim "Ten" required checks while `wasm` was already required (#597) —
wrong count, silently stale. The 404 above misled `ci.yml` (x2) and this file into treating
`wasm` as advisory for two days while it was actually required, and it misrouted #597's whole
design.

`diff_compiler_ci_shard_coverage.sh`'s input is the whole TREE, not `test/` — a `.sh` added
anywhere (even under `.claude/`, as a repro harness once was) trips the "matches no shard"
check, per the measured 2026-08-14 incident where exactly that reddened `gates (tools)`.

## [W-SHARD-COST] Three generations of wrong shard-cost rankings

Shards are scheduled by cost, not theme. This paragraph's cost ranking has been wrong **three
times**, each time in a way that misrouted real work:

1. `~5.8 min` for `engines` rotted when that shard was given the whole runner (`full_cores`,
   `ci.yml`) and misrouted #597's design.
2. The replacement claim — *"`gates (types)` was the pole and `engines` the cheapest heavy
   shard"*, sourced from three July 2026 runs — was measurably false by 2026-08-13. A Stage B
   orchestrator repeated it out of this file into an implementer's brief instead of running the
   derivation command.
3. Measured on two consecutive green `merge_group` runs (`31655422530`, `31653614351`):
   **`engines` is the POLE (373s/364s) and `eval` the CHEAPEST (149s/151s)**; `types` 322/324 ·
   `frontend` 289/291 · `tools` 202/213 · `sqlite` 185/191 · `backend` 165/160.

Those numbers are recorded here to show the ranking INVERTED across generations, not for reuse
anywhere — a ranking is an encoded fact with no derivation and no expiry. AGENTS.md keeps only
the derivation command, never a number.

## [W-MODULE-BLIND] A call-site-free module is invisible to every gate

`compiler/types/registry.mdk` (Stage A-2 unit A-2.0, #1111) landed with zero call sites —
by design, since it is the substrate a *later* unit re-keys onto — and that had a hazard
nobody had priced: a module outside every entry's import closure is invisible to `make
medaka`, to `make check-self`, and to `test/typecheck_compiler_source.sh` (pass 1 walks
`compiler/driver/medaka_cli.mdk`, pass 2 covers `compiler/entries/*.mdk`; a substrate
module sitting in neither is in NO GATE). The original header answered the composite-key
hazard with doctests, and NOTHING RAN THEM.

MEASURED 2026-08-03: with `regSize (Registry m) = "not an int"` injected into the file,
`./medaka check compiler/driver/medaka_cli.mdk` exited 0 and `make check-self` printed
PASS — a wrong answer, in a file with ~90 doctest assertions, caught by zero required
checks. The fix: the Makefile's `test:` target now names the module explicitly, since
`medaka test <file>` typechecks the file before running its doctests, putting both the
types and the assertions inside the required `inlang` check (`make test`). Every later
A-2 unit inherits this hazard — a unit that lands a call-site-free module and forgets its
Makefile line has shipped unverified code with every gate green.

## [W-SOUNDNESS] Why `soundness` exists

A compiler with unbound constructors once shipped to `main` with every gate green, because
`make medaka` does not gate on type errors and no gate shard catches an ill-typed compiler.
`soundness` (`typecheck_compiler_source.sh` + the self-compile fixpoint + doc gates) is the only
required check that would have caught it.

## [W-MERGE-QUEUE] The merge-queue crash incident

Live since 2026-07-13. Two green branches merged cleanly into a **crashing** tree: git
auto-merged a break it could not see — one branch had added a caller into machinery the other
was re-signing, on different lines, so no conflict marker ever appeared. This is why the queue
(which tests the PR merged onto current `main` plus everything queued ahead of it) is the real
authority on gate coverage, not the `pull_request` run in isolation.

"Strict" mode is OFF and `update-branch` kicks are obsolete — the queue handles staleness. If a
doc tells you to babysit a `BEHIND` branch, that doc is stale.

## [W-MERGE-EXIT-CODE] Opposite exit codes, both successes

`gh pr merge --auto --merge` prints `! The merge strategy for main is set by the merge queue` on
success — but its exit code carries no signal either way. Observed on two separate successful
calls: one exited **1** (an orchestrator read that as a failed action, re-ran the command, and
got back "already queued to merge" for the PR it had just declared failed); another exited **0**
(auto-merge armed, PR not yet queue-eligible because required checks were still running). Same
warning both times, opposite exit codes, both successes.

`autoMergeRequest` reads `null` while queued, indistinguishable from "never armed" — that field
is not the signal to check either; `isInMergeQueue` via GraphQL is.

This repo has hit both directions in one session: a tool reporting *success* while nothing
happened (a silently no-op'd `gh` write, a blanked message body), and here a tool reporting
*failure* while the action happened. The fix for both is the same: verify the resulting state,
not the return code.

## [W-BACKLOG] Backlog queries

No further narrative beyond the four `gh issue list` commands — kept in full in AGENTS.md.

## [W-SEVERITY] Severity ladder

No further narrative — the four-rung ladder (`S0`→`S1`→`S2`→`S3`) is a map, kept in full in
AGENTS.md.

## [W-EFFECT-CLAIM] Where the effect claim stops

Val, 2026-12-26. Between 2026-12-18 and 2026-12-26 the effects work moved from the checker into
the operating system: `runtime/medaka_rt.c` grew from 7,092 to 11,537 lines, the threat-model
page from nothing to 786, and each independent review of a kernel-profile or runtime change
found a fault. The cause is that the effects design assumes a host that hands a program its
capabilities, and a native process is handed everything; holding what a started program does is
an operating-system sandbox's claim, with no end. She chose to draw the claim at what a program
asks its runtime for, keep the Linux kernel profile on as a backstop outside the claim with its
scope frozen, and try held directories for the runtime's own file check. The decision, its
evidence, the table of which finding is a hole, and what was passed over are in
`docs/design/HOST-AUTHORITY-DESIGN.md` §13.

## [W-QUIETER] Three quieter-is-worse case studies

Three instances in one session (2026-07-24/25), each caught by a reviewer noticing rather than
by any gate:

- **#1072** — a fix replaced an `unreachable` crash with a **wrong answer at exit 0**. Strictly
  worse: it removed the only loud signal that shape ever produced.
- **PR #1007** (fixing #1002) — an index fix turned *"returns nothing, so the rename driver
  refuses"* into *"returns a confidently wrong edit set the driver applies."*
- **PR #996** — the same transition, one PR earlier, in the same subsystem.

Applying the reviewer's question ("does this fix turn a path that returned NOTHING into one that
returns SOMETHING?") to a green PR caught a language regression before it merged.

## [W-VERIFIED-VS-REPRO] Six already-fixed entries

When the backlog was re-derived against the binary on 2026-07-14, six entries were already
fixed — including two "silent build miscompiles", a duplicate-definition segfault, and a
`newtype` bug billed as "the best value-to-risk item on the board".

## [W-CODEX-WAITS]

On 2026-09-19, transcript accounting for Codex sprints #3178 and #3183 found
that responses issuing agent waits, process polls, or outer-tool waits carried
48% and 37% of their input tokens. Most input was cached; these are activity
shares, not subscription-charge measurements or promised savings. A single
agent wait does not itself consume repeated model responses while suspended.

Bounded nested-agent experiments on Codex CLI 0.155.0, using fresh Terra/high
contexts, separated three mechanisms:

- An orchestrator launched an implementer running `sleep 125` and issued one
  180,000 ms `wait_agent`. Child completion woke it before timeout, with no
  intermediate orchestrator inference. This establishes tool capability;
  it does not override a host instruction limiting waits to 60,000 ms.
- A second orchestrator launched the same task, then ended its turn. Its
  child completed, but no new orchestrator turn appeared during the observed
  interval (at least 46 seconds after child completion). Ending a turn is
  not an established suspend/resume protocol.
- Each worker made two 60,000 ms process polls inside `functions.exec`.
  The outer calls yielded after their default 30,000 ms, adding two
  `functions.wait` calls. A process handle and a running-cell handle represent
  different pending operations; waiting on the latter must finish before
  polling the former again.

A matched 95-second experiment printed `PROGRESS` after 20 seconds and exited
7 after another 75. Both workers used an initial 1,000 ms exec yield and
55,000 ms process polls. The control left the outer yield at its default;
the treatment used a 60,000 ms outer yield. Both preserved the output and
exit 7, with two process polls each; the control needed one extra cell wait,
the treatment none. Their orchestrator handled one normal timeout, two
nonterminal progress wakes and two final wakes without mistaking progress
for completion. Total worker responses were nevertheless seven in each arm:
the treatment sent a redundant final message before its final reply, spending
the saved response. This is why the adapter also avoids duplicate hand-backs.

A silent 70-second repeat exposed a correctness trap in the control. Its
outer cell returned `Script completed`, but the enclosed result still carried
process session 35348 and no `exit_code`. The worker nevertheless reported
exit 0 and ended its turn before the sleep finished. That arm is invalid as a
cost comparison. The aligned arm observed exit 0 explicitly and used no cell
wait. Require the process's terminal result, not the wrapper's completion
banner. The process subsequently ended naturally; it was not left running.

A fresh orchestrator/worker pair then read the proposed adapter rather than
receiving its numeric recipe in the prompt. For `sleep 95`, the worker used
the 30,000 ms initial yield, two process polls, and zero cell waits. The
orchestrator used two 60,000 ms waits (one timeout, one completion).

An independent fresh Astra session verified the configurable part: a
per-invocation `developer_instructions` override allowing 180-second idle
waits and exempting idle heartbeat updates was received, and a nested
`sleep 75` probe used one 180,000 ms orchestrator wait that returned on child
completion. This is an instruction override, not a timeout configuration key;
it changes neither sandbox policy nor permission requirements. The saved
user-config version was then checked separately, preserving all prior values.
With that saved configuration (no per-invocation instruction override), a fresh
Astra orchestrator and one fresh implementer read the adapter and ran
`sleep 105`. The orchestrator used one 180,000 ms wait; the worker used a
30,000 ms initial yield and one process poll inside an explicitly extended
outer call, with zero cell waits and an observed process exit 0. One terminal
report reached the orchestrator. This verifies the saved setting in a new
session, not retroactive changes to an already-running session's instructions.

To repeat the mechanism check after a harness upgrade, start a fresh
orchestrator that launches two fresh implementers. Run the same harmless
timed command in both arms with the same process-poll duration; vary only the
outer execution yield (default versus longer than the inner wait). Preserve
the structured results. Count increasing `token_count` cumulative totals
once per thread, not every repeated usage event; cached input and reasoning
are subsets of input and output. Compare outer cell waits, actual terminal
status, and final-report delivery as well as token totals. Do not add status
pings or duplicate final messages to either arm. Separately test progress and
failure so a cheaper wait cannot silently lose either.

The operating instructions are in [.codex/SPRINT.md](../../.codex/SPRINT.md).
These probes do not establish savings for a full sprint, cross-model behavior,
or process cancellation. Keep the next real sprint's transcript as the
workload-level check; do not turn timing-sensitive model calls into a compiler
CI gate.

The same instruction revision makes Codex implementation tiers depend on
remaining reasoning, not severity or file count. A fresh read-only model-choice
probe selected Terra for a settled six-consumer S0 remedy, an existing-pattern
CLI flag, and a representation change whose design was already settled; Sol
for an unresolved coherence rule. It rejected upgrading for a permissions
failure and retained the Sol end reviewer. This checks instruction uptake,
not Terra's implementation quality on those hypothetical packets.

The next real sprint, #3217 (`one-checking-mode`, 2026-09-19–20), used 1,147
coding responses and 142.25M input tokens versus 2,718/333.72M and
2,167/283.38M in the earlier runs. Sol's input share fell to 21.9%, and
wait/poll-associated input to 19.8%. At the same standard token rates the
execution cost proxy was 66–68% lower; different workloads prevent attributing
all of that to the instruction change. Planning and automatic approval reviews
are excluded from those comparisons, as before.

Two instruction gaps survived. Fresh custom-role workers received their own
`developer_instructions`, without the saved user-level idle override, and
correctly fell back to one-minute waits; the generic-child probe had missed
this. After compaction, the orchestrator omitted outer-yield pragmas and used
full-history forks for its final two dispatches. The adapter's Resume checkpoint
and role-level policy address those distinct paths.

Five packet amendments and three S4 threads also exposed omitted direct
consumers; the end-review fix used Sol with only "compiler state loss" as its
justification. Packet ownership now includes direct reference consumers without
expanding the acceptance ceiling, and the repair tier must follow the same
remaining-reasoning rubric as planned slices. An explicit corrected-packet
assignment after REFUSED can resume a worker; chat-only mid-task scope changes
remain unlicensed. CI scheduling and the Sol end reviewer are unchanged.

Validation of this follow-up used the actual fresh custom roles, not generic
substitutes: Terra/high `sprint_implementer` ran `sleep 105`, and Sol/high
`sprint_reviewer` ran the same sleep followed by exit 7. Both received the
role-level idle override, used 30-second initial yields and one 170-second poll
inside a 180-second outer call, needed zero cell waits, and observed the real
exit codes (0 and 7). The compiler MCP server was disabled only for this
read-only harness probe. An independent instruction probe also selected the
correct repair tiers, distinguished informal amendments from post-refusal
reassignments, and resumed a hypothetical outer cell before its process. This
does not prove real post-compaction retention; the next sprint tests that.

## [W-REQUIRED-CHECKS] / [W-SHARD-DERIVED] / [W-MODULE-BLIND] / [W-SHARD-NEUTRAL] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

**[W-REQUIRED-CHECKS] Required checks live in a repo RULESET, not classic branch protection.**
🚨 **NOT `…/branches/main/protection…` — that endpoint 404s `"Branch not protected"`, which
reads exactly like "nothing is required here".** (Same rules engine is why `git push origin
main` fails with `GH013`.) Derive the current set, never trust a list in this file:
```sh
gh api repos/MedakaLang/medaka/rulesets --jq '.[]|select(.enforcement=="active")|.id' | while read -r id; do
  gh api "repos/MedakaLang/medaka/rulesets/$id" \
    --jq '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context'
done
```
🚨 **Adding ANY `.sh` anywhere in the tree — not just under `test/` — can redden a shard**
(`diff_compiler_ci_shard_coverage.sh`; a repro harness under `.claude/` has done it). A gate
not enrolled in `test/gates.toml` (with a `shard` field) SILENTLY NEVER RUNS — caught by
`medaka gate verify` (via `test/diff_compiler_gate_registry.sh`), which owns ENROLMENT;
`diff_compiler_ci_shard_coverage.sh` owns CI REACHABILITY of what is already enrolled. Enrol
it in `test/gates.toml`. ⚠️ **[W-SHARD-DERIVED] `shard` is a DERIVED OUTPUT, not a value you
choose** (#2178): the new entry needs SOME `shard` string because the schema requires one,
but `medaka gate balance` — not you — decides where it lands, from the measured costs in
`test/gate_cost_baseline.json`. A hand-edited `shard` reds the REQUIRED `ci-gen-drift`
context, and it reds even if you also ran `make gen-ci` to keep `ci.yml` consistent with it.
🚨 A brand-new gate has NO row yet in the cost baseline, so `medaka gate balance` HARD-
REFUSES to run in the same commit that adds it. ⚠️ **You cannot defer this: `ci-gen-drift`
is a REQUIRED context and its script runs `medaka gate balance --check`
(`test/diff_compiler_ci_gen_drift.sh:80`), so the refusal reds a required check and the PR
cannot merge** — "enrol now, discharge in a follow-up" is not available, and three sprints
lost a cycle discovering that. Derive the required set rather than trusting this list
([W-REQUIRED-CHECKS]) — `gate-balance` and `gate-budget` included; this file states no
membership for either, because its own rule forbids the list. What is durable is the
CONSEQUENCE: a brand-new gate reds `medaka gate budget` clause (a) as well, alongside this
same `ci-gen-drift` red, and the clause-(a) message names both. The acknowledgment is a
`Gate-Budget-Override: uncosted:<name>` trailer, carried until the nightly ingest prices it.
The discharge, before merge: enrol with a
guessed `shard`, get a real cost sample, then `medaka gate balance && make gen-ci` and
commit both. Two traps in getting that sample, each paid for twice: a guessed `shard` can
name a CLOSED packing row the balancer can never assign into (read the refusal text and
repoint to an open row), and `gh workflow run ci.yml --ref <branch>` yields a run whose
overall conclusion is `failure` — precisely because the new gate is unbalanced — which
`test/gate_cost_collect.sh`'s success-only filter then refuses to ingest even though the
timing shards each succeeded. Download the shard's timing artifact and run
`test/gate_cost_ingest.sh` on it directly. (#2602 tracks fixing both.) Registration rules, the `test/CI-COVERAGE-EXCEPTIONS.txt`
escape hatch, and `[W-SHARD-COST]` (shards are filled by cost, never by theme): the `gates`
skill. 🚨 **[W-MODULE-BLIND] A module outside every entry's import closure is invisible to
`make medaka`, `make check-self`, and `test/typecheck_compiler_source.sh`** — none of those
walk it, so a defect injected into it is caught by nothing (MEASURED, `compiler/types/
registry.mdk`: the Makefile's `test:` target now names such a module explicitly, since
`medaka test <file>` typechecks the file before running its doctests). Full incident:
`.claude/dossier/workflow.md`. ⚠️ **[W-SHARD-NEUTRAL] The eight executor rows are named `gates_1`…`gates_8` and mean
nothing** (#2178, 2026-08-30) — a row name cannot describe its contents, so it is not allowed
to try. The thematic names (`gates (frontend)`, `gates (sqlite)`, …) are RETIRED; a doc or
comment that still names one is describing the pre-rename tree. What a failure was ABOUT comes
from the registry's `area` field, which the `gates` job surfaces in its annotations and job
summary — read the area, not the row.

## [W-PROJECT-BY-MANIFEST] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

⚠️ **[W-PROJECT-BY-MANIFEST] A directory with a `medaka.toml` outside `compiler/` and
`test/` IS a project, and CI knows it by that manifest — not by anyone remembering.** Such
a project needs a floor gate under `<project>/test/` (a `pattern:` matching no gate is a
hard `::error::`, so the gate must exist before the enrolment does), a `shard` field in
`test/gates.toml` (any row name — `medaka gate balance` then `make gen-ci` derive the real
placement and the matrix; see `[W-SHARD-DERIVED]`), and nothing at all in `test/preflight.sh` — preflight's generic arm
derives the project set from `git ls-files '*medaka.toml'` and maps any changed path under
`<project>/` to `<project>/test/*` on its own. All three legs are re-derived and compared on
every run by `test/diff_compiler_project_enrolment.sh`, so enrolment drift reds a gate rather
than going quiet. ⚠️ **An unenrolled project is not merely untested — an UNMAPPED non-prose
path widens every PR run to the FULL suite** ([W-THIRD-CONSUMER]), so the map gap costs the
most expensive possible answer while proving nothing. `demo/` and `playground/` have no
manifest and are NOT projects; the rows of test/gates.toml that read them name them.

## [W-GH-WRITE-VERIFY] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

🚨 **[W-GH-WRITE-VERIFY] A `gh` write can report success while writing nothing — always read
the result back, never the exit code.** Three concrete traps beyond [W-MERGE-EXIT-CODE], the
first two both hit in one session (#1212):
  - `gh pr edit --body-file <f>` silently no-opped on Debian's gh 2.46 (a Projects-classic
    deprecation error): the body was unchanged and the command exited 0. On gh 2.101 (the box's
    gh since 2026-09-29, [B-ENV]) the same write lands with a clean stderr, but still verify by
    re-reading the body, not the exit code. Workaround: `gh api -X PATCH repos/OWNER/REPO/pulls/N -F body=@file`.
  - **`-f body=@file` does NOT expand `@file`** — it writes the four literal characters `@file`
    as the body. Only `-F` expands `@file` into the file's contents. This is the workaround for
    the bullet above, so routing around one bug lands directly in the other.
  - **`gh issue edit --body-file <f>` REPLACES THE WHOLE BODY** — using it to append silently
    CLOBBERS prior content. Not a no-op and not a literal-string bug — it succeeds and destroys
    (#1824). For an append: read the existing body first (`gh issue view N --json body -q
    .body`), concatenate the new content locally, then write the full combined result back —
    never `--body-file` with just the new fragment. A `-q .body` / `--jq .body` read appends
    one trailing newline that is not in the body, so a read-then-write round trip grows it by a
    byte. Strip it (`head -c -1`) before comparing or writing back.

## [W-QUEUE-FROZEN] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

⚠️ **[W-QUEUE-FROZEN] Once a PR is enqueued, treat its branch as frozen.** The queue merges the
branch as it stood at enqueue time — a commit pushed afterward can be left behind, landing on
the branch but not in what actually reaches `main` (#1213). Need a change after enqueue? Dequeue
first, or land it as a follow-up PR. Checking `origin/<branch>` is NOT sufficient once queued —
verify against `main` itself:
```sh
git merge-base --is-ancestor <sha> origin/main && echo "on main" || echo "NOT on main"
```
Same trap, adjacent: a stale check-run in `statusCheckRollup` looks identical to a fresh one.
Discriminate by `started_at` vs. your push time, not by conclusion alone:
```sh
gh api repos/MedakaLang/medaka/commits/$SHA/check-runs --jq '.check_runs[]|"\(.name) \(.conclusion) \(.started_at)"'
```
