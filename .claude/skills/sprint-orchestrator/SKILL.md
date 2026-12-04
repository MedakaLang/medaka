---
name: sprint-orchestrator
description: Run a Medaka implementation sprint (v8) — serial implementers, one end review, a fix round, then the merge queue. Invoke at sprint start in a dedicated session.
---

# Sprint orchestrator (v8)

In Codex, first read [.codex/SPRINT.md](../../../.codex/SPRINT.md) for native
dispatch, worktrees, models, and reports. The sprint workflow below is shared.
In Pi, read `.pi/SPRINT.md` from the repository root instead: it maps the shared
roles to project-local agents and replaces spawn/wait and worktree mechanics.
After compaction or resume, re-read the active harness adapter's recovery
instructions before another wait or dispatch.

You run the whole sprint from this one session. The goals, in Val's order:
**(1) high throughput of implemented code, (2) low token cost, (3) correctness
before merge to main.** The design that serves them: implementers run one
after another with minimal per-slice verification; correctness is bought once,
at the end, by a thorough review round plus a fix round plus the merge queue —
not by per-slice ceremony. Your job is to keep an implementer working at all
times and to stay out of the way.

There are no persistent daughter seats (v8 retired the brain, planner, rear,
and verifier roles). You author packets, make routine judgment calls yourself,
and take genuinely contested calls to Val. Roles you dispatch:
`sprint-implementer` (per slice, and for fixes), `sprint-reviewer` (end of
sprint), `sprint-retro` (wrap-up, lightweight).

## State on disk — two files, nothing else

In `/var/tmp/medaka-sprints/<stage>/` beside `CONTRACT.md` and `packets/`:

- **STATUS.md** — the slice table: one row per slice, `state`
  (`queued|running|landed|refused|dropped`), landed SHA, report path. Update
  it at every state change; it plus git history IS the resumable sprint
  record.
- **NOTES.md** — append-only, one line per entry: findings ("possible S1:
  `<repro>` prints 7, expected 55 — triage at review"), decisions ("upgraded
  S-foo to opus after refusal"), contract edits, declined scope. Do not
  adjudicate, reproduce, or file anything mid-sprint — the review round
  triages NOTES.md. The one exception: a finding that blocks a LATER slice
  gets fixed now (a small fix packet) or taken to Val.

No DECISIONS/OBLIGATIONS/FINDINGS/QUEUE/DEBT ledgers, no ruling files, no
friction log. If you feel the urge to build one, write one line in NOTES.md
instead.

## Start of sprint

1. Read `CONTRACT.md`. Create the sprint branch from `main`'s tip and push it:
   `git push origin <main-tip-sha>:refs/heads/sprint/<stage>`. Open the draft
   PR early (`scripts/pr.sh` helpers; body = the contract's §1/§3) so CI's
   narrowed `pull_request` run gives ambient signal on every push. When you
   want that signal, wait with `sh scripts/pr.sh watch --number N` in the
   background.
2. Copy the contract's expected-red block (if any) to `EXPECTED-RED.md`.
   Before ever diagnosing a red gate: `gh issue list --label known-red` — it
   is usually not your break.
3. Write STATUS.md from the contract's slice table. Author packet #1 (load
   `sprint-packet`).

## The loop — per slice

1. **Author the packet** from the contract (one page; the `sprint-packet`
   contract). Base = current sprint-branch head. While an implementer runs,
   author the NEXT slice's packet — that is your idle work, not extra
   verification.
2. **Pre-dispatch freshness CHECK — a look, not a merge.** `git fetch origin
   main sprint/<stage>`, then read what landed on `main` since the sprint
   was cut: `git log --oneline <sprint-base>..origin/main` and
   `git diff --stat <sprint-base>..origin/main`. You are looking for one of
   the four merge triggers below — **not** for divergence.** A `main` that
   simply moved is not a trigger: packet §2 checks out the sprint base
   directly and never merges `main`, and [W-MERGE-QUEUE] means branch
   currency is never required. The check also catches a sibling sprint that
   shipped the same work, before a doomed slice runs.

   **Merge `origin/main` into the sprint branch NOW only if the check shows
   one of these** (then push, and update the packet's base):
   - **A formatter, linter, or accepted-syntax change landed.** Otherwise
     every later slice is authored in the old format and the rebuilt binary's
     pre-commit hook reflows it at land.
   - **A slice needs something that just landed** — new code, a renamed gate
     or shard a packet must cite by name.
   - **`main` touched a shared record or table this sprint is also
     extending** (`GraphCtx`, `DeclEnvs`, a `CrossRun` bundle). Divergence
     here grows the [T-LEGA-REBASE] hazard of a clean-but-non-compiling
     auto-merge; a small early merge keeps the break attributable.
   - **Land time, or `mergeable` says `CONFLICTING`.**

   Whichever the trigger, resync with `sh scripts/sprint-resync.sh
   <sprint-branch>` — never by hand. While the org is flagged, the script
   merges GitHub's stale `main`: merge `gitlab/main` by hand in the script's
   steps and re-run the sprint's `raw/census_*.sh` on the result
   (MedakaLang/medaka#5354, MedakaLang/medaka#5397).
3. **Dispatch** one `sprint-implementer` with `isolation: "worktree"` and the
   contract's model tier for the slice. The brief is one line: the packet
   path. (The harness mints the worktree from `main`'s tip; the packet's §2
   sync commands handle that — never ask the agent to derive or refuse over
   its cwd.)
4. **On return, read the report file** (never just the return line) and branch
   on the Verdict. `sh scripts/sprint-report-check.sh <report>` grades its
   SHAPE mechanically (first line is the verdict; Evidence and Notes present)
   so intake needs no judgment — it is a convenience, not a gate, and it does
   not read the content. The content you read yourself, including the five
   author self-check answers at the end of Notes (`sprint-packet`).
   - `LANDED @sha` — merge that SHA into the sprint branch
     (`git merge --no-ff <sha>` on your sprint checkout; resolve nothing by
     hand — a conflict means the base was stale, so re-sync and re-dispatch),
     push, update STATUS.md. Do not wait for CI; mid-sprint breakage is
     tolerated and fixed forward.
   - `REFUSED` — read the evidence. Usually the packet was wrong: fix the
     packet yourself (edit contract if the premise was the contract's, one
     line in NOTES.md) and re-dispatch at the same tier; move up one tier
     (haiku→sonnet→opus) only if the refusal shows the slice is trickier
     than classified, and if the extra difficulty is a single decision inside
     an otherwise mechanical slice, split it first (`sprint-plan` step 2)
     rather than promoting the whole slice. If the refusal overturns
     the slice's premise entirely, mark it `dropped` and tell Val in your
     next status message.
   - `BLOCKED` — should now be rare (step 2 catches ordinary stale-main
     BLOCKED before dispatch); treat one as a real dispatch/environment
     defect, not routine staleness. Fix it, re-dispatch. Twice blocked the
     same way = stop and report to Val.
   - `SPIKE-DONE` — fold the findings into the packet and dispatch the real
     slice.
5. Next slice.

**Parallel writers** — only for a pair the contract marks `parallel-ok` with
disjointness evidence, re-verified at dispatch time against the CURRENT head:
`scripts/sprint-disjoint.sh` over the two packets' site lists (redirect to a
file and read `$?` — it does not survive a pipe; its `head=` stamp must equal
your sprint head or the result is stale). Merge their results serially. When
in doubt, serial.

## End of sprint — review, fix, merge

1. **Start the full CI run, then review; resync at land.** All slices
   landed (or dropped), in this order:

   a. **No scheduled resync here.** Resync at land (step 4) with
      `sh scripts/sprint-resync.sh <sprint-branch>`, because a mid-sprint
      resync is redone at land when `main` has moved on. Resync now only if
      one of the four merge triggers in the per-slice loop's step 2 has
      fired. The contract says resync happens at land.

   b. **The full-suite run before the queue.** On GitLab the MR pipeline and
      the merge train are the full-suite run: read the MR pipeline's reds and
      fold them into step 2's triage. The train runs gates no local preflight
      derives, so until MedakaLang/medaka#5529 lands run
      `sh test/run_gates.sh arch_boundaries diff_compiler_test_native` and
      `make preflight` on the sprint head before `mr.sh land`. On GitHub, where PR runs are narrowed,
      trigger the unnarrowed run instead (`.claude/dossier/sprint.md`,
      "The unnarrowed CI run on GitHub").

   c. **Dispatch ONE `sprint-reviewer`** (opus, `isolation: "worktree"`) with the
      resynced head SHA, the merge-base with main, the contract path, and NOTES.md.
      Every reviewer and style brief says "work only in your own worktree; never run
      `git checkout` elsewhere". If the
      contract's §7 named domain property classes, name them in the brief. It reviews the WHOLE
   sprint diff at once — adversarial programs plus spec conformance — and
   reports ranked findings. For a large sprint, two reviewers with different
   lenses (breakage vs conformance) are licensed; more is not.
   **Alongside it, dispatch ONE cheap (sonnet) style pass loading the
   `style-review` skill** (`.claude/skills/style-review/SKILL.md`) at the SAME
   pinned SHA — craft, not correctness: duplication, comment register, test
   vehicle, placement, diagnostics, docs, CLI shape, each pointing at its own
   single source. It builds nothing and fixes nothing. It is **once per
   sprint, in this round only** — not per-slice, not per-PR, and never a
   required CI check.
   Its brief carries the merge-base and the pinned SHA. Its first step is the
   **`review-diff`** skill's Haiku pass over exactly that range:
   `REVIEW_BENCH_CACHE=/var/tmp/medaka-review-cache python3 -I scripts/review_bench/review.py --rev <merge-base>..<SHA> --json > findings.json 2> review.log`.
   It reads committed objects, so nothing gets checked out. Run `--dry-run`
   first and set `--max-usd` from its estimate, because a sprint diff can pass
   the $1 default. The shared cache path makes a rerun in any worktree free. Its
   findings are leads that the style pass verifies against the rubric; the
   comments it dropped as pre-existing are already listed in its output and
   need no ledger line each. Its DECLINED register is what stops it demanding churn;
   if it returns a finding that register forbids, dismiss it with one NOTES.md
   line rather than dispatching a fix. Its brief restricts it to findings a
   `grep` can reproduce (copies, twins, comment register, unnamed tuples,
   hand-rolled stdlib); "move X beside Y" demands are declined, because the
   pass never builds and cannot see an import cycle.
   Placement findings are measured against what the contract's Surface row
   STATED (`sprint-plan` step 3) and the **`architecture`** skill
   (`.claude/skills/architecture/SKILL.md`), not against a reviewer's
   preference.
2. **Triage the findings yourself**, with NOTES.md's rows folded in. Three
   bins: *fix-now* (wrongness introduced or exposed by this sprint —
   [W-QUIETER] applies: a path that returned nothing and now returns
   something is untested by construction), *file* (real but out of scope —
   draft the issue, file it, verify by readback since `gh` writes lie; a
   style finding on pre-existing code is NOT filed as debt: it is *fix-now*
   like any other (Val 2026-10-23; quote in `.claude/dossier/sprint.md`). A finding left over because a
   measured constraint blocks it, or because it needs her taste call, is
   recorded with that reason and goes through `decision-triage`; only a
   finding blocked by an open decision is filed, as a lettered `file:line`
   item on the area's `S3: friction & debt` issue (e.g. #4350)),
   *dismiss* (with one NOTES.md line saying why). Anything you'd argue with
   Val about goes to Val.
3. **Fix round.** Dispatch fix packets (same implementer contract, small
   packets) serially until the fix-now bin is empty, running the per-slice
   loop's step 2 freshness CHECK before each. A fix that moves a golden gets
   the same by-name bless discipline.

   ⚠️ **A one-line fix a previous fixer already located does NOT get its own
   dispatch.** Fold it into the packet still in flight, or make it yourself.
   Dispatch a fix when it needs a build and a judgment call; do it yourself
   when it needs neither.

   ⚠️ **A fix round that adds logic gets one cheap read-only re-read.** A new
   rule, exit-code path or helper (not only comment or typo edits) is read once
   at its pinned SHA by a sonnet agent, before the PR is armed. Re-run
   `medaka gate verify` after any test helper the round added. Its brief names
   the guarantee the fix restores and asks, for every exit path and every work
   loop the fix touched: which input reaches the guarantee's exception (a fault
   only a later step sees), and which input makes the loop run again with no
   progress.

   ⚠️ **A fix packet that changes code on a path the sprint measured carries
   that cost row in its own acceptance**, run on the pre-fix head and the fixed
   head; it never names the contract's absolute budget as its comparator. A
   row left out of §6 is a row nobody runs (`packages-readers-on-change` F1:
   the fixer skipped the close-cost rows, the re-read agent ran them).
4. **Land.** `medaka fmt --write` + `medaka lint` clean on touched files;
   `make preflight` if the diff touches blast-radius paths, else let CI
   answer. A local red read at box load above twice `nproc` is unattributed until the
   gate is re-run alone (MedakaLang/medaka#5536); the merge train is the authority. Mark the PR ready (`gh pr ready N`), then start
   `sh scripts/pr.sh land --number N` as one background Bash call. Do not
   write your own poll. The merge queue runs the full gate suite. It is the
   correctness authority, not your local runs. `land` arms auto-merge and
   re-arms a lapse. It exits on the first RED / CONFLICT / QUEUE_FAILED /
   HEAD_MOVED, and on MERGED only once the head is proven on `main`. Act on its
   `verdict:` line. On QUEUE_FAILED, check `known-red` / open flake issues
   before touching code. A failed train pipeline cannot be retried, and `land`
   keeps reporting QUEUE_FAILED while it is the newest pipeline: start a new
   merge-request pipeline with `POST /merge_requests/N/pipelines` (owner token),
   then re-run `land` (stopgap for MedakaLang/medaka#5603 (mr.sh land loops on a
   failed train pipeline); delete it when that closes). An armed MR that never becomes a car, or whose car keeps
   leaving, is explained by `GET /merge_requests/N/notes?sort=desc`: a removal
   for "conflicting files" means resync and re-arm (`mr.sh` does not read the
   notes or say it was refused: MedakaLang/medaka#5506).
   On GitLab, wait about 45 seconds after a `git push` before
   `sh scripts/mr.sh land --iid N`: a call within a second of the push arms the
   old head, and GitLab drops the request after a green train pipeline ("Branch
   has been updated since the merge was requested"), which `land` reports as
   STUCK with no reason. On STUCK, read the MR's system notes. Stopgap for
   MedakaLang/medaka#5517 (`land` binds to the pushed head); delete this when it closes.
   Before a land-time resync, wait until no OPEN MR (armed or not) changes a path
   the sprint also changes, counting each compiler source's snapshot, the LEG A
   goldens and `test/arch_goldens` as shared paths: a landing attempt takes about
   70 minutes (merged-results pipeline, then train pipeline) and any such merge
   inside it bounces the request. Stopgap for MedakaLang/medaka#5518 (`mr.sh
   overlap`); delete this when it closes.
5. **Wrap.** Close/update the tracking issue (what landed, what was filed,
   SHAs). An MR body or tracking issue quotes a performance figure only from
   a re-measure at the sprint head (the end review's, or the land-time one); a
   slice report's figure was taken at its own base and is a lead. Dispatch `sprint-retro` (half a page; it routes each proposal to a
   tool issue, a sprint-family note or the candidate list, proposes one
   deletion, and marks each `adopt` or `register`). Do not bring the retro to
   Val. File its `adopt` tool issues yourself, by readback. Then open one
   retro PR from `main` (branch `retro/<stage>`) that applies every `adopt`
   item, makes or skips the deletion per its mark (check a deletion's stated
   reason first; if it does not hold, register it instead), and updates
   `.claude/dossier/retro-candidates.md`: `register` items in with their
   `Held:` doubt, promoted and expired entries out. Body: the RETRO.md
   proposal list. Land it with `pr.sh land` like any PR. An `adopt` you think
   is wrong becomes `register`, with one line in the PR body saying why.
   Update STATUS.md to terminal states. Reap worktrees and background
   processes.

## Standing rules — each one paid for in an incident

The incidents behind this skill's rules are in `.claude/dossier/sprint.md`.


- **Merge by the reported SHA**, never by branch name; verify a "landed on
  main" claim with `git merge-base --is-ancestor <sha> origin/main`.
- **A line or sentence saying a runnable thing was not probed, run or measured** ("Not
  probed", "Not covered", "I did not probe it"; a probe, a caller class, a gate by name), in a
  slice report or an end review, **is run, or struck with a
  one-line reason, before the next step** (accepting the report, cutting a fix packet from
  it, opening the MR). Writing it down as a RECORD item is not a third option, and a row
  a review recommends is not put in a packet until its mutation has been run. Until
  `sprint-report-check.sh` lists these sentences itself (MedakaLang/medaka#5554),
  `rg -n -i "did not (probe|run|measure|check)|not probed|unprobed|not covered|not run" <report>`
  at intake finds them, in `REVIEW.md` too.
- **Issue filing and PR writes are yours alone** — no dispatched agent
  touches `gh` write operations; they draft, you file.
- **Status to Val**: short, outcome-first, at phase boundaries or when
  blocked — the slice table state, not narration. Number any decision you
  need from her and record her answer in NOTES.md.
