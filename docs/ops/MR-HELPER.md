# MR-HELPER.md — `scripts/mr.sh`, the GitLab merge-request helper

**Status:** IMPLEMENTED 2026-11-24. The GitLab twin of `scripts/pr.sh` ([PR-HELPER.md](PR-HELPER.md)),
for the interim GitLab host while the GitHub org is flagged. It uses the same verdict names, exit
codes and `verdict:` / `next:` output, so a caller reads both helpers alike. Background, access
details and the merge-back checklist: `.claude/dossier/gitlab.md`.

## Why it exists

The same reasons `pr.sh` does: every hand-rolled watcher saw one signal and went silent through the
rest (a red job while a shard still ran, a mid-run conflict, a train that dropped the MR). One waiter
reads the state that matters and exits on the first event. It adds what GitLab needs:

- **Landing needs no API token.** `open` creates the MR and arms it to merge through `git push`
  options, which need only the SSH remote. Reads use GitLab's public API, because the project is public.
- **A pipeline is checked against the head it is for.** A stale pipeline from an older head must not
  read green. A branch pipeline carries the head sha. A merged-results or merge-train pipeline runs on a
  merge commit, so the helper reads that commit through the API and checks that its second parent is
  the head. It never fetches it: a depth fetch would make your complete clone shallow.
- **Merged is proved, not read.** `land` requires the head to be an ancestor of `main`. A complete clone
  that holds the head fetches `main` (no depth) and asks git. Any other clone (shallow, or without the
  head) is never fetched into: the API's merge base of the head and `main` is the head exactly when it
  landed. A failed lookup is `ERROR`, never `NOT_ON_MAIN`.

## Usage

POSIX sh; `git`, `curl` and `python3` only. Runs on Linux and macOS.

```sh
scripts/mr.sh open   --title T [--branch B] [--target main] [--description ONE-LINE] [--land] [--remote R]
scripts/mr.sh watch  --iid N [WAIT OPTIONS]    # until the MR's pipeline is green on its current head
scripts/mr.sh land   --iid N [WAIT OPTIONS]    # until MERGED and the head is on main
scripts/mr.sh status --iid N                   # one read, no waiting (watch --timeout 0)
scripts/mr.sh jobs   --pipeline ID             # failed first: status, seconds, name, job id
scripts/mr.sh log    --job ID [--tail N] [--grep RE]

WAIT OPTIONS: [--interval S] [--timeout S] [--no-pipeline-grace S] [--sha SHA]
```

- `--project GROUP/PROJECT` (default `$GL_PROJECT`, else the `gitlab` remote's URL).
- `--remote R` for `open` (default `$MR_REMOTE`, else `gitlab`). Add it once:
  `git remote add gitlab git@gitlab.com:medakalang/medaka.git`.
- Tests substitute a mock through `$MR_CURL`, `$MR_API`, `$MR_GIT_URL` and `$MR_RAW_BASE`.

## The operations

### `open` — create the MR (and optionally arm it)

Pushes the branch with the push options `merge_request.create`, `merge_request.target`,
`merge_request.title` and, with `--land`, `merge_request.merge_when_pipeline_succeeds` and
`merge_request.remove_source_branch`. It then **reads the MR back** by source branch and prints
`mr: !N URL`. A push that updates no ref fires no push options, so an unchanged branch creates nothing;
the read-back catches that and fails instead of reporting success.

The description is one line, because a push option cannot carry a newline. Write a long description in
the UI. `open` refuses to push the target branch itself. Arming through push options does not put the MR on the
**merge train** under the project's current settings: `land` does that (below).

### `watch` and `land` — the one MR waiter

```sh
scripts/mr.sh watch --iid N   # until the pipeline is green on the current head
scripts/mr.sh land  --iid N   # until MERGED and the head is on main
```

**How to run it.** As **one background Bash call** (`run_in_background: true`) in Claude Code: you are
re-invoked when it exits, so nothing polls. A subagent runs it in the foreground with `--timeout 540`
and re-runs it on exit 7. `--timeout 0` gives a one-shot reading.

Each poll reads the MR and its newest pipeline and prints one line per change
(`mr N: state=… merge=… armed=… pipeline=ID STATUS (REF) head=SHA`), then a final `verdict:` line.

| exit | verdict | fires when |
|---|---|---|
| 0 | `GREEN` | (`watch`) the newest pipeline succeeded **and** is for the current head |
| 0 | `MERGED` | `state == merged`; for `land`, also the head is an ancestor of `main` |
| 1 | `RED` | the pipeline failed (its failed jobs without `allow_failure` are listed) or a branch pipeline was cancelled |
| 2 | `CONFLICT` | the MR conflicts with `main` on two reads in a row |
| 3 | `QUEUE_FAILED` | the merge-train pipeline failed, so the MR left the train |
| 4 | `HEAD_MOVED` | the head sha changed, or differs from `--sha` |
| 5 | `CLOSED` | closed without merging |
| 6 | `STUCK` | a draft (`land`); no pipeline for the head past `--no-pipeline-grace` (default 600s); a manual-only pipeline; or (`land`) green but never armed |
| 7 | `TIMEOUT` | no verdict within `--timeout` (default 5400s for `watch`, 7200s for `land`) |
| 8 | `NOT_ON_MAIN` | (`land`) merged, but the head is not on `main` |
| 9 | `ERROR` | ten consecutive failed reads, bad arguments, or `main` could not be fetched |

**The train in `land`.** Green is not the end: the MR must be on the merge train. An MR that is unarmed, or
armed by push options but still green on its merged-results pipeline (`refs/merge-requests/N/merge`, no
`/train`), is not on it (see `.claude/dossier/gitlab.md`). If `$GITLAB_TOKEN_FILE` is set, `land` sends
`PUT /merge_requests/N/merge` with `auto_merge=true` once and re-reads. With no token it waits three polls and
reports `STUCK`; use the UI's "Add to merge train". A cancelled **train** pipeline is not RED: a car
restarts its pipeline when the car ahead leaves the train.

**Limits.** The train itself is not visible without a token, so a train is recognized by its pipeline's
ref (`refs/merge-requests/N/train`). To verify a merge-result commit's parent, `watch` reads that commit
through the API. If it cannot be read, or has fewer than two parents, `watch` accepts a green only after
seeing the same pipeline on two consecutive polls.

### `jobs` and `log` — find out why it is red

```sh
scripts/mr.sh jobs --pipeline 3106015138                 # failed first, allow_failure flagged
scripts/mr.sh log  --job 18302633749 --tail 60           # the end of a job's trace
scripts/mr.sh log  --job 18302633749 --grep 'FAIL|ERROR' # colour codes and timestamp prefixes stripped
```

## The token

None is needed for any of the above. If `$GITLAB_TOKEN_FILE` names a readable file, it is sent as a
header **file** (`-H @file`), never on the command line, and only for the API calls the helper makes. It
is never read from a default path, so an agent cannot pick up an owner's saved token by accident. The
only write that uses it is arming in `land`.

## Testing

`sh test/mr_helper_test.sh` runs every subcommand against a mock `curl`
(`test/fixtures/mr_mock_curl.sh`) that serves a numbered sequence of canned responses per URL, so every
verdict is driven through multi-poll scenarios. Two throwaway git repos back the real logic: a server
repo for the ancestry and merge-commit checks, and a bare remote whose `post-receive` hook records the
push options it receives. The suite runs inside `test/pr_helper_test.sh`, so it shares that gate and
shard. No external repository is touched. POSIX sh, Linux and macOS.
