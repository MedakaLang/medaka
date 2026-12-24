# MCP baseline task contracts

Interactive operation measurements use `operations.py --interactive-root ROOT
--output PRIVATE_RAW`. `measure_matched` runs five repetitions per case/arm,
alternates trace order, and uses one pinned compiler/stdlib for both arms. With
`interactive=True`, `run_process` forwards streaming stdin through the namespace
supervisor and waits for a validated response with the exact ID before sending
the next request. `exchange_callback` receives monotonic send/receipt offsets
and RTTs; initialization stays separate from queries. `before_request` supports
the same-session changed-file control in the host-owned disposable workspace.

`resource_callback` receives cumulative cgroup CPU nanoseconds and peak memory
charge bytes, or explicit unavailability reasons. Accounting includes supervisor
after migration, namespace init, worker and descendants, excluding the external
collector. Peak memory charge is not RSS. Root-only
`MEDAKA_MCP_CGROUP_PARENT` can select an existing private cgroup delegation with
memory enabled; the collector changes only its unique child. Portable worker-only
resource fields in version-2 Runs retain their existing unavailable meanings.

Budget schema version 2 extends version 1 with measured serial query latency,
same-binary absolute trace-delta guardrails, `peak_memory_charge_bytes` and
`input_tokens_context_proxy`. Every measurement requires a supported method,
nonzero sample count, observed maximum bounded by the limit, and an artifact
SHA-256. Missing/null evidence and false unavailable claims fail validation.
Private context occupancy (`context_usage`) stays unavailable; host-accounted
cumulative input tokens are only a context-cost proxy. `report.py` compacts raw
interactive evidence by an allowlist and computes ranges/maxima plus signed
matched deltas. It does not compute p95 from five samples or grade semantics
from arm parity. [Operation methods](../../docs/findings/mcp-m0-baseline/OPERATIONS.md)
record host scope, controls and reproduction commands.

`tasks.json` contains six independent tasks. Each `files` mapping is a trial
workspace, `prompt` and control questions are given to the agent, and `rubric`
plus control answers and their bases stay outside that workspace. A grader
checks each criterion and each control independently against its answer and
records pass/fail; unsupported capability is an outcome, not a pass or an
exclusion. Do not give the agent this directory or copy the task JSON into the
workspace. The `materialize` function in `schema_test.py` demonstrates this
boundary; production trial infrastructure must use the same allowlist and a
fresh isolated destination. It must not expose the checkout containing rubrics.
No task executes a model. Do not derive expected answers from MCP responses.
The compiler-edit scenario asks for a validation procedure; the grading rubric
requires the B-specific build and identity, not execution of a compiler edit.

All records are closed objects: missing or extra fields fail validation.
`validate_task` requires `id`, `category`, `prompt`, `files`, `controls`, and
`rubric`; controls contain `id`, `question`, `answer`, `basis` and rubric
criteria contain `id`, `answer`, `basis`. Files have safe relative paths.

Version 1 `validate_event` requires `schema_version`, `session_id`,
`request_id`, `tool`, `classification` (`probe` or `organic`), `event`
(`start`, `finish`, `protocol`, `cancel_requested`), `outcome`, `duration_ns`,
and `response_bytes`. A finish has a success, tool_error or protocol_error
outcome and nonnegative duration and response size. Other events require null
outcome and measurements. Request identifiers are server-generated sequence
numbers, never client request IDs. Session identifiers are supplied by the
collector. A cancel request is not evidence of cancellation.

Version 1 `validate_run` requires `schema_version`, `run_id`, `task_id`, `arm`,
`outcome`, `attempted`, `completed`, `passed`, `failed`, `skipped`.
Outcomes are success, incorrect, unsupported, startup_failure, tool_error,
protocol_error, crash, timeout, cancelled, observer_failure. Counts are
nonnegative integers, completed = passed + failed, attempted = completed +
skipped. Success requires at least one pass and no failures or skips. The
collector may need a versioned extension for resource metrics and detailed
protocol failures; these are not represented by this minimal schema.

Run `python3 -m unittest discover -s scripts/mcp_bench -p '*_test.py'`.

`collect.run_process(command, environment, transcript, limits)` runs newline
JSON-RPC bytes in a fresh temporary workspace under Linux cgroup v2 and a
private PID/mount namespace. It requires root authority, a root-owned writable
current cgroup delegation with `cgroup.kill`, namespace creation/mount authority,
and permission to drop user/group credentials. Missing authority returns
`unsupported` before executing the worker. Root UID alone does not establish
support. Other platforms return `unsupported` before launch; macOS remains
unimplemented and unvalidated.

The worker has a leased unprivileged UID, no supplementary groups or capabilities,
and `no_new_privs`; its cgroup mounts are read-only. It cannot signal its root
namespace init or address processes in another run's PID namespace. The collector
keeps the deadline outside this boundary, kills only its unique cgroup on every
exit, and waits for the kernel's `populated=0` acknowledgement before removal.
Namespace PID 1 exiting makes the kernel kill and reap the remaining namespace
members, including detached double forks. The private supervisor's environment
is fixed; the caller's explicit environment reaches only the unprivileged worker.
This process boundary does not provide a general filesystem or network sandbox.
Workers retain read access to public host files; do not put private grading
material in publicly readable host paths.

The required `compiler-soundness` CI job runs
`sudo env MEDAKA_MCP_REQUIRE_AUTHORITY=1 sh test/diff_compiler_mcp_collector.sh`
on `ubuntu-latest`. It assumes sudo grants root,
a writable private cgroup v2 delegation, cgroup.kill, PID/mount namespace and
credential-drop authority. Missing cgroup authority fails the suite; missing
namespace or credential authority fails the actual process tests. GitHub Actions
runner support for these assumptions must be validated by the orchestrator's CI.
For a bounded local host check use the same command under a five-minute timeout.

Host acceptance requires running the suite with those authorities. A restricted
run explicitly skips process tests when cgroup authority is unavailable while
still testing schema, reconciliation, and fail-before-launch behavior. Skips are
not evidence that host process containment passed. The environment contains only PATH and a private HOME plus the
explicit `environment` mapping. Pass a validated task as `limits["task"]` to
materialize its files and questions, without answers or rubric, into the workspace.
The collector returns a validated run without payloads. A caller that needs
answer comparison can supply `response_callback` in `limits`; this callback
receives sensitive responses and must keep them private. `trace=False` selects
an uninstrumented worker. Timeout and observed cancellation are distinct from
`cancel_requested` telemetry. Invalid protocol output is a protocol error;
missing or malformed telemetry and collector output limits are observer failures.

Version 2 run records extend version 1 with monotonic `wall_ns`, and explicit
`cpu_ns`, `peak_rss_bytes`, `resource_scope`, and `resource_reason`. The last
is a mapping from each resource metric to its unavailability reason, or null
when measured. Nonnegative values use nanoseconds and bytes respectively and
the named scope. On both Linux and macOS the portable collector reports CPU
and peak RSS unavailable for the worker process tree; it does not attribute
process-wide aggregate measurements to a run. Wall time includes process startup
and observation. `summarize` retains each metric value, scope, and reason.

`trials.py` provides pure preparation and import; it does not launch an agent or
assert that arm isolation is enforceable. `trial_manifest` exports only source
files, neutral prompt and control IDs/questions, with a fixed 600-second and
30-call limit. The host must enforce the limits and record attempts separately
from admissions. `import_transcript` returns a `trial-run-1` record containing
one or two attempts; a second attempt is accepted only after an infrastructure
error. Each attempt carries its outcome, answer, raw request/result bytes, actual
usage counters (null when unavailable), a completeness flag and a SHA-256
content reference to retained evidence. The caller owns persistence and must
verify that the referenced artifact matches its digest. Raw bytes require a
lossless encoding when persisted as JSON. An unknown outcome stays unknown.

`grade` consumes independent per-criterion and per-control judgments, each
with its task-spec basis and content-addressed evidence reference. The caller
must independently inspect the answer and artifacts against that basis; the
function cannot establish the truth of a supplied judgment or verify a digest.
Missing judgments and missing answers produce an unknown verdict, wrong controls
produce an incorrect verdict, and all criteria and controls remain in the
reported denominator. The task rubric and control answers stay outside the
trial workspace. No trial records are created by these functions.

`trial_host.py` is the trusted Linux launcher. The same campaign orchestrator
calls `launch(spec, output, cli, cli_hashes, original, original_hashes, auth_file)`
serially; this module does not schedule corpus tasks or grade answers. Use a
fresh, nonexistent output path. The caller supplies the neutral `trial_manifest`
and verified installed-distribution fingerprint maps, never the task rubric.
The launcher pins Codex CLI 0.166.0, Terra/high and the 600-second/30-admission
budget. `seconds` may shorten the deadline for synthetic controls. The clock
starts before sandbox and app-server setup. An independent watchdog closes
admission, interrupts the turn and kills active namespace roots at expiry or
budget exhaustion. Namespace PID teardown kills detached descendants. Attempts,
admissions, denials and dispatched operations are distinct recorded quantities.
Exhaustion can cancel already-admitted operations before dispatch or completion.

Build the identical shell toolchain for both arms in its own scratch checkout:

```text
python3 scripts/mcp_bench/build_cli_artifact.py /absolute/repository /new/scratch/artifact
```

The helper checks out baseline `0d10b7998`, removes the MCP module import and
server entry point in that scratch compiler, formats/lints, then builds normally.
It records the exact source patch, source identity, toolchain versions and every
installed-file hash. It does not borrow an emitter. Installed files are the
new CLI, its own built emitter, baseline stdlib and C runtime. Generated prelude
interface/tree/decl caches are omitted: their compiler fingerprint differs between
the preserved server and the CLI artifact. Goldens are omitted from the install.
Keep the original uninstrumented binary unchanged. The trusted MCP distribution
uses that preserved binary, with the same stdlib/runtime and built emitter;
record its file hashes separately. The preserved binary's expected SHA-256 is
`4b05aab61552d290a0e33d2b6f2f825290ecc61e24d9138f7fbaa829a19ee503`.

Both shell arms mount only system tools/libraries, a private proc/dev/tmp, one
fresh workspace, and the same read-only CLI distribution. Network, mount, user
and PID namespaces are fresh and capabilities are dropped. The original MCP
distribution is mounted only in the enabled arm's separate broker namespace;
the broker's private stdio is available only to trusted callbacks. MCP tools are
discovered from the real server's `tools/list`, using protocol `2024-11-05`.
Direct/copied/renamed CLI execution cannot restore its omitted server entry point.
No source checkout, campaign directory, home, auth store, grading material or
sibling workspace is mounted. Authentication is referenced only from the fresh
trusted app-server home; native shell, apps, plugins, web and multi-agent tools
are disabled. Dynamic shell/MCP callbacks reserve budget before dispatch.
Missing namespace authority or mismatched artifact hashes fails before agent
launch. The host is Linux-only; macOS is unavailable.

Each attempt retains app-server JSONL, host admissions/dispatch/results JSONL,
generated protocol schema fingerprints, result files and `summary.json` outside
the sandbox. Request/result bytes use base64. Account metadata notifications are
redacted. `result_bytes` counts callback payload bytes successfully written to
app-server stdio; each result separately records delivery. The transcript is the
authority for emitted wrappers and requests, including rejected callbacks.
Token counts come directly from `thread/tokenUsage/updated`; interruption leaves
`usage_complete=false` and preserves the last update, or null if absent. Private
model read/context counters, CPU and process-tree peak RSS remain unavailable
(null); context-window capacity is not a usage measurement. The caller must
retain and verify the returned JSONL hashes before importing or grading.
`run_with_retry` retains attempt 1 and permits exactly one fresh attempt after
`infrastructure_error`; task failures, cancellation, timeout and denials do not
retry. It records prelaunch infrastructure exceptions as well.

The existing collector gate discovers `trial_host_test.py`. Default runs execute
deterministic budget, artifact, workspace and retry controls and explicitly skip
privileged host tests. On an authorized Linux host with Codex installed, run:

```text
MEDAKA_TRIAL_REQUIRE_AUTHORITY=1 python3 -m unittest discover -s scripts/mcp_bench -p trial_host_test.py -v
```

This adds namespace/network canaries and scaled deadline controls, including a
synthetic app-server stream exercising the complete watchdog and detached child
cleanup. It does not execute a model. Actual tiny non-corpus model controls and
their immutable evidence belong to the campaign directory. A privileged test
skip does not establish isolation support.

## The M4 evaluation

`evaluate.py` answers a different question than the M0 tools above: whether an agent
finishes tasks more often, or with less time and context, with an MCP server than
without. It ran `claude -p` with `claude-sonnet-5-6` on the six tasks of `tasks.json` and
the six of `evaluation_tasks.json`, in three arms that differ only in the MCP
configuration: none, the old `medaka mcp`, and the installed agent service.
Method and results are in the
[report](../../docs/findings/mcp-m4-evaluation/REPORT.md).

- Each trial is a transient systemd unit with an empty `/root`, `/home`, `/var`, `/tmp`
  and `/run`, no network but a relay to the model's API, and a memory limit.
  `evaluate.py isolation` prints what a trial can reach.
- `evaluation_tasks.json` holds the small project, the prompts, the checks, the source
  of every expected answer (`basis`) and a reference solution.
  `evaluate.py check` requires that each reference passes and that an untouched
  workspace fails; it runs no model.
- `grep_should_do` marks the tasks on which text search was expected to do as well as
  a semantic tool. It was set before the first run.
- Under `--root` it expects `install/old`, a release tree of the compiler on PATH with
  the documents of the agent service in `docs/`; `install/service`, the prefix the agent
  service was installed in; and `compiler/`, the compiler's sources without `seed/`,
  `*.md` and `*.golden`.
- `run` skips trials that have a result, so an interrupted series goes on where it
  stopped, and starts none that could take the spending past `--budget`.

Fixed before the first counted run, after a pilot of two tasks in the shell and old arms:
six repetitions of each task and arm; repetitions 1 to 3 of the shell and old arms first,
and 4 to 6 of them interleaved with all six of the service arm, whose build comes later.
Pilot runs are not counted. Of the M0 tasks, text search was expected to do as well on
all but `worktree-validation`, which is about neither.

`evaluation_tasks_2.json` is a second set of nine tasks. It was written after the shell
and old arms had solved almost all of the first set, which left nothing to tell the arms
apart, and before the service arm ran on anything. The first set was not changed. Eight
of the nine tasks work on whole source trees: `compiler/`, and `pds/`, the server of this
repository without its scripts and without the tests that need them.

- Every criterion of this set is graded by a program. A failed one records how many places
  were missed or wrong, so a run that found 17 of 19 differs from one that found none.
- Four pilot tasks of the same kinds on other names (`pilots` in the file) were run once,
  in the shell arm only, to see how hard and how dear such tasks are.
  Later they ran once in the service arm, to see that the installed service answers in a trial.
- `considered_and_dropped` lists the tasks that were not used, with the reason.
- A trial of this set may take 1800 seconds instead of 900. The two pilots that edit the
  compiler had the right files but were still checking them when their 900 seconds ended.
- A run that a limit stopped counts as not solved in every set, even if its files are
  right; its criteria are still recorded. One run of the first set was stopped, eight of this.
- Two faults of the harness showed in the first counted runs. The memory limit of
  6 GB, which also holds what an agent copies to `/tmp`, stopped a run; it is 10 GB now,
  and that run is kept aside under `void/` and was repeated. And one check of
  `add-severity` asked for a function the agent had rightly renamed; it now passes such an
  answer. `regrade` applied the corrected check to the stored outcomes and keeps the first
  verdicts beside the new ones. No prompt was changed. One more
  answer key was wrong: `tests-with-a-hang` counted a test that compares amounts of
  allocated memory and fails only in some runs; naming it is now neither required nor wrong.
- Repetitions are planned as for the first set. `run --mix
  shell:4,5,6/old:4,5,6/service:1,2,3,4,5,6` shuffles repetitions that differ by arm
  into one queue.

The CLI's credentials file is readable in a trial. After each trial `run` compares the
transcript and the result with the strings in that file, replaces any it finds, and says
so in the result (`credentials_seen`).

## The next evaluation

It runs three arms: `shell` (no server), `tree` (`medaka mcp` of the compiler under test,
six tools, started directly) and `service` (the installed agent service). `--tree-root`
names a release tree with `medaka` at its top; a trial mounts it at `/opt/medaka-tree`.
The `medaka` on PATH is `install/old` under `--root` in every arm, so build `install/old`
and `install/service` from the same commit as `--tree-root`. Otherwise a server arm
answers with another compiler than the one the agent runs in the shell.

Each command below spends money. A new `--root` starts the spending count at zero;
`--budget` is the most that all labels under one root may cost.

With tool search on:

```sh
python3 scripts/mcp_bench/evaluate.py run --root /var/tmp/mcp-eval-2 --label search \
  --arms shell,tree,service --reps 1,2,3 --tool-search true \
  --tree-root /var/tmp/mcp-eval-2/install/tree
```

With the weaker model:

```sh
python3 scripts/mcp_bench/evaluate.py run --root /var/tmp/mcp-eval-2 --label search-haiku \
  --model claude-haiku-5-5 --arms shell,tree,service --reps 1,2,3 --tool-search true \
  --tree-root /var/tmp/mcp-eval-2/install/tree
```

Then `judge` and `report`, each with the same `--root` and `--label`.

This is the series of [the second evaluation](../../docs/findings/mcp-second-evaluation/REPORT.md).
Before a series, run `evaluate.py check` with the toolchain under test: it exits 1 when a
reference solution fails. The workspace trees under `--root` are sources of one commit, and
a later compiler may not accept them. The second evaluation could not test a commit of main
for that reason. Cut the workspace from the commit under test, and write the keys again.

A fourth arm, `before`, runs the `medaka mcp` of an earlier release tree, named by
`--before-root` and mounted at `/opt/medaka-before`, so that a series can set a changed
server beside the one an earlier series measured on the same day and box. The `medaka` of
its shell is still `install/old`. `evaluation_tasks_3.json` holds one task,
`uses-of-record-field`, written after `medaka_find` learned to decide the uses of a record
field and for that capability; its key is the lines that the reference solution of
`rename-record-field` changes.

`--tool-search` sets `ENABLE_TOOL_SEARCH` (`true`, `auto`, `auto:N` or `false`) in the
trial. For any value but `false` it also adds `ToolSearch` to the trial's `--tools`:
Claude Code loads every MCP tool upfront when that list leaves it out, whatever the
variable says. The default is `false`. To see that descriptions are held back, compare
`first_request_input_tokens` in the results of a server arm and of the shell arm, before
running a whole series.

A label holds the runs of one model and one tool search setting, and `run` refuses to add
others to it. Every result records both. A result without them is read as
`claude-sonnet-5-6` with tool search `false`. `report` prints one set of tables for each
combination and says when there is more than one.

### The paired table

The first table of a report gives each arm's median wall seconds and tokens for each task,
and for each set the median of those over the tasks that every arm ran. "uncached input"
is input not read from the cache, cache writes included. The correct count is the guard: a
cheaper arm that is less often correct is not ahead. "stopped" counts runs that a limit
ended; their time and tokens are in the medians and are less than what finishing needed.

The second table compares two arms task by task. A cell such as `-33 (7:2)` in the row
`service - shell` says that the median over tasks of (service's median - shell's median)
is -33, that the service is lower on 7 tasks and the shell on 2. Ties are in neither
count. A busy box raises both arms of a task together, so this table holds up better than
the arms' own figures. It does so only within one label, whose queue interleaves the arms;
do not compare times between labels. A difference whose two counts are close is not a
difference.
