# PR-HELPER.md — `scripts/pr.sh`, the verified PR lifecycle helper

**Status:** IMPLEMENTED — issue #1414, PR 2026-08-08; `land` and the one-read waiter 2026-10-22. Ships independent
subcommands (`watch` / `land` / `body` / `receipt` / `enqueue` / `complete` / `overlap`) that wrap the raw `gh`
sequences behind AGENTS.md's standing rule — *read the state back, never the
return code* — because `gh`'s write exit codes carry no signal for the shapes
#1212 and #1213 record.

> **On the GitLab interim host** (while the GitHub org is flagged) use `scripts/mr.sh` instead; see
> [MR-HELPER.md](MR-HELPER.md). `pr.sh` talks only to GitHub.

## Why it exists

Routine PR orchestration required re-deriving the same fragile `gh` sequences by
hand, and the underlying tools demonstrably lie about success:

- **Safe body write** — `gh pr edit --body-file` can no-op on a Projects-classic
  deprecation error while reporting success; routing around it with
  `gh api -X PATCH -f body=@file` writes the **literal string** `@file` because
  `-f` does not expand `@` (`-F` does). #1212.
- **One waiter for every PR event.** Hand-rolled watchers each saw one signal and
  went silent through the rest: a failed check while a shard still ran, a
  mid-run conflict, a queue bounce, a lapsed auto-merge. `watch`/`land` read them
  all in one query and exit on the first.
- **Compact CI receipt** — a green checkmark does not prove a narrowed PR shard
  executed its grading steps. The selected workflow run must match the intended
  head, and its job-step conclusions must remain visible to review.
- **Verified enqueue** — `gh pr merge --auto --merge`'s banner and exit code
  carry no signal either way, and `autoMergeRequest` reads `null` while queued;
  the only reliable signal is `isInMergeQueue` via GraphQL. #1212.
- **Verified completion** — a commit pushed to an enqueued PR can miss its own
  merge; the branch may be merged as it stood, leaving the later push behind.
  Verifying against the **branch** is the natural-but-wrong check; the right one
  `--is-ancestor` against `main`. #1213.

The helper is **non-interactive** and each subcommand is usable on its own: a
body edit never requires running the whole lifecycle.

## Usage

POSIX sh; `gh` and `git` only. Runs on Linux and macOS.

```sh
scripts/pr.sh watch     --number N [WAIT OPTIONS]   # until required CI is green
scripts/pr.sh land      --number N [WAIT OPTIONS]   # arm auto-merge, until merged + on main
scripts/pr.sh body      --number N [--issue] --file F        [--repo OWNER/REPO]
scripts/pr.sh receipt   (--number N | --sha SHA) --run ID
scripts/pr.sh enqueue   --number N [--interval S] [--timeout S]
scripts/pr.sh complete  --number N --sha SHA  [--interval S] [--timeout S]
scripts/pr.sh overlap   (--number N | --files F) [--since DAYS]

WAIT OPTIONS: [--interval S] [--timeout S] [--no-checks-grace S] [--required a,b,...]
              [--queue-grace S]
```

- `--repo OWNER/REPO` (default: `$GH_REPO`, else your git `origin`).
- Tests substitute a mock via `$GH` (default `gh`); they never touch a repo.

## The operations

### 1. `body` — verified body write

`gh api -X PATCH repos/$REPO/{pulls,issues}/$N -F "body=@$file"` (note `-F`, the
file-expanding flag), then reads the body back and **byte-compares** (`cmp -s`)
against the source file. Success is reported only when the readback matches. A
no-op'ing write or a literal `@file` lands is caught by the readback, never by
the PATCH's exit code. Anything containing backticks, `$()`, quotes, a leading
`@`, blank lines, or non-ASCII round-trips byte-identical. Pass `--issue` to
target `issues/N` instead of `pulls/N`.

For a PR body, `body` first warns on stderr about any closing keyword
(`close`/`fix`/`resolve` and their forms) followed by an issue reference that
is not at the start of its line. GitHub closes such an issue on merge even when
the sentence says the opposite ("this does not fix #508"), which has wrongly
closed issues before (#583). The warning is advisory: the body is still written
and the exit status is unchanged. Put each intended close on its own line.

### 2. `watch` and `land` — the one PR waiter

**These are the only supported way to wait on a PR.** Every hand-rolled watcher this repo has
written watched one signal and went silent through the rest:
- a "no checks pending" loop sat through a required check that had already failed while a slower
  shard ran
- a `MERGED`/`CLOSED` loop read a queue bounce as "still queued"
- a `gh pr checks || continue` loop swallowed the failing poll
- a conflicting PR runs no CI at all, and its empty check list read as "pending" for 30 minutes
- two separate reads of `state` and `isInMergeQueue` faked a bounce when the merge landed between
  them

The waiter reads all of these at once and exits on the first one that matters.

```sh
scripts/pr.sh watch --number N   # until every required check is green on the current head
scripts/pr.sh land  --number N   # arm auto-merge, until MERGED and the head is on main
```

**How to run it.** In Claude Code, as **one background Bash call** (`run_in_background: true`).
You are re-invoked when it exits, so there is nothing to poll. A subagent's background
notifications go to its dispatcher, so a subagent runs it in the foreground with
`--timeout 540` and re-runs it on exit 7. Codex and Pi follow their adapters' bounded-command
pattern (`.codex/SPRINT.md`, `.pi/SPRINT.md`). `--timeout 0` gives a one-shot reading: a real
verdict if there is one, otherwise TIMEOUT with the current state.

**One read per poll.** Each poll is a single GraphQL query. It returns `state`, `isDraft`,
`mergeable`, `mergeStateStatus`, `headRefOid`, `isInMergeQueue`, the queue entry,
`autoMergeRequest`, and every check on the head commit with `isRequired`. The rollup belongs to
the head commit, so a stale check-run from an earlier head cannot appear. Output is one line per
change (`pr N: …`, `check NAME: …`), then a final `verdict:` line and `next:` hints.

**Required set.** It is read from the repo's active rulesets once at start (`--required a,b`
overrides it). A shard gated on `needs:` has no check-run until its upstream finishes. Without
the list, "every required check I can see is green" could hold before the shards exist. If the
rulesets cannot be read, it falls back to each check's `isRequired` flag and also requires
GitHub's `mergeStateStatus` to read `CLEAN`. A failed **non-required** check is printed once
and does not end the wait.

| exit | verdict | fires when |
|---|---|---|
| 0 | `GREEN` | (`watch`) every required check completed `success`/`neutral`/`skipped` |
| 0 | `MERGED` | (`land`) `state == MERGED` **and** the head is an ancestor of `main` (fetched from `--repo`, as `complete` does) |
| 1 | `RED` | any required check completed with any other conclusion, **as soon as it does**. When the rest of the run is not finished, the verdict says `run N is STILL IN PROGRESS`, with its unfinished checks, and the re-run hint starts by waiting for it: GitHub refuses to re-run a job until its whole run completes. What a shard names as failed (gates, or test files of an `inlang-shard`) is read from its log, and each open `known-red` issue that covers one is printed and named in the verdict: `RED (known-red #N)`; see below. A `cancelled` check is flagged as infra, with the rerun-once hint |
| 2 | `CONFLICT` | `mergeable == CONFLICTING` or `mergeStateStatus == DIRTY` on two reads in a row (one read can be GitHub's stale cache), checked every poll so a conflict that appears mid-run ends the wait |
| 3 | `QUEUE_FAILED` | (`land`) the PR left the queue while OPEN and its own `merge_group` run concluded `failure`/`timed_out`/`startup_failure`, and it was not one to try again (see below); prints the failed jobs, and names the `known-red` issues that cover them as `RED` does |
| 4 | `HEAD_MOVED` | the head SHA changed; the verdict so far was for the old one. The old head's unfinished checks are listed as `cancelled by HEAD_MOVED` |
| 5 | `CLOSED` | closed without merging |
| 6 | `STUCK` | a draft (`land`); candidate rejected with `invalid_merge_commit` or `stack_out_of_order`; no checks registered within `--no-checks-grace` (default 600s); every check finished but a required one never reported; the PR is first in the queue and has read `MERGEABLE` for over `--queue-grace` (default 1200s); or the re-arm budget is spent |
| 7 | `TIMEOUT` | no verdict within `--timeout` (default 5400s for `watch`, 7200s for `land`) |
| 8 | `NOT_ON_MAIN` | (`land`) merged, but the head is not on `main`: the #1213 push-after-enqueue race |
| 9 | `ERROR` | ten consecutive failed reads, or bad arguments |

**Queue handling in `land`.** It arms auto-merge with `gh pr merge --auto --merge` (exit code
ignored), then follows the PR:
- **Queued.** It records `mergeQueueEntry.enqueuedAt`.
- **Queued, first, `MERGEABLE`, and not merged.** A PR has sat there for two hours
  and merged at once when `land` was run again (#5048). After `--queue-grace` the
  verdict is `STUCK`, preceded by the evidence: the entry's age and position, the
  queue states the wait saw with their times, the `merge_group` run with its jobs'
  start times, and the head's checks with theirs. An entry behind another may be
  `MERGEABLE` while that one's checks run, so only the first counts.
- **Rejected merge candidate.** The PR snapshot includes the latest queue-removal
  event. An `invalid_merge_commit` or `stack_out_of_order` event since the observed
  enqueue (or this wait's start if queue membership was missed between polls)
  stops with `STUCK`, prints the reason and does not re-arm. It compares event IDs
  with the preceding snapshot: a pre-existing event cannot veto a fresh attempt,
  even when removal and enqueue share a timestamp. For dependent PRs, let the predecessor
  actually merge before enqueueing its child.
- **Otherwise out of the queue while OPEN.** It finds the PR's own run: `merge_group` runs on
  `gh-readonly-queue/main/pr-N-…`, created since that enqueue. Never "the latest merge_group run".
  - Still running: it waits.
  - Failed, and an open `known-red` issue covers every gate, test file and job that failed:
    it says so and re-enqueues, once in one `land`.
  - Failed otherwise, or a second time: `QUEUE_FAILED`.
  - Otherwise (cancelled, succeeded or absent): a **lapse**. It re-arms and keeps going.
- **Green and armed, but not queued for three polls.** That is the "armed while BLOCKED never
  enqueued" lapse, so it re-arms too.
- **Budget.** Re-arms are capped at three, then `STUCK`.

**Known-red issues.** An open issue labelled `known-red` covers a failure when its title names
the gate, test file or check that failed (`_`, `/` and `-` in a gate's name are read as one, and
`diff_compiler_` may be left out). When the issue's body has lines `Cell: <text>`, the job's log
must hold one of the texts too. Write a `Cell:` line whenever the gate has more than one test:
without it the issue also covers a real break of that gate, and `land` spends a second queue run
on it. Each issue is printed with its number of sightings, the workflow runs that it and its
comments name; from three on the line ends `flake fix due: cut it now`.

**What a wait says once.** After its first read, `watch` and `land` print what the PR's state
does not show. These lines never change a verdict or an exit code, and each says so when it could
not read what it is about.
- `full-run:` (both; one `gh` call). The newest full CI run of the PR's branch started by hand
  (`gh workflow run ci.yml --ref BRANCH`): `STALE` when it ran on another commit than the head,
  otherwise how it went. A branch with no such run gets no line.
- `warning: preflight:` (`land`; no `gh` call). `test/preflight.sh` has not passed for the head in
  this clone. A pass leaves the file `preflight-ok/<sha>` in the clone's git directory, which its
  worktrees share, and only when the tree was that commit's, unedited, and the diff was the whole
  branch's. It is not printed once the required checks are green, since CI has then run those gates.
- `note: open PRs that touch files of this one:` (`land`; one `gh` call). Drafts and files past the
  first 100 of a PR are left out; `overlap` reads them all.

Do not arm a PR you still intend to review: the queue does not wait for a review.

### 3. `receipt` — compact exact-head CI evidence

Reads one selected Actions workflow run, verifies its `head_sha` against either
the current head of `--number N` or an explicit `--sha SHA`, and prints one TSV
line for the run plus one TSV line per job. Each job line includes every step's
conclusion, making green-but-skipped narrowed shards explicit without copying the
full Actions response. It exits nonzero for a head mismatch, an incomplete run,
or a non-successful conclusion. Use the explicit SHA form for a `merge_group`
run, whose tested revision is not the PR branch head.

### 4. `enqueue` — verified auto-merge request

Requests `gh pr merge --auto --merge` (ignoring its exit code and banner), then
polls a single GraphQL read of `{isInMergeQueue state}` — the only reliable
signal (#1212). Reports success when `isInMergeQueue == true` **or** `state ==
MERGED` (the race where a green PR merges before queue membership is ever
observable — documented in the helper, handled here). Fails loudly if neither
holds within the timeout.

### 5. `complete` — verified completion

Waits for the PR to reach `MERGED`, then proves the intended head commit is an
**ancestor of the repo's `main`** (fetched authoritatively into a throwaway git
ref from the `--repo`'s clone URL, not this checkout's assumed origin;
`git merge-base --is-ancestor`). This is the #1213 race check: a commit pushed
after enqueue may be absent from what actually landed. On failure it reports
the PR's actual `mergeCommit` so the caller can see what did land. Fails if the
given SHA is not on `main` after the PR closes, or if the repo's `main` cannot
be fetched (never guesses).

### 6. `overlap` — who else changes these files

Lists every open PR (queued, armed, open or draft) that changes a path of PR `N`, or of the list in
file `F` (one path a line, for work not started yet), and how many merges to `main` touched each
path in the last `--since` days (default 7). Each compiler or stdlib source also counts as its
snapshot, and as its LEG A golden if it has one: two PRs that edit different lines of one source
still conflict in those. Such a path is marked `~`. A path no rule derives, `test/arch_goldens/`
for one, counts when a PR changes it.

It exits 0 when it read everything, overlap or not, and 1 when it did not. It then names what it
could not read, and says "no other open PR" or "no merge to main" only of what it did read. There
is no option to wait for a quiet moment: a draft can stay open for weeks, and `land` already ends
on a conflict.

## Is a red gate this branch's?

```sh
sh test/preflight.sh --vs-base [--base REF] <gate>...
```

Runs each gate at the commit the branch forked from `REF` (default `origin/main`; for a sprint, its
cut commit), in a worktree it makes under the scratch directory and removes, and prints one line a
gate: `vs-base: BASE` (red there too), `OURS` (green there, or not a gate there), or `UNKNOWN` (it
did not run there). It exits 0, 1 or 2 in that order. It does not run the gate in your tree, so ask
it about a gate that is red there. It compares one run with one run: a gate that fails now and then,
or only on a loaded box, can read as either.

## The body self-check

**This is a documentation convention, not helper logic.** `body` takes an
arbitrary file and writes it verbatim; nothing below changes what the script
does, and nothing below is enforced by it.

A PR body is the only artifact a reader gets who never sees the sprint's slice
reports. So the body you hand to `pr.sh body --file F` answers **the same five
questions** a sprint report answers at the end of its Notes section — verbatim,
and with concrete nouns (a path, a function name, or an explicit "none,
because …"; "followed the conventions" is not an answer):

1. **Which `stdlib/` or `compiler/support/` functions were looked for before
   any new helper was written?** Name them, or "no new helper". The reference
   is `docs/stdlib/all-names.md`; `rule-stdlib-reimpl` in `compiler/tools/lint_rule_stdlib_reimpl.mdk`
   is a floor, not the check — it cannot see a renamed reimplementation.
2. **Where did the new code land, and does that match the placement the
   contract stated?** Name the directory; if it differs, say why in one line.
3. **Which existing file was EXTENDED rather than extracted from, and why was
   extending right?** Name it, or "no existing file grew". If it appears in
   `make arch-census`'s largest-files table, the "why" is required.
4. **What does each added comment state that the code cannot show?** Name any
   comment that narrates the PR rather than the code — and delete it first.
5. **Which test vehicle carries the new behaviour, by name?** Gate script,
   fixture path, doctest, property, or must-fail pin. If none, say what would
   fail if the change were reverted; "nothing" is an honest answer and a
   finding.

The canonical wording lives in `.claude/skills/sprint-packet/SKILL.md`
§ "The author self-check"; the placement ground truth they are measured
against is `.claude/skills/architecture/SKILL.md`. Answer them once, in the
body, near the end. `body`'s readback still byte-compares the file, so nothing
here affects verification.

## Testing

`sh test/pr_helper_test.sh` runs every subcommand against the mock
(`test/fixtures/pr_mock_gh.sh`), verifying command construction from the mock's
argv log and state interpretation from canned responses — including the tricky
body, the `-F`-vs-`-f` distinction, GraphQL queue/state, and multi-poll check
transitions, and every `watch`/`land` verdict from scripted multi-poll PR
snapshots. One throwaway local git repo backs the real ancestry logic of
`complete` and `land`. No external repository is touched. POSIX sh, Linux and macOS.
