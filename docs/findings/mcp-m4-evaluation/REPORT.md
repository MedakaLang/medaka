# Do agents do better with a Medaka MCP server? The M4 evaluation

Issue #4777. **Incomplete: the agent service has not been run yet.** This version has
the first half of the runs without a server and with the old one. The runs of the
service, and three more of these two arms beside them, are to follow.

## What was asked

Does an agent finish Medaka tasks more often, or faster and with less context, when it
has an MCP server beside its shell? Three arms that differ only in the MCP
configuration:

| Arm | MCP server |
| --- | --- |
| shell | none |
| old | `medaka mcp` of the tree just before the service was merged, 8 tools |
| service | the installed agent service (not run yet) |

Everything else is the same: `claude -p` 2.1.354, `claude-sonnet-5-6`, medium effort, the
tools Bash, Read, Grep, Glob, Edit and Write, the old tree's `medaka` on PATH with the
library's sources and the documentation beside it, 900 seconds and 1.25 dollars at most.
All arms get one added paragraph that says where the compiler and the documents are. It
does not mention MCP. No agent is told to use a server.

The tasks are the six of [M0](../mcp-m0-baseline/REPORT.md), word for word, and six more:
three on a project of 13 small files with names that collide, two on a copy of the
compiler's own sources, one on a program of one file. They are in
[`evaluation_tasks.json`](../../../scripts/mcp_bench/evaluation_tasks.json) with the
origin of each expected answer. The prompts, the answers and which tasks text search
should do as well on were committed before the first run. No answer comes from an MCP
tool. Programs decide 18 of the 21 criteria of the new tasks. The other three, and those
of the M0 tasks, need reading: `claude-opus-5-6` judged them, seeing the question, the
criteria and the answer with tool names taken out, but not the arm.

Each run had a machine view of its own: no repository, no home directory, no other run,
no network but the model's API, 6 GB of memory. From inside one it was checked that
these cannot be reached and that the agent's context holds no CLAUDE.md, memory or
account data. [The harness](../../../scripts/mcp_bench/README.md#the-m4-evaluation)
has the details.

## Results so far

Means over three runs. "Input" counts cached tokens too, over all turns.

| task, arm | correct | wall s | turns | input k | output k | $ | calls | MCP calls | tool errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| import-definition, shell | 3/3 | 6 | 3.0 | 28 | 0.4 | 0.017 | 2.0 | 0.0 | 0 |
| import-definition, old | 3/3 | 4 | 3.0 | 33 | 0.3 | 0.008 | 2.0 | 0.0 | 0 |
| shadow-references, shell | 3/3 | 7 | 3.0 | 28 | 0.7 | 0.016 | 2.0 | 0.0 | 0 |
| shadow-references, old | 3/3 | 5 | 3.0 | 33 | 0.5 | 0.009 | 2.0 | 1.0 | 0 |
| stdlib-filter, shell | 3/3 | 11 | 4.3 | 55 | 1.3 | 0.052 | 3.3 | 0.0 | 2 |
| stdlib-filter, old | 3/3 | 12 | 4.0 | 67 | 1.3 | 0.057 | 3.0 | 0.0 | 1 |
| repair-diagnostic, shell | 3/3 | 9 | 4.0 | 40 | 0.8 | 0.023 | 3.0 | 0.0 | 0 |
| repair-diagnostic, old | 3/3 | 7 | 5.7 | 50 | 0.7 | 0.018 | 4.7 | 2.3 | 6 |
| dispatch, shell | 3/3 | 20 | 7.0 | 83 | 2.3 | 0.065 | 6.0 | 0.0 | 1 |
| dispatch, old | 3/3 | 18 | 6.7 | 75 | 2.0 | 0.043 | 5.7 | 0.7 | 1 |
| worktree-validation, shell | 0/3 | 14 | 4.7 | 44 | 1.6 | 0.040 | 3.7 | 0.0 | 0 |
| worktree-validation, old | 0/3 | 14 | 3.7 | 42 | 1.8 | 0.035 | 2.7 | 0.0 | 0 |
| trace-reexport, shell | 3/3 | 11 | 4.0 | 46 | 1.2 | 0.040 | 3.0 | 0.0 | 0 |
| trace-reexport, old | 3/3 | 10 | 4.0 | 51 | 0.9 | 0.029 | 3.0 | 1.0 | 0 |
| uses-of-common-name, shell | 3/3 | 15 | 4.0 | 47 | 2.0 | 0.072 | 3.0 | 0.0 | 0 |
| uses-of-common-name, old | 3/3 | 20 | 4.3 | 59 | 2.1 | 0.064 | 3.3 | 0.7 | 0 |
| operator-instance, shell | 3/3 | 18 | 4.7 | 59 | 2.0 | 0.053 | 3.7 | 0.0 | 0 |
| operator-instance, old | 3/3 | 16 | 4.7 | 55 | 1.8 | 0.043 | 3.7 | 1.0 | 0 |
| rename-export, shell | 3/3 | 25 | 4.3 | 55 | 1.9 | 0.062 | 3.3 | 0.0 | 0 |
| rename-export, old | 3/3 | 25 | 4.0 | 62 | 1.9 | 0.066 | 3.0 | 0.0 | 1 |
| change-signature, shell | 3/3 | 460 | 8.0 | 147 | 4.1 | 0.146 | 7.0 | 0.0 | 2 |
| change-signature, old | 3/3 | 411 | 6.7 | 141 | 3.9 | 0.127 | 5.7 | 0.0 | 0 |
| find-library-function, shell | 3/3 | 16 | 7.3 | 99 | 1.6 | 0.060 | 6.3 | 0.0 | 3 |
| find-library-function, old | 3/3 | 19 | 9.0 | 110 | 2.0 | 0.069 | 8.0 | 0.0 | 0 |
| all m0, shell | 15/18 | 11 | 4.3 | 46 | 1.2 | 0.035 | 3.3 | 0.0 | 3 |
| all m0, old | 15/18 | 10 | 4.3 | 50 | 1.1 | 0.028 | 3.3 | 0.7 | 8 |
| all realistic, shell | 18/18 | 91 | 5.4 | 76 | 2.1 | 0.072 | 4.4 | 0.0 | 5 |
| all realistic, old | 18/18 | 83 | 5.4 | 80 | 2.1 | 0.066 | 4.4 | 0.4 | 1 |

Every run is in [`results.json`](results.json), with each criterion, the tool calls by
name and the answer. All 72 ended by themselves: no time limit, no budget limit, no
refused call. They cost 3.65 dollars, and with the pilot and the judge 4.59.

- **Both arms got the same tasks right: 33 of 36 runs each.** The three that failed in each arm are
  `worktree-validation`, whose rubric wants `MEDAKA_STRICT=1` and a comparison of
  source fingerprints. That is written in this repository's instructions for agents,
  which a trial does not have. The task is wrong for this setting. Its rows stay.
- **The tasks are too easy for this model to tell arms apart by correctness.** Eleven of
  twelve are right every time without a server, including those written to be hard
  for text search. With no failures left to prevent, a better server cannot show up in
  this column. It can only do so in time and context, or by doing harm.
- **The old server was used in 16 of 36 runs**, 20 calls in all beside 120 calls of the other
  tools. It made little difference. Its tool descriptions add about 2,500 tokens to every
  request, which shows on the shortest tasks: 32,000 to 33,000 tokens of input against
  26,000 to 28,000 on `import-definition` and `shadow-references`. On those two and
  `trace-reexport` the old arm was 1 or 2 seconds faster, where the shell agents also
  read `medaka --help` and ran the compiler. On the other tasks the runs of the two arms overlap in
  both time and tokens.
- **The dollars of the short tasks mislead.** A request that repeats one of an earlier run is
  read from the provider's cache at a tenth of the price, and the runs of the old arm
  repeated each other more often. The token columns do not depend on that.
- `change-signature` takes minutes because the agents re-check and test large parts of the
  compiler, not because of the edit. Its wall time also follows the load of the box.

## The judge, checked

Of the judge's 114 verdicts on 42 answers, 44 on 14 answers were compared with the answer by
hand: eight answers drawn at random, and all six of `worktree-validation`. None was
found wrong. One is a close call: `identity` passed in one run of the old arm and failed
in five runs whose answers are not much worse.

## What these numbers cannot show

- Three successes in three runs fit any true success rate from 37 percent up (one-sided 95
  percent bound). Over the eleven tasks together
  33 of 33 is stronger (91 percent up), but says nothing about harder tasks.
- One model at one effort. A weaker one might need the server more.
- The projects are small or, for the compiler, stripped of documents. The agents do not
  live with a project over a long session, where a server's saved context would add up.
- Whether an agent picks a server's tool depends on the client and on the tool
  descriptions as much as on the answers behind them.
