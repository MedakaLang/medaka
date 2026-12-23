# Do agents do better with a Medaka MCP server? The M4 evaluation

Issue #4777. 378 counted runs, 126 in each of three arms.

## In short

- **The service did not make agents right more often.** Without a server 114 of 126 runs
  were correct, with the old server 115, with the service 115. No failure in any arm came
  from misunderstanding the program: the failed runs hit a time limit, gave a line number
  other than the one asked for, or answered one question whose rubric is unfair here.
- **The service costs context.** Its 16 tool descriptions add 8,928 tokens to every request,
  the old server's 8 add 2,519. Runs with the service read more input on 20 of 21 tasks
  than runs of the old server, by mean, and typically 36 percent (set 2) to
  47 percent (set 1) more than runs without one.
- **It may save time, mostly where a change must be checked.** Wall time was lower than
  without a server on most tasks, but close to the old server's, and the load of the box
  moves these numbers as much as the arms do.
- **In dollars the arms are even**, because repeated input is read from the cache.

## What was asked

Does an agent finish Medaka tasks more often, or faster and with less context, when it
has an MCP server beside its shell? The arms differ only in the MCP configuration:

| Arm | MCP server |
| --- | --- |
| shell | none |
| old | `medaka mcp` of the tree just before the service was merged, 8 tools |
| service | the installed agent service, 16 tools |

The service was built from commit `c1e2848314be3ade2a01647b32b210423e4dac50`, the merge of
`mcp/edit-test-loop` at `42dbfaa84`. Its compiler says `medaka 0.1.0-preview (c1e284831,
built 2026-12-22)`; the build id is
`ead893dd74833cca7888933ca5f9641027eec9becafef9d4fe7400e558e8b467`.

Everything else is the same: `claude -p` 2.1.354, `claude-sonnet-5-6`, medium effort, the
tools Bash, Read, Grep, Glob, Edit and Write, the old tree's `medaka` on PATH with the
library's sources and the documentation beside it, and 1.25 dollars at most. So in the service
arm the server answers with a newer compiler than the one on PATH. All arms get one added
paragraph that says where the compiler and the documents are. It does not mention MCP, and
no agent is told to use a server.

There are two sets of tasks, reported apart.

- **Set 1**, 12 tasks, 900 seconds each: the six of [M0](../mcp-m0-baseline/REPORT.md) word
  for word, and [six more](../../../scripts/mcp_bench/evaluation_tasks.json) on a small
  project with colliding names and on the compiler's sources.
- **Set 2**, [nine tasks](../../../scripts/mcp_bench/evaluation_tasks_2.json), 1800 seconds
  each. It was added because the shell and old arms had solved nearly all of set 1. It was
  written before the service arm ran on anything, and its difficulty was tried in the shell
  arm only, on four pilot tasks that are not counted. Eight tasks are on whole source trees:
  renames, a signature change, a missing instance, a new severity, affected tests, a
  hanging test, unused exports. Text search was expected to do as well on three of them. Ten tasks
  were considered and dropped; the file lists them with the reasons.

Prompts and expected answers were committed before the counted runs of their set. No answer
comes from an MCP tool. Programs grade all of set 2 and 18 of the 21 criteria of set 1's new
tasks. The rest, and the M0 tasks, were judged by `claude-opus-5-6`, which saw the question,
the criteria and the answer with tool names taken out, but not the arm.

Each task ran six times in each arm. Repetitions 1 to 3 of shell and old came first;
4 to 6 were shuffled together with all six of the service. At most four ran at a time. Each
run had a machine view of its own, without the repository, home directories, other runs or any
network but the model's API. [The harness](../../../scripts/mcp_bench/README.md#the-m4-evaluation)
has the details.

## Results

Means over six runs, with the lowest and highest in brackets. "Input" counts cached
tokens too, over all requests of a run. "MCP calls" is the mean per run, "tool errors" the
sum. A run that a limit stopped counts as not correct. Its turns and cost are unknown and
left out of those means, and its output tokens are counted too low.

### Set 1

| task, arm | correct | wall s | turns | input k | output k | $ | calls | MCP calls | tool errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| import-definition, shell | 6/6 | 6 (6–8) | 3.5 | 32 (26–37) | 0.5 (0.4–0.7) | 0.018 | 2.5 | 0.0 | 0 |
| import-definition, old | 6/6 | 4 (4–5) | 3.0 | 33 (33–33) | 0.3 (0.3–0.4) | 0.009 | 2.0 | 0.0 | 0 |
| import-definition, service | 6/6 | 4 (4–6) | 3.7 | 52 (52–53) | 0.4 (0.3–0.6) | 0.012 | 2.7 | 0.7 | 0 |
| shadow-references, shell | 6/6 | 7 (6–7) | 3.0 | 28 (27–28) | 0.7 (0.5–0.7) | 0.016 | 2.0 | 0.0 | 0 |
| shadow-references, old | 6/6 | 5 (5–6) | 3.2 | 33 (33–33) | 0.5 (0.4–0.6) | 0.011 | 2.2 | 1.2 | 0 |
| shadow-references, service | 6/6 | 5 (5–5) | 3.0 | 52 (52–52) | 0.4 (0.4–0.4) | 0.012 | 2.0 | 1.0 | 0 |
| stdlib-filter, shell | 6/6 | 12 (8–14) | 5.5 | 58 (39–66) | 1.5 (0.9–1.8) | 0.052 | 4.5 | 0.0 | 3 |
| stdlib-filter, old | 6/6 | 12 (9–13) | 4.8 | 69 (46–90) | 1.4 (1.1–1.6) | 0.056 | 3.8 | 0.5 | 4 |
| stdlib-filter, service | 6/6 | 11 (9–13) | 7.5 | 82 (77–101) | 1.3 (1.0–1.6) | 0.037 | 6.5 | 4.3 | 6 |
| repair-diagnostic, shell | 6/6 | 9 (8–9) | 4.0 | 40 (39–40) | 0.8 (0.7–0.8) | 0.024 | 3.0 | 0.0 | 0 |
| repair-diagnostic, old | 6/6 | 7 (7–9) | 5.5 | 48 (45–58) | 0.8 (0.7–0.9) | 0.018 | 4.5 | 2.3 | 12 |
| repair-diagnostic, service | 6/6 | 8 (8–9) | 4.7 | 74 (71–89) | 0.7 (0.6–0.9) | 0.019 | 3.7 | 1.3 | 7 |
| dispatch, shell | 6/6 | 18 (9–22) | 6.0 | 68 (40–86) | 2.0 (1.0–2.7) | 0.054 | 5.0 | 0.0 | 3 |
| dispatch, old | 6/6 | 18 (9–26) | 6.3 | 73 (46–106) | 2.0 (0.9–3.1) | 0.046 | 5.3 | 0.5 | 1 |
| dispatch, service | 6/6 | 14 (11–17) | 9.2 | 131 (91–153) | 1.6 (1.2–1.9) | 0.044 | 8.2 | 2.8 | 2 |
| worktree-validation, shell | 0/6 | 14 (11–18) | 4.5 | 44 (32–58) | 1.8 (1.4–2.2) | 0.042 | 3.5 | 0.0 | 0 |
| worktree-validation, old | 0/6 | 15 (13–17) | 4.0 | 49 (36–68) | 1.8 (1.6–2.1) | 0.039 | 3.0 | 0.0 | 0 |
| worktree-validation, service | 0/6 | 11 (9–12) | 3.2 | 48 (17–55) | 1.3 (1.1–1.5) | 0.024 | 2.2 | 0.5 | 0 |
| trace-reexport, shell | 6/6 | 12 (10–14) | 4.2 | 48 (43–56) | 1.2 (1.0–1.5) | 0.044 | 3.2 | 0.0 | 1 |
| trace-reexport, old | 6/6 | 10 (9–11) | 4.2 | 52 (51–53) | 1.0 (0.8–1.2) | 0.033 | 3.2 | 1.2 | 0 |
| trace-reexport, service | 6/6 | 8 (7–10) | 4.5 | 65 (55–75) | 0.9 (0.8–1.0) | 0.026 | 3.5 | 1.5 | 0 |
| uses-of-common-name, shell | 6/6 | 16 (14–18) | 4.0 | 54 (36–72) | 2.0 (1.6–2.4) | 0.083 | 3.0 | 0.0 | 0 |
| uses-of-common-name, old | 6/6 | 21 (14–26) | 5.2 | 63 (43–78) | 2.2 (1.9–2.6) | 0.065 | 4.2 | 0.7 | 0 |
| uses-of-common-name, service | 6/6 | 24 (23–25) | 4.0 | 67 (65–70) | 1.5 (1.3–1.6) | 0.061 | 3.0 | 2.0 | 0 |
| operator-instance, shell | 6/6 | 18 (16–20) | 4.5 | 57 (48–67) | 2.0 (1.8–2.2) | 0.054 | 3.5 | 0.0 | 0 |
| operator-instance, old | 6/6 | 16 (14–18) | 4.7 | 51 (42–58) | 1.8 (1.7–2.0) | 0.046 | 3.7 | 1.0 | 0 |
| operator-instance, service | 6/6 | 16 (13–22) | 5.3 | 76 (60–99) | 1.9 (1.5–2.6) | 0.045 | 4.3 | 1.7 | 0 |
| rename-export, shell | 6/6 | 26 (23–28) | 4.3 | 55 (49–66) | 2.0 (1.8–2.1) | 0.063 | 3.3 | 0.0 | 0 |
| rename-export, old | 6/6 | 24 (22–26) | 4.0 | 62 (60–64) | 1.9 (1.7–2.1) | 0.065 | 3.0 | 0.0 | 1 |
| rename-export, service | 6/6 | 25 (18–30) | 5.5 | 93 (87–111) | 1.9 (1.6–2.2) | 0.070 | 4.5 | 1.3 | 0 |
| change-signature, shell | 5/6 | 560 (163–900) | 8.0 | 147 (104–173) | 3.5 (0.0–4.5) | 0.147 | 6.8 | 0.0 | 3 |
| change-signature, old | 6/6 | 346 (56–687) | 6.7 | 135 (117–171) | 4.0 (3.4–4.6) | 0.127 | 5.7 | 0.0 | 0 |
| change-signature, service | 6/6 | 161 (71–350) | 8.0 | 190 (125–254) | 4.0 (3.1–4.6) | 0.136 | 7.0 | 1.3 | 0 |
| find-library-function, shell | 6/6 | 16 (13–19) | 6.7 | 92 (62–131) | 1.6 (1.3–1.8) | 0.063 | 5.7 | 0.0 | 3 |
| find-library-function, old | 6/6 | 16 (12–20) | 7.8 | 90 (62–125) | 1.7 (1.4–2.1) | 0.061 | 6.8 | 0.2 | 0 |
| find-library-function, service | 6/6 | 13 (11–16) | 7.0 | 113 (96–168) | 1.2 (1.1–1.7) | 0.044 | 6.0 | 2.3 | 1 |
| all m0, shell | 30/36 | 11 | 4.4 | 45 | 1.2 | 0.034 | 3.4 | 0.0 | 6 |
| all m0, old | 30/36 | 10 | 4.5 | 51 | 1.1 | 0.030 | 3.5 | 0.8 | 17 |
| all m0, service | 30/36 | 9 | 5.2 | 73 | 1.0 | 0.025 | 4.2 | 1.8 | 15 |
| all realistic, shell | 35/36 | 108 | 5.2 | 76 | 2.0 | 0.074 | 4.2 | 0.0 | 7 |
| all realistic, old | 36/36 | 72 | 5.4 | 76 | 2.1 | 0.066 | 4.4 | 0.5 | 1 |
| all realistic, service | 36/36 | 42 | 5.7 | 101 | 1.9 | 0.064 | 4.7 | 1.7 | 1 |

### Set 2

| task, arm | correct | wall s | turns | input k | output k | $ | calls | MCP calls | tool errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| rename-common-function, shell | 6/6 | 840 (247–1415) | 6.0 | 134 (59–181) | 3.0 (0.7–4.2) | 0.150 | 7.7 | 0.0 | 2 |
| rename-common-function, old | 6/6 | 713 (65–1244) | 7.7 | 173 (103–223) | 3.8 (3.5–4.4) | 0.137 | 6.7 | 0.2 | 3 |
| rename-common-function, service | 6/6 | 793 (172–1620) | 9.8 | 279 (215–327) | 3.7 (3.3–4.1) | 0.182 | 8.8 | 3.7 | 1 |
| rename-record-field, shell | 6/6 | 389 (347–421) | 9.3 | 250 (215–299) | 4.4 (3.7–5.1) | 0.205 | 8.3 | 0.0 | 0 |
| rename-record-field, old | 6/6 | 318 (217–433) | 10.5 | 291 (260–346) | 4.4 (4.0–5.5) | 0.205 | 9.5 | 0.3 | 2 |
| rename-record-field, service | 6/6 | 314 (247–426) | 14.8 | 429 (381–476) | 5.2 (4.9–5.5) | 0.242 | 13.8 | 6.3 | 20 |
| change-common-signature, shell | 6/6 | 328 (266–479) | 7.3 | 131 (117–148) | 3.7 (3.3–4.2) | 0.121 | 6.3 | 0.0 | 5 |
| change-common-signature, old | 6/6 | 251 (83–340) | 7.0 | 140 (113–173) | 3.5 (2.9–4.0) | 0.120 | 6.0 | 0.0 | 1 |
| change-common-signature, service | 6/6 | 251 (80–852) | 9.3 | 223 (170–325) | 3.5 (3.1–4.2) | 0.162 | 8.3 | 3.5 | 3 |
| needs-an-instance, shell | 6/6 | 207 (119–271) | 7.8 | 168 (114–261) | 7.4 (5.9–8.3) | 0.185 | 6.8 | 0.0 | 0 |
| needs-an-instance, old | 6/6 | 287 (164–741) | 8.2 | 199 (95–320) | 7.0 (5.6–9.4) | 0.185 | 7.2 | 0.0 | 2 |
| needs-an-instance, service | 6/6 | 188 (163–235) | 7.3 | 217 (153–307) | 6.8 (5.7–7.6) | 0.173 | 6.3 | 0.0 | 1 |
| add-severity, shell | 3/6 | 1764 (1604–1800) | 19.7 | 1093 (856–1453) | 6.3 (0.1–13.6) | 0.536 | 21.5 | 0.0 | 4 |
| add-severity, old | 4/6 | 1677 (1424–1800) | 14.8 | 805 (235–1245) | 6.1 (0.1–14.3) | 0.503 | 18.2 | 0.2 | 2 |
| add-severity, service | 3/6 | 1534 (444–1801) | 11.7 | 916 (184–1674) | 3.9 (0.1–11.3) | 0.477 | 20.7 | 2.5 | 5 |
| dispatch-table, shell | 4/6 | 32 (25–41) | 5.0 | 67 (46–130) | 3.5 (2.6–4.4) | 0.085 | 4.0 | 0.0 | 1 |
| dispatch-table, old | 3/6 | 35 (29–39) | 5.0 | 78 (57–133) | 3.8 (2.8–4.3) | 0.080 | 4.0 | 0.0 | 4 |
| dispatch-table, service | 4/6 | 27 (21–38) | 4.5 | 87 (58–112) | 3.6 (2.5–5.2) | 0.068 | 3.5 | 0.7 | 2 |
| affected-tests, shell | 6/6 | 20 (18–23) | 5.5 | 72 (59–101) | 2.6 (2.2–2.8) | 0.069 | 4.5 | 0.0 | 2 |
| affected-tests, old | 6/6 | 17 (15–22) | 4.8 | 67 (52–87) | 2.2 (1.9–2.7) | 0.053 | 3.8 | 0.0 | 2 |
| affected-tests, service | 6/6 | 17 (14–19) | 5.0 | 103 (80–124) | 2.1 (1.8–2.3) | 0.057 | 4.0 | 0.0 | 2 |
| tests-with-a-hang, shell | 6/6 | 364 (248–665) | 7.5 | 131 (84–167) | 3.7 (3.0–4.4) | 0.119 | 6.5 | 0.0 | 2 |
| tests-with-a-hang, old | 6/6 | 399 (276–666) | 7.3 | 140 (109–187) | 3.2 (2.6–3.9) | 0.115 | 6.3 | 0.0 | 0 |
| tests-with-a-hang, service | 6/6 | 574 (329–802) | 7.5 | 195 (136–358) | 3.2 (2.6–4.7) | 0.130 | 6.5 | 1.2 | 1 |
| unused-exports, shell | 6/6 | 242 (16–489) | 6.5 | 102 (36–125) | 3.5 (1.9–4.4) | 0.090 | 5.5 | 0.0 | 0 |
| unused-exports, old | 6/6 | 17 (12–23) | 4.2 | 64 (42–102) | 2.0 (1.6–2.5) | 0.076 | 3.2 | 0.0 | 1 |
| unused-exports, service | 6/6 | 20 (14–27) | 4.8 | 104 (63–191) | 2.4 (1.7–3.1) | 0.079 | 3.8 | 0.5 | 0 |
| all harder, shell | 49/54 | 465 | 7.6 | 239 | 4.2 | 0.152 | 7.9 | 0.0 | 16 |
| all harder, old | 49/54 | 413 | 7.4 | 217 | 4.0 | 0.151 | 7.2 | 0.1 | 17 |
| all harder, service | 49/54 | 413 | 8.1 | 284 | 3.8 | 0.157 | 8.4 | 2.0 | 35 |

Every run is in [`results.json`](results.json), with each criterion, the tool calls by name
and the answer.

### What failed

| | shell | old | service |
| --- | --- | --- | --- |
| `worktree-validation`, criterion on freshness | 6 | 6 | 6 |
| `add-severity`, stopped at 1800 s | 3 | 2 | 3 |
| `change-signature`, stopped at 900 s | 1 | 0 | 0 |
| `dispatch-table`, wrong line | 2 | 3 | 2 |
| all | 12 | 11 | 11 |

- `worktree-validation` wants `MEDAKA_STRICT=1`, which only this repository's instructions
  for agents describe, and a trial does not have them. The task is wrong for this setting. Its rows stay.
- All nine stopped runs had met every criterion when they were stopped. They were still
  checking their work. They count as failures because the agent never said it was done.
- The seven failures of `dispatch-table` all name the right `impl` for question 14 but give the
  line of its method (18), where the prompt asks for the line of the header (16). One of them, in
  the old arm, did so in nine of its 15 answers. The other six missed one of 15.
- In the other tasks of set 2 no run in any arm missed a place or reported a wrong one, so the
  partial credit recorded for them has nothing to show.

So set 2 did not separate the arms by correctness either. This model does these tasks
right with a shell, given time.

## Context

The first request of a run tells what a server's presence costs before it is used. The difference
to the shell arm was the same on every task.

| | shell | old | service |
| --- | --- | --- | --- |
| tokens added to every request | 0 | 2,519 | 8,928 |
| requests per run, set 1 (M0 / new) | 4.2 / 4.9 | 4.0 / 4.6 | 4.0 / 4.4 |
| input per run, set 1 (M0 / new), k | 45 / 76 | 51 / 76 | 73 / 101 |
| ... without the descriptions, k | 45 / 76 | 41 / 64 | 38 / 61 |
| requests per run, set 2 | 8.3 | 7.5 | 7.7 |
| input per run, set 2, k | 247 | 235 | 305 |
| ... without the descriptions, k | 247 | 216 | 236 |

Without its descriptions the service would have read less than the shell arm on set 1 and about
as much on set 2. What its answers save is less than what its descriptions cost. The dollars are even
(11.56, 11.30 and 11.17 for the runs whose cost is known), since cached input costs a tenth, and runs of
one arm read each other's cache.

## Time

Ratio of the service's wall time to the other arm's, medians per task, geometric mean over the
tasks. Below 1 the service was faster.

| | all repetitions | only those run beside the service |
| --- | --- | --- |
| set 1, against shell | 0.77 (faster on 11 of 12 tasks) | 0.74 (10 of 12) |
| set 1, against old | 0.89 (6 of 12) | 0.95 (7 of 12) |
| set 2, against shell | 0.64 (7 of 9) | 0.62 (8 of 9) |
| set 2, against old | 0.89 (5 of 9) | 0.87 (4 of 9) |

These need care. The box was shared, and the same task in the same arm took up to 31 times as
long in one run as in another. Most of a long run is the compiler checking and testing. The ratio for
set 2 against shell also leans on `unused-exports`, where five of six shell runs compiled a
copy to confirm their list and no run of the other arms did. The old arm called no tool of its server
there, so the server's answers cannot be the reason.

One gain has a visible cause. On `change-common-signature`, `medaka_check` on many files in one
call took the place of a shell loop that checks them one after another: three of the six runs
needed no such loop and ended in 80 to 86 seconds, a fourth in 133. The shell arm took 266 to 479 seconds, the
old arm 83 to 340. `rename-common-function` shows the same in two runs (172 and 191 seconds); the
other four ran the loop anyway and took 677 to 1620.

## Were the tools used?

| runs with an MCP call | old | service |
| --- | --- | --- |
| set 1 | 33 of 72 | 65 of 72 |
| set 2 | 4 of 54 | 28 of 54 |

The service was called 235 times: `medaka_check` 45, `medaka_test_job` 39, `medaka_symbols` 32,
`medaka_explain_dispatch` 23, `medaka_search` 22, `medaka_references` 21, `medaka_rename` 19,
`medaka_definition` 13, `medaka_fmt` 8, and 13 of four others. `medaka_preview_edit`,
`medaka_implementations` and `medaka_test` were never called. The old server was called 49 times.

## Where the service lost

- **Context**, on every task against the shell but `add-severity`, where stopped runs blur the count.
- **`rename-record-field`: `medaka_rename` refused in all six runs** (`undecidedField`), because the
  module declares another field of that name. The refusal is honest, but the agents then did the rename
  by hand. Those runs read 429,000 tokens on average, against 250,000 in the shell arm, in 14.8
  turns instead of 9.3. They were not slower.
- **`rename-common-function`: one of seven `medaka_rename` calls ran 300 seconds and ended with
  "did not answer in time".** The agent asked again and got the answer in 81 seconds. The others took
  about 70 seconds. The tool returns the edits (27,000 characters here) and does not apply them.
  In all six runs the agent then made them with a script of its own.
- **`tests-with-a-hang` was slowest in the service arm**: 574 seconds on average against 364 and 399.
  Four of its six runs never called the server and spent the time in shell loops. The two that used `medaka_test_job`
  took 329 and 541 seconds. That is no evidence for or against the tool.
- **`needs-an-instance` and `affected-tests`**: no run called the service at all, and it still cost
  its descriptions.
- `medaka_symbols` took about 12 seconds in a typical call on the compiler's sources. Text search does
  it at once.

On `dispatch-table` the three service runs that called `medaka_explain_dispatch` were all correct,
and one of the three that did not was. With three runs each that may be chance, and the
error is about a line number, not about dispatch.

No call returned a wrong answer that was noticed, but answers were not checked one by one.
One other call failed, with "Connection closed", when the time limit ended its run.

## Faults and corrections

- The memory limit of 6 GB stopped one run of `add-severity` in the shell arm. It was raised to 10 GB,
  and the run set aside and repeated. One run of the old arm began under the lower limit.
- One check of `add-severity` asked for a function an agent had rightly renamed, and the key of
  `tests-with-a-hang` counted a test that fails only sometimes. Both were corrected after repetitions
  1 to 3 of shell and old, before the service ran, and the stored outcomes graded again.
  `results.json` keeps the first verdicts. No prompt or tool was changed.
- The time limits were too short for `add-severity`: 8 of its 18 runs were stopped.
- Before the counted runs, the four pilots of set 2 ran once in the service arm to see that it works. Three
  passed; `pilot-constructor` was stopped at 900 seconds with the right files, as in the shell arm.

**The judge.** Of the 84 answers judged in this round, 18 were compared by hand with their
verdicts: 11 drawn from those that passed and 7 of the 12 that had a failed criterion. No verdict that decides
whether a run is correct was found wrong. The criterion `identity` of `worktree-validation` is judged
unevenly: much the same words passed in one run and failed in others. In the first round 14 of 42 were compared, with the same
result. The checker was the agent that wrote the tasks, and could see the arm.

**Credentials.** The CLI's credentials file is readable in a trial. All 980 files of transcripts,
results, logs, this report's data and the harness were compared with the secret values in it. None was found.
The only matches are the file's name, in the harness itself.

**Cost.** The CLI reported 37.02 dollars for everything: 34.03 for the counted runs, 2.08 for the judge, 0.91
for pilots. 13 stopped runs report no cost. Counted at their cap of 1.25 each, the total is at most 53.27 of the 60 allowed.

## Changed since the runs

The tool descriptions were shortened after the runs, because of the cost found here: most of them
repeated what their arguments say, and two arguments are described again in every tool. They now add
6,600 tokens to a request instead of 8,928, measured the same way, on one request without a task.
The runs were not repeated, so every other number in this report is about the longer texts, and
whether the shorter ones change how often a tool is used is not known. Still open: the
`rename-record-field` refusal, the time of a wide `medaka_rename`, and the 12 seconds of a
`medaka_symbols` call on the compiler's sources.

A reading of the raw transcripts on 2026-12-22 added three facts about how the runs
were made, and none of the numbers above changes with them:

- **No model was shown a text summary of a successful call.** When a result has both
  `structuredContent` and text, Claude Code 2.1.354 gives its model the JSON document
  and not the text; only an `isError` result is shown as text. The summaries were
  written to be the short form, and the runs measured the long one. Since then the
  text is the whole answer, and the document is sent only under
  `MEDAKA_MCP_STRUCTURED` ([MCP.md](../../ops/MCP.md), "The form of a result").
- **The harness kept every description in every request.** It started the agent with a
  `--tools` list (`scripts/mcp_bench/evaluate.py`), under which the client cannot hold
  descriptions back until a tool is searched for, as it does by default. How much of
  the 8,928 tokens a default session pays was not measured.
- **Most of the time was in `medaka check` and `medaka test`**, in every arm: about
  three quarters of the wall time, in shell loops over files in the shell arm (58 to
  61 seconds a call) and in `medaka_check` in the service arm (17 seconds a call).

The `rename-record-field` refusal is closed: a field that shares its name is renamed
where the compiler's check says its record is the one read. On the task's own sources
one call makes the reference's 63 edits in 4 files (43, 1, 14 and 5) in 1 minute 53
seconds, measured once, as a dry run on a later tree. `medaka_rename` and `medaka_fmt`
now write the files. The runs were not repeated.

## What these numbers can and cannot show

- Six of six right fits any true rate from 61 percent up (one-sided 95 percent bound), so a single task
  says little. Over set 2, with 49 of 54 in each arm, a true difference of about 11 points either way would not be
  excluded. The runs of one task are also not independent evidence about other tasks.
- The token differences are large, steady and have a known cause. The time differences
  against the old server are within what the box does by itself.
- The tasks are again too easy, or the model too good, to show a gain in correctness. That does not show that
  there is none on harder work, or for a weaker model or lower effort.
- The projects have no instructions for agents, and nobody told the agents that the service
  exists. A project that does so would see it used more, for better or worse.
- Each run is one short task. A long session pays for the descriptions with every request too, but could
  reuse the server's warm state, which these runs hardly could.
- The author of the tasks is an agent of the same model family as the judge and the subjects.
