# GitLab interim host — access, operation and the traps found porting the CI

*Keyed by `[W-GITLAB-INTERIM]` in `AGENTS.md`. Usage reference for the helper: `docs/ops/MR-HELPER.md`.*

## Why this exists

The GitHub org was flagged (2026-11), so development continued on GitLab until the flag was lifted
(2026-12-11). GitLab's `main` and its finished merge requests were then carried back to GitHub in one
pull request (MedakaLang/medaka#5620), and work lands on GitHub again. What follows records how the
interim host was reached and operated.
**GitHub stays primary.** GitLab is an interim host that must merge back, not a replacement. Everything
below follows from that: GitLab `main` has to remain a descendant of GitHub's `main`.

## How to reach it

| What | Where |
|---|---|
| Project (public; reads need no login) | `https://gitlab.com/medakalang/medaka` |
| Git remote on the dev box | `gitlab` = `git@gitlab.com:medakalang/medaka.git` (the box's SSH key is on the owner's account) |
| Anonymous clone | `git clone https://gitlab.com/medakalang/medaka.git` |
| API (no token) | `https://gitlab.com/api/v4/projects/medakalang%2Fmedaka/...` (project id `89361192`) |
| A job's trace | `https://gitlab.com/medakalang/medaka/-/jobs/<id>/raw` (`scripts/mr.sh log --job <id>` strips the colour and timestamps) |
| Lint a branch's CI config | `GET .../ci/lint?content_ref=<branch>` (no token; the static check only) |

The owner holds an API token; it is **not** in the repo and agents do not use it unless told to.
`scripts/mr.sh` reads a token only from the file named by `$GITLAB_TOKEN_FILE`, never from a default path.
Project settings are not readable without it, so a settings claim made without a token is a guess.

## How work lands

`main` accepts no direct pushes (merge requests only; force-push is off). One command opens and arms an MR,
and another waits for it:

```sh
sh scripts/mr.sh open --title 'Fix the thing' --land      # push options: create + merge when the pipeline succeeds
sh scripts/mr.sh land --iid N                            # as one background Bash call; re-run on exit 7
```

- The MR pipeline narrows to the gates the diff touches (the `detect` job). The **merge train** then runs
  the **full compiler suite** on the merged result. That is what makes the narrowing safe, exactly as the
  merge queue does on GitHub. It requires the project settings below.
- Project settings (applied 2026-11-24): merge commits; "Pipelines must succeed"; merged-results pipelines
  and merge trains on; train enforcement set for all users (see the trap below); source branch removed after merge; `main` pushes by no one, merges by Maintainers.
- A nightly schedule exists on `main` (`17 7 * * *` UTC) for the jobs in `.gitlab/ci/nightly.yml`.
- Waiting: `scripts/pr.sh` is GitHub-only. Use `scripts/mr.sh watch|land`. The PreToolUse hook's advice
  names `pr.sh`; for a GitLab pipeline use `mr.sh`, and only if you truly hand-roll a poll set `PR_WAIT_OK=1`.

## Keeping it mergeable back to GitHub

- GitLab `main` only moves forward: no force-push, no rewritten history. When the flag lifts, fast-forward
  GitHub's `main` to it.
- Issue and PR numbers are GitHub's. Write `MedakaLang/medaka#N` in commit messages and MR text, **never a
  bare `#N`**, which GitLab would link to its own numbering. GitLab MRs are `!N`.
- The CI is confined to `.gitlab-ci.yml` and `.gitlab/ci/`; nothing else in the tree knows about it. On
  GitHub those are new unmapped paths, so expect one full-suite run when they arrive.
- Any new `.sh` must still be classified for `diff_compiler_ci_shard_coverage` (gate, ledger entry, or
  `test/CI-COVERAGE-TOOLS.txt`): the GitHub gates still apply to code that lands here.

## What runs

`.gitlab-ci.yml` is a port of `.github/workflows/ci.yml`, which stays the reference. Shape: toolchain image
(`.gitlab/ci/Dockerfile`, tag in `IMAGE_TAG`) → `detect` → `seed-health` → `build` (once) → `oracles` (once)
→ 8 gate shards, 3 `inlang-shard`s, `wasm`, `compiler-soundness`, and the drift/balance/budget checks.
`.gitlab/ci/` also holds the macOS smoke, the release build jobs (`release-publish` is tag-only and has never
run) and the nightly jobs. **Not ported:** the nightly jobs that read the GitHub issue tracker or Actions
history (must-fail-census, ci-shard-cost-drift, gate-cost-autoadvance).

Cost, measured: a full pipeline is about 164 runner-minutes, a docs-only one about 14, a gzip-only one about
41, and a nightly about 101. The owner reports a 50,000-minute monthly allowance; minutes are weighted by
runner size, so read the project's usage page for the real figure.

The gates matrix and the per-shard pattern variables (named PATTERNS_ plus the shard) were copied from the
generated region of `ci.yml`.
`make gen-ci` rewrites only `ci.yml`, so after `medaka gate balance && make gen-ci` run
`sh scripts/gitlab_sync_shards.sh --write` and commit both. The GitLab job `gitlab-shard-sync` runs `--check` and
reds when the copy has drifted, which keeps a newly enrolled gate from silently never running on GitLab.
The cost side of the balancer stays GitHub-only: `gate-cost-autoadvance` and `ci-shard-cost-drift` read the
GitHub Actions API and are not ported. The cost baseline is shared with GitHub, so do not feed GitLab runner
timings into `test/gate_cost_baseline.json`. In full runs the GitLab shards took 497 to 729 s, below the
`wasm` and `inlang-shard` jobs (about 1000 s), so rebalancing would not shorten a pipeline.

## Traps found porting it (each cost a pipeline)

- **A `parallel:matrix` job's name carries every matrix value.** A name over 255 characters makes pipeline
  creation fail with no error anywhere. Long values live in per-shard variables, not in the matrix.
- **Pipeline variables are restricted on a new project.** A `git push -o ci.variable=...` or a web-run
  variable makes pipeline creation fail the same silent way. Trigger by branch, source or schedule instead.
- **The lint API passing does not mean a pipeline will be created.** It checks syntax, not creation.
- **The image must carry what GitHub's runner has preinstalled:** `procps`, `git`, `python3-yaml`, `strace`,
  `sudo`, `jq`, `valgrind`, `sqlite3`. Missing ones surface as one red gate each.
- **Gates run as the non-root `ci` user** (`runuser -u ci`): `process_authority` needs a non-root caller.
  `ci` needs a writable `/var/tmp/medaka-scratch`, or every gate dies at `mktemp`.
- **Rehearse a shard in a FRESH container.** A pre-created `/tmp/runner` hid a real failure once.
- **An MR armed by push options does not join the merge train once enforcement is on.** Observed 2026-11-24:
  with enforcement at allow-bypass (!3) and owner-override (!4, !5), MRs armed by `scripts/mr.sh open --land` merged
  on their merged-results pipeline alone, with no train car and no train pipeline. With enforcement set for all
  users, !6 (armed the same way) sat green and unmerged on its merged-results pipeline (`refs/merge-requests/6/merge`)
  with no car. A `PUT /merge_requests/6/merge` with `auto_merge=true`, sent with the owner's token, created the car;
  a `refs/merge-requests/6/train` pipeline ran, passed, and the MR merged. `mr.sh land` now sends that call itself
  when a token file is set; with no token it reports STUCK (it also reports STUCK, and says "no token", when the token is set and the car keeps being removed for a conflict: MedakaLang/medaka#5506), and the UI's "Add to merge train" is the way out (not
  tried). Not established: whether enforcement for all users is what stopped the push-option merge, or whether
  arming never reaches the train whatever the setting. Never infer the train from the setting: an MR merged with
  no `/train` pipeline bypassed it. A failed train pipeline cannot be retried and drops the MR; re-adding needs a newer green pipeline first, and a
  plain API merge gets a 405 unless it passes `auto_merge=true`.
- **A new branch's first pipeline counts every file as changed.** The image rule compares the Dockerfile to
  `main` for that reason.
- **`inlang-shard` 2/3 flaked on `process_async_test` (a wall-clock deadline).** It reddened six MR pipelines across the names sprints; MR !72 fixed it. MedakaLang/medaka#5425 stays open until five MRs in a row have landed clean.
- **The PR-poll hook false-positives on a commit message that mentions merge requests or trains**, and on
  some heredocs. Write the message to a file and use `git commit -F`.
