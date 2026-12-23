# Do agents do better with a Medaka MCP server? The second evaluation

Issue #4777 (MCP: evaluate task outcomes and migrate agent workflows). 378 counted runs:
189 with `claude-sonnet-5-6` and 189 with `claude-haiku-5-5`, 63 in each of three arms.
The first evaluation is [the M4 report](../mcp-m4-evaluation/REPORT.md). Run on 2026-12-23.

## In short

- **Sonnet is as often right with a server as without one.** 57 of 63 runs were correct
  with a shell only, 60 with the tree's server, 56 with the agent service. Three failures
  in each arm are a task that is wrong for this setting. The rest are a line number, one
  stopped run and one stray output line. No arm is ahead by more than chance allows.
- **The wide changes are now faster with a server, and steadily so.** Renaming a function
  that 14 files use took 83 to 101 seconds in all six server runs and 107 to 470 seconds
  with a shell. In the first evaluation the service took 172 to 1,620 seconds on that task.
  Over all tasks a server run took 0.88 to 0.89 of the shell's time, by the geometric mean
  of the tasks' ratios, on a shared box.
- **A server no longer costs context.** With tool search on, a server adds 1,062 tokens
  (tree) or 1,209 (service) to a request, where the first evaluation paid 8,928. Input per
  run and dollars are even across the arms.
- **Haiku is not helped overall.** 51 of 63 with a shell, 47 with the tree's server, 49
  with the service. The servers repaired the one task on which Haiku edits wrongly by
  hand, a field rename: 1 of 3 right by shell, 6 of 6 with a server, on a quarter of the
  input. They lost runs where Haiku took a tool's answer for the whole answer.
- **The service did nothing the tree's server did not do.** Its four extra tools were
  called 8 times in 63 Sonnet runs and 3 times in 63 Haiku runs, and its counts and times
  are the tree server's within noise.
- **What is still slow or wrong in the tools** is listed under
  [What the tools did badly](#what-the-tools-did-badly): a field rename takes about two
  minutes a call, and four smaller faults.

## What was asked

The same question as before: does an agent finish Medaka tasks more often, or faster and
with less context, when it has an MCP server beside its shell? And two new ones: does the
answer change when tool descriptions are held back until a tool is searched for, and does
it change for a weaker model?

| Arm | MCP server |
| --- | --- |
| shell | none |
| tree | `medaka mcp` of the compiler under test, six tools, started directly |
| service | the installed agent service, ten tools |

The first evaluation's `old` arm is gone. Its place is taken by the tree's own server,
which is what a checkout offers without installing anything.

**The compiler under test** is commit `17456d27f` (main after PR #5869, the time box on
the dependents check) with the change of PR #5872 (dependents checked in one load) applied
on top. It is not a commit of main; see [Faults and corrections](#faults-and-corrections)
for why. The same build is the `medaka` on PATH in every arm, the tree server and the
service's toolchain, so no arm answers with another compiler than the shell runs. Its
binary's SHA-256 begins `3b79bd72cdad7e8d`.

**Tool search is on** (`ENABLE_TOOL_SEARCH=true`). A request carries the server's
instructions and the names of its tools. A description is loaded when the agent searches
for the tool. The first evaluation's harness kept every description in every request.

Everything else is as before: the same 21 tasks, prompts, answer keys and workspace trees,
byte for byte; `claude -p` (now 2.1.357), medium effort; Bash, Read, Grep, Glob, Edit and
Write; 900 seconds for a task of set 1 and 1,800 for set 2; 1.25 dollars at most; one
added paragraph that says where the compiler and the documents are and does not mention
MCP. No agent is told to use a server. Programs grade set 2 and most of set 1's new tasks.
`claude-opus-5-6` judged the rest without seeing the arm.

Each task ran three times in each arm, for each model. The arms of a model were shuffled
together and at most four runs went at a time. [The harness](../../../scripts/mcp_bench/README.md#the-next-evaluation)
has the commands.

## Results with Sonnet

For each set, the median over its tasks of an arm's median on the task. `m0` and
`realistic` are set 1, `harder` is set 2. "Uncached input" is input not read from the
cache. A run that a limit stopped counts as not correct.

| task or set, arm | correct | stopped | wall s | uncached input k | cache read k | output k |
| --- | --- | --- | --- | --- | --- | --- |
| m0 (6 tasks), shell | 15/18 | 0 | 11 | 3.8 | 37 | 1.2 |
| m0 (6 tasks), service | 15/18 | 0 | 9 | 3.0 | 35 | 0.9 |
| m0 (6 tasks), tree | 15/18 | 0 | 9 | 3.0 | 29 | 1.0 |
| realistic (6 tasks), shell | 18/18 | 0 | 17 | 9.5 | 42 | 2.0 |
| realistic (6 tasks), service | 17/18 | 0 | 19 | 8.5 | 58 | 1.7 |
| realistic (6 tasks), tree | 18/18 | 0 | 19 | 7.4 | 53 | 1.6 |
| harder (9 tasks), shell | 24/27 | 1 | 218 | 18.1 | 107 | 3.9 |
| harder (9 tasks), service | 24/27 | 0 | 125 | 18.1 | 127 | 3.3 |
| harder (9 tasks), tree | 27/27 | 0 | 132 | 18.2 | 121 | 3.2 |
| all sets (21 tasks), shell | 57/63 | 1 | 19 | 10.2 | 56 | 2.1 |
| all sets (21 tasks), service | 56/63 | 0 | 20 | 9.2 | 59 | 1.7 |
| all sets (21 tasks), tree | 60/63 | 0 | 20 | 8.2 | 57 | 1.8 |

### What failed

| | shell | tree | service |
| --- | --- | --- | --- |
| `worktree-validation`, criterion on freshness | 3 | 3 | 3 |
| `dispatch-table`, wrong line | 2 | 0 | 3 |
| `add-severity`, stopped at 1,800 s | 1 | 0 | 0 |
| `find-library-function`, one output line too many | 0 | 0 | 1 |
| all | 6 | 3 | 7 |

- `worktree-validation` is wrong for this setting, as the first report says. Its rows stay.
- `dispatch-table`: three of the five failures name the right `impl` for question 14 and
  give the line of its method (18) where the header's line (16) is asked. The other two,
  both in the service arm, did the same in nine of 15 answers. Nobody misread the
  dispatch.
- The stopped run of `add-severity` had met every criterion and was still checking.
- No run of set 2's other tasks missed a place or changed a wrong one.

The tree arm's three right answers on `dispatch-table` are the three runs that called
`medaka_explain`. No service run called it there. The two servers offer that tool with the
same description, so with three runs each this is most likely chance. The first
evaluation saw the same pairing: the runs that asked the tool were right.

### Every task

Means over three runs, lowest and highest in brackets. "Input" counts cached tokens too.

| task, arm | correct | wall s | turns | input k | output k | $ | calls | MCP calls | tool errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| import-definition, shell | 3/3 | 5 (5–7) | 3.3 | 29 (25–36) | 0.4 (0.3–0.5) | 0.013 | 2.3 | 0.0 | 0 |
| import-definition, service | 3/3 | 6 (6–6) | 4.7 | 32 (32–33) | 0.5 (0.5–0.6) | 0.019 | 3.7 | 0.7 | 0 |
| import-definition, tree | 3/3 | 6 (5–7) | 4.7 | 28 (20–32) | 0.6 (0.5–0.7) | 0.019 | 3.7 | 1.0 | 0 |
| shadow-references, shell | 3/3 | 6 (6–7) | 3.0 | 27 (27–28) | 0.7 (0.5–0.7) | 0.018 | 2.0 | 0.0 | 0 |
| shadow-references, service | 3/3 | 6 (5–6) | 4.0 | 32 (31–33) | 0.5 (0.4–0.5) | 0.019 | 3.0 | 1.0 | 0 |
| shadow-references, tree | 3/3 | 6 (5–6) | 4.0 | 31 (30–31) | 0.5 (0.5–0.5) | 0.017 | 3.0 | 1.0 | 0 |
| stdlib-filter, shell | 3/3 | 14 (13–14) | 5.0 | 66 (56–80) | 1.6 (1.6–1.6) | 0.059 | 4.0 | 0.0 | 1 |
| stdlib-filter, service | 3/3 | 11 (9–13) | 6.3 | 61 (52–67) | 1.4 (1.2–1.5) | 0.058 | 5.3 | 2.0 | 2 |
| stdlib-filter, tree | 3/3 | 12 (12–13) | 4.7 | 65 (59–70) | 1.5 (1.4–1.6) | 0.056 | 3.7 | 0.0 | 2 |
| repair-diagnostic, shell | 3/3 | 9 (7–11) | 4.3 | 38 (28–48) | 0.8 (0.6–1.0) | 0.020 | 3.3 | 0.0 | 0 |
| repair-diagnostic, service | 3/3 | 7 (6–7) | 3.0 | 29 (29–30) | 0.6 (0.5–0.6) | 0.013 | 2.0 | 0.0 | 1 |
| repair-diagnostic, tree | 3/3 | 8 (6–10) | 4.0 | 37 (29–52) | 0.6 (0.5–0.8) | 0.016 | 3.0 | 0.0 | 0 |
| dispatch, shell | 3/3 | 18 (17–20) | 5.3 | 60 (56–63) | 2.1 (2.0–2.3) | 0.055 | 4.3 | 0.0 | 2 |
| dispatch, service | 3/3 | 10 (8–13) | 6.7 | 45 (32–59) | 1.2 (0.9–1.5) | 0.031 | 5.7 | 1.7 | 1 |
| dispatch, tree | 3/3 | 12 (12–14) | 8.3 | 55 (54–55) | 1.4 (1.3–1.6) | 0.035 | 7.3 | 2.3 | 0 |
| worktree-validation, shell | 0/3 | 14 (14–14) | 4.7 | 44 (43–46) | 1.7 (1.6–1.8) | 0.041 | 3.7 | 0.0 | 1 |
| worktree-validation, service | 0/3 | 14 (12–14) | 5.7 | 42 (32–47) | 1.7 (1.5–1.8) | 0.035 | 4.7 | 0.7 | 0 |
| worktree-validation, tree | 0/3 | 13 (11–16) | 3.7 | 41 (31–57) | 1.6 (1.3–1.8) | 0.034 | 2.7 | 0.0 | 0 |
| trace-reexport, shell | 3/3 | 10 (8–12) | 3.7 | 41 (30–47) | 1.1 (0.8–1.3) | 0.039 | 2.7 | 0.0 | 0 |
| trace-reexport, service | 3/3 | 8 (8–8) | 4.7 | 34 (34–35) | 0.8 (0.8–0.9) | 0.028 | 3.7 | 1.0 | 0 |
| trace-reexport, tree | 3/3 | 8 (8–8) | 4.7 | 34 (34–34) | 0.8 (0.8–0.9) | 0.028 | 3.7 | 1.0 | 0 |
| uses-of-common-name, shell | 3/3 | 17 (15–22) | 4.7 | 49 (38–71) | 2.3 (2.0–2.8) | 0.068 | 3.7 | 0.0 | 0 |
| uses-of-common-name, service | 3/3 | 21 (19–23) | 4.0 | 39 (39–39) | 1.2 (1.1–1.4) | 0.036 | 3.0 | 1.0 | 0 |
| uses-of-common-name, tree | 3/3 | 21 (20–23) | 4.3 | 44 (38–55) | 1.3 (1.2–1.4) | 0.038 | 3.3 | 1.0 | 0 |
| operator-instance, shell | 3/3 | 21 (16–28) | 4.0 | 46 (42–49) | 2.1 (1.7–2.4) | 0.050 | 3.0 | 0.0 | 0 |
| operator-instance, service | 3/3 | 16 (15–18) | 5.7 | 48 (39–55) | 1.8 (1.7–2.1) | 0.049 | 4.7 | 1.0 | 0 |
| operator-instance, tree | 3/3 | 16 (14–18) | 5.3 | 44 (38–55) | 1.9 (1.7–2.1) | 0.049 | 4.3 | 1.0 | 0 |
| rename-export, shell | 3/3 | 28 (27–29) | 4.3 | 56 (50–65) | 2.0 (1.9–2.1) | 0.065 | 3.3 | 0.0 | 1 |
| rename-export, service | 3/3 | 26 (24–27) | 7.0 | 82 (79–85) | 1.6 (1.5–1.6) | 0.070 | 6.0 | 2.0 | 1 |
| rename-export, tree | 3/3 | 24 (21–26) | 6.7 | 74 (62–81) | 1.3 (1.2–1.4) | 0.065 | 5.7 | 1.7 | 0 |
| change-signature, shell | 3/3 | 453 (81–901) | 5.7 | 113 (91–145) | 2.9 (1.1–4.4) | 0.130 | 6.0 | 0.0 | 1 |
| change-signature, service | 3/3 | 206 (108–344) | 10.0 | 152 (126–167) | 4.0 (3.7–4.4) | 0.135 | 9.0 | 2.0 | 1 |
| change-signature, tree | 3/3 | 170 (120–211) | 10.0 | 161 (140–171) | 4.1 (3.9–4.3) | 0.129 | 9.0 | 2.0 | 0 |
| find-library-function, shell | 3/3 | 17 (16–21) | 6.7 | 95 (71–135) | 1.7 (1.5–2.0) | 0.064 | 5.7 | 0.0 | 3 |
| find-library-function, service | 2/3 | 18 (13–22) | 8.3 | 109 (60–168) | 1.8 (1.2–2.3) | 0.066 | 7.3 | 0.7 | 1 |
| find-library-function, tree | 3/3 | 18 (14–21) | 7.3 | 94 (78–115) | 1.8 (1.5–2.0) | 0.057 | 6.3 | 0.0 | 2 |
| rename-common-function, shell | 3/3 | 265 (108–470) | 6.0 | 132 (124–137) | 3.7 (3.2–4.0) | 0.141 | 5.0 | 0.0 | 0 |
| rename-common-function, service | 3/3 | 93 (84–101) | 10.7 | 169 (152–182) | 3.1 (2.9–3.2) | 0.127 | 9.7 | 2.7 | 0 |
| rename-common-function, tree | 3/3 | 90 (83–94) | 10.3 | 143 (143–144) | 2.7 (2.6–2.8) | 0.106 | 9.3 | 2.7 | 1 |
| rename-record-field, shell | 3/3 | 306 (282–350) | 9.3 | 282 (230–320) | 4.0 (3.8–4.4) | 0.224 | 8.3 | 0.0 | 0 |
| rename-record-field, service | 3/3 | 325 (244–426) | 10.0 | 193 (180–200) | 2.5 (2.2–2.7) | 0.155 | 9.0 | 2.7 | 1 |
| rename-record-field, tree | 3/3 | 390 (354–426) | 12.3 | 223 (192–248) | 3.3 (2.7–3.9) | 0.157 | 11.3 | 3.3 | 2 |
| change-common-signature, shell | 3/3 | 259 (246–274) | 7.0 | 126 (122–131) | 3.5 (3.1–4.1) | 0.118 | 6.0 | 0.0 | 1 |
| change-common-signature, service | 3/3 | 246 (226–276) | 9.7 | 157 (142–180) | 3.7 (3.2–4.1) | 0.136 | 8.7 | 2.7 | 0 |
| change-common-signature, tree | 3/3 | 215 (201–223) | 9.3 | 149 (139–169) | 3.6 (3.4–4.1) | 0.125 | 8.3 | 2.3 | 1 |
| needs-an-instance, shell | 3/3 | 146 (136–160) | 7.3 | 133 (101–159) | 6.4 (5.5–8.0) | 0.150 | 6.3 | 0.0 | 1 |
| needs-an-instance, service | 3/3 | 126 (125–128) | 7.3 | 140 (68–234) | 5.8 (5.3–6.2) | 0.146 | 6.3 | 0.0 | 1 |
| needs-an-instance, tree | 3/3 | 125 (109–134) | 7.7 | 140 (87–238) | 6.6 (5.0–8.1) | 0.159 | 6.7 | 0.0 | 1 |
| add-severity, shell | 2/3 | 1608 (1221–1801) | 17.5 | 877 (770–942) | 7.5 (0.1–11.9) | 0.477 | 17.7 | 0.0 | 1 |
| add-severity, service | 3/3 | 1738 (1620–1800) | 26.0 | 1660 (1473–1765) | 15.8 (14.3–18.0) | 0.705 | 25.0 | 0.0 | 1 |
| add-severity, tree | 3/3 | 1201 (207–1789) | 17.0 | 961 (518–1236) | 9.8 (2.2–14.1) | 0.558 | 23.7 | 0.3 | 1 |
| dispatch-table, shell | 1/3 | 37 (21–55) | 4.7 | 65 (47–76) | 3.1 (2.5–3.5) | 0.081 | 3.7 | 0.0 | 0 |
| dispatch-table, service | 0/3 | 27 (20–33) | 6.0 | 75 (55–102) | 3.1 (2.4–3.6) | 0.074 | 5.0 | 0.0 | 3 |
| dispatch-table, tree | 3/3 | 50 (24–99) | 7.0 | 80 (38–151) | 4.2 (3.0–6.5) | 0.084 | 6.0 | 1.0 | 2 |
| affected-tests, shell | 3/3 | 17 (16–19) | 5.0 | 68 (59–77) | 2.2 (2.1–2.4) | 0.071 | 4.0 | 0.0 | 0 |
| affected-tests, service | 3/3 | 16 (14–19) | 4.7 | 57 (47–77) | 1.9 (1.7–2.3) | 0.047 | 3.7 | 0.0 | 1 |
| affected-tests, tree | 3/3 | 17 (15–18) | 5.0 | 61 (59–63) | 2.2 (2.0–2.3) | 0.048 | 4.0 | 0.0 | 1 |
| tests-with-a-hang, shell | 3/3 | 359 (287–398) | 8.0 | 127 (105–164) | 4.0 (3.6–4.4) | 0.132 | 7.0 | 0.0 | 1 |
| tests-with-a-hang, service | 3/3 | 520 (385–592) | 8.7 | 137 (97–163) | 3.9 (3.3–4.4) | 0.118 | 7.7 | 0.0 | 1 |
| tests-with-a-hang, tree | 3/3 | 523 (416–724) | 8.3 | 142 (104–174) | 4.2 (3.9–4.6) | 0.126 | 7.3 | 0.0 | 0 |
| unused-exports, shell | 3/3 | 91 (19–231) | 6.7 | 116 (56–209) | 3.2 (2.1–5.1) | 0.099 | 5.7 | 0.0 | 2 |
| unused-exports, service | 3/3 | 22 (16–25) | 5.7 | 65 (46–76) | 2.6 (1.9–3.0) | 0.069 | 4.7 | 0.0 | 1 |
| unused-exports, tree | 3/3 | 110 (18–291) | 6.3 | 91 (73–117) | 2.8 (2.4–3.5) | 0.090 | 5.3 | 0.0 | 0 |
| all m0, shell | 15/18 | 11 | 4.3 | 44 | 1.2 | 0.034 | 3.3 | 0.0 | 4 |
| all m0, service | 15/18 | 9 | 5.1 | 40 | 1.0 | 0.029 | 4.1 | 1.0 | 4 |
| all m0, tree | 15/18 | 10 | 4.9 | 42 | 1.0 | 0.029 | 3.9 | 0.7 | 2 |
| all realistic, shell | 18/18 | 91 | 4.8 | 67 | 2.0 | 0.069 | 4.1 | 0.0 | 5 |
| all realistic, service | 17/18 | 49 | 6.6 | 77 | 1.9 | 0.064 | 5.6 | 1.3 | 3 |
| all realistic, tree | 18/18 | 43 | 6.4 | 75 | 1.9 | 0.061 | 5.4 | 1.1 | 2 |
| all harder, shell | 24/27 | 343 | 7.6 | 214 | 4.2 | 0.154 | 7.1 | 0.0 | 6 |
| all harder, service | 24/27 | 346 | 9.9 | 295 | 4.7 | 0.175 | 8.9 | 0.9 | 9 |
| all harder, tree | 27/27 | 302 | 9.3 | 221 | 4.4 | 0.161 | 9.1 | 1.1 | 9 |

## Results with Haiku

The same table for `claude-haiku-5-5`.

| task or set, arm | correct | stopped | wall s | uncached input k | cache read k | output k |
| --- | --- | --- | --- | --- | --- | --- |
| m0 (6 tasks), shell | 13/18 | 0 | 9 | 3.3 | 38 | 1.5 |
| m0 (6 tasks), service | 13/18 | 0 | 8 | 3.2 | 41 | 1.4 |
| m0 (6 tasks), tree | 12/18 | 0 | 10 | 3.8 | 40 | 1.7 |
| realistic (6 tasks), shell | 18/18 | 0 | 19 | 12.4 | 91 | 3.8 |
| realistic (6 tasks), service | 16/18 | 0 | 21 | 9.9 | 87 | 3.1 |
| realistic (6 tasks), tree | 17/18 | 0 | 20 | 7.9 | 81 | 2.7 |
| harder (9 tasks), shell | 20/27 | 2 | 174 | 32.5 | 479 | 11.0 |
| harder (9 tasks), service | 20/27 | 0 | 129 | 27.1 | 277 | 8.8 |
| harder (9 tasks), tree | 18/27 | 2 | 75 | 21.0 | 198 | 6.2 |
| all sets (21 tasks), shell | 51/63 | 2 | 20 | 15.5 | 101 | 4.6 |
| all sets (21 tasks), service | 49/63 | 0 | 23 | 12.9 | 107 | 3.5 |
| all sets (21 tasks), tree | 47/63 | 2 | 24 | 11.5 | 93 | 2.9 |

### What failed

| | shell | tree | service |
| --- | --- | --- | --- |
| `worktree-validation`, criterion on freshness | 3 | 3 | 3 |
| `stdlib-filter`, a criterion the judge read unevenly | 2 | 2 | 0 |
| `add-severity`, the test that it is neither an error nor a warning fails | 2 | 3 | 2 |
| `add-severity`, stopped with every criterion met | 1 | 0 | 0 |
| `tests-with-a-hang`, wrong counts or stopped | 1 | 1 | 2 |
| `rename-record-field`, two places renamed that are not the field | 2 | 0 | 0 |
| `rename-common-function`, two test names left | 0 | 2 | 2 |
| `dispatch`, the value left out | 0 | 1 | 2 |
| `operator-instance` | 0 | 1 | 2 |
| `unused-exports`, one name missed | 0 | 2 | 0 |
| `dispatch-table`, wrong line | 1 | 0 | 1 |
| `needs-an-instance`, places missed | 0 | 1 | 0 |
| all | 12 | 16 | 14 |

Thirteen failures are the grading's and not the agent's: the nine of `worktree-validation`,
and the four of `stdlib-filter`, where the judge failed "No, not as a new name" and passed
"Not in a new way" for answers that say the same thing. With that task left out and those
four counted as right, the count is 53 of 60 with a shell and 49 of 60 with either server.

The rest sorts into what a server changed and what it did not.

- **A server repaired `rename-record-field`.** By shell, two of three runs also renamed a
  `name` that belongs to another record. All six server runs were right. They read 206,000
  and 239,000 tokens a run against 896,000, in 11 turns against 26.
- **A server cost `rename-common-function`.** `medaka_rename` made the 101 edits and
  listed, in the same answer, eight comments and strings that still say the old name. Two
  of them are test names, which the key counts. Four of six Haiku runs reported the rename
  done and left them. All six Sonnet server runs edited them. By shell, Haiku passed in
  all three runs.
- **A server cost `dispatch` and `operator-instance`.** Five of the six failures quote
  the tool's own line, "the only impl whose head matches", and stop there. The answer is
  right about the `impl` and leaves out what the rubric also wants: the value that
  `describe 4` gives, or why the elements are the `Entry` of `stock.mdk` and not the one
  of `ledger.mdk`, a file those answers do not mention. The shell runs of both tasks passed.
  The sixth failure distrusted a right answer: the agent had read `stock.mdk` with `cat -n`
  over three files at once, took the running count for the file's line and wrote that the
  tool's line "may come from a different copy".
- **No server tool was involved** in `add-severity`, `tests-with-a-hang` and
  `needs-an-instance`, which no run called a server for. In `unused-exports` the two
  failed runs listed the module's exports with their own text search and lost one whose
  `export` is followed by a comment. `medaka_find` was not asked about that name.

### Every task

| task, arm | correct | wall s | turns | input k | output k | $ | calls | MCP calls | tool errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| import-definition, shell | 3/3 | 5 (4–6) | 3.3 | 30 (26–37) | 0.6 (0.5–0.7) | 0.001 | 2.3 | 0.0 | 0 |
| import-definition, service | 3/3 | 12 (10–15) | 12.0 | 85 (70–102) | 2.0 (1.6–2.6) | 0.003 | 11.0 | 7.0 | 7 |
| import-definition, tree | 3/3 | 10 (7–11) | 10.7 | 61 (44–70) | 1.7 (1.3–1.9) | 0.002 | 9.7 | 6.7 | 6 |
| shadow-references, shell | 3/3 | 5 (4–6) | 2.3 | 20 (17–27) | 0.7 (0.6–1.0) | 0.001 | 1.3 | 0.0 | 0 |
| shadow-references, service | 3/3 | 7 (6–7) | 4.7 | 44 (32–55) | 0.8 (0.8–0.9) | 0.001 | 3.7 | 1.0 | 0 |
| shadow-references, tree | 3/3 | 6 (6–7) | 4.0 | 38 (31–42) | 0.8 (0.7–0.9) | 0.001 | 3.0 | 1.0 | 0 |
| stdlib-filter, shell | 1/3 | 11 (9–12) | 8.3 | 73 (55–106) | 2.1 (1.7–2.4) | 0.004 | 7.3 | 0.0 | 0 |
| stdlib-filter, service | 3/3 | 9 (6–13) | 5.7 | 74 (40–121) | 1.7 (1.2–2.6) | 0.005 | 4.7 | 0.0 | 0 |
| stdlib-filter, tree | 1/3 | 10 (6–13) | 7.0 | 59 (42–91) | 1.9 (1.2–2.3) | 0.004 | 6.0 | 0.0 | 0 |
| repair-diagnostic, shell | 3/3 | 8 (8–9) | 6.3 | 40 (40–42) | 1.4 (1.3–1.7) | 0.002 | 5.3 | 0.0 | 0 |
| repair-diagnostic, service | 3/3 | 6 (6–6) | 4.7 | 33 (33–33) | 1.0 (0.9–1.1) | 0.001 | 3.7 | 0.0 | 0 |
| repair-diagnostic, tree | 3/3 | 8 (6–10) | 6.3 | 49 (42–60) | 1.3 (0.9–1.8) | 0.002 | 5.3 | 0.7 | 1 |
| dispatch, shell | 3/3 | 10 (9–11) | 6.3 | 52 (42–62) | 1.6 (1.6–1.7) | 0.002 | 5.3 | 0.0 | 0 |
| dispatch, service | 1/3 | 8 (7–11) | 6.7 | 48 (33–66) | 1.4 (1.1–1.7) | 0.002 | 5.7 | 1.7 | 0 |
| dispatch, tree | 2/3 | 10 (9–10) | 8.0 | 61 (56–69) | 1.5 (1.4–1.6) | 0.002 | 7.0 | 2.3 | 0 |
| worktree-validation, shell | 0/3 | 17 (16–18) | 5.0 | 46 (38–57) | 3.2 (3.0–3.3) | 0.003 | 4.0 | 0.0 | 0 |
| worktree-validation, service | 0/3 | 15 (11–18) | 3.3 | 30 (10–48) | 2.8 (2.1–3.4) | 0.002 | 2.3 | 0.0 | 0 |
| worktree-validation, tree | 0/3 | 15 (14–16) | 4.0 | 36 (34–40) | 2.8 (2.6–3.0) | 0.003 | 3.0 | 0.0 | 0 |
| trace-reexport, shell | 3/3 | 8 (7–9) | 5.3 | 43 (38–54) | 1.2 (1.1–1.5) | 0.002 | 4.3 | 0.0 | 0 |
| trace-reexport, service | 3/3 | 10 (8–11) | 7.7 | 49 (44–57) | 1.7 (1.4–1.9) | 0.002 | 6.7 | 0.0 | 0 |
| trace-reexport, tree | 3/3 | 10 (9–11) | 5.7 | 52 (42–71) | 1.5 (1.5–1.5) | 0.002 | 4.7 | 0.7 | 0 |
| uses-of-common-name, shell | 3/3 | 21 (18–26) | 8.7 | 61 (43–93) | 4.9 (4.3–5.9) | 0.006 | 7.7 | 0.0 | 0 |
| uses-of-common-name, service | 3/3 | 28 (21–36) | 5.7 | 71 (64–75) | 3.0 (2.3–3.3) | 0.004 | 4.7 | 2.0 | 0 |
| uses-of-common-name, tree | 3/3 | 31 (26–35) | 5.0 | 50 (44–62) | 3.1 (2.4–3.7) | 0.003 | 4.0 | 1.7 | 0 |
| operator-instance, shell | 3/3 | 17 (16–18) | 9.0 | 88 (78–95) | 3.0 (3.0–3.1) | 0.004 | 8.0 | 0.0 | 0 |
| operator-instance, service | 1/3 | 12 (12–12) | 5.7 | 47 (36–68) | 2.2 (1.9–2.4) | 0.002 | 4.7 | 1.0 | 0 |
| operator-instance, tree | 2/3 | 13 (12–15) | 9.0 | 64 (59–74) | 2.2 (2.0–2.5) | 0.003 | 8.0 | 1.0 | 0 |
| rename-export, shell | 3/3 | 41 (36–48) | 19.3 | 152 (131–180) | 5.7 (4.9–6.1) | 0.007 | 18.3 | 0.0 | 1 |
| rename-export, service | 3/3 | 22 (19–24) | 9.0 | 116 (96–131) | 3.0 (2.8–3.2) | 0.005 | 8.0 | 3.7 | 2 |
| rename-export, tree | 3/3 | 25 (24–26) | 10.7 | 126 (119–138) | 3.1 (2.8–3.5) | 0.005 | 9.7 | 3.3 | 1 |
| change-signature, shell | 3/3 | 43 (40–46) | 30.0 | 175 (164–184) | 6.9 (6.5–7.4) | 0.009 | 29.0 | 0.0 | 0 |
| change-signature, service | 3/3 | 100 (71–150) | 28.7 | 210 (169–256) | 7.0 (6.6–7.3) | 0.010 | 27.7 | 1.3 | 1 |
| change-signature, tree | 3/3 | 90 (81–95) | 37.3 | 330 (196–408) | 8.4 (6.5–9.5) | 0.012 | 36.3 | 2.7 | 1 |
| find-library-function, shell | 3/3 | 17 (17–17) | 8.3 | 112 (92–132) | 3.0 (2.8–3.2) | 0.004 | 7.3 | 0.0 | 1 |
| find-library-function, service | 3/3 | 21 (15–28) | 10.3 | 158 (96–212) | 3.7 (2.5–5.0) | 0.005 | 9.3 | 0.0 | 0 |
| find-library-function, tree | 3/3 | 16 (14–20) | 8.7 | 122 (117–130) | 2.7 (2.2–3.6) | 0.005 | 7.7 | 0.7 | 3 |
| rename-common-function, shell | 3/3 | 74 (63–84) | 11.3 | 280 (251–329) | 8.8 (8.0–9.1) | 0.013 | 10.3 | 0.0 | 1 |
| rename-common-function, service | 1/3 | 89 (73–108) | 11.3 | 172 (115–210) | 3.8 (2.5–4.6) | 0.008 | 10.3 | 2.7 | 1 |
| rename-common-function, tree | 1/3 | 87 (68–122) | 8.3 | 136 (111–183) | 2.8 (2.1–4.1) | 0.007 | 7.3 | 2.3 | 0 |
| rename-record-field, shell | 1/3 | 252 (225–297) | 26.0 | 896 (821–944) | 14.8 (13.9–16.4) | 0.027 | 25.0 | 0.0 | 2 |
| rename-record-field, service | 3/3 | 323 (298–367) | 11.0 | 206 (140–240) | 4.2 (3.6–5.4) | 0.010 | 10.0 | 4.7 | 0 |
| rename-record-field, tree | 3/3 | 313 (248–349) | 11.7 | 239 (184–305) | 3.8 (2.7–4.4) | 0.010 | 10.7 | 4.7 | 0 |
| change-common-signature, shell | 3/3 | 176 (122–232) | 33.3 | 538 (249–853) | 15.8 (11.2–22.4) | 0.020 | 32.3 | 0.0 | 1 |
| change-common-signature, service | 3/3 | 163 (106–255) | 23.0 | 303 (258–330) | 11.1 (8.6–13.6) | 0.013 | 22.0 | 3.0 | 1 |
| change-common-signature, tree | 3/3 | 83 (67–108) | 25.3 | 217 (124–387) | 9.9 (7.0–13.6) | 0.011 | 24.3 | 2.7 | 1 |
| needs-an-instance, shell | 3/3 | 795 (483–1323) | 24.3 | 916 (586–1210) | 33.2 (24.6–38.2) | 0.036 | 23.3 | 0.0 | 1 |
| needs-an-instance, service | 3/3 | 389 (249–595) | 20.0 | 731 (420–925) | 35.6 (31.1–40.7) | 0.035 | 19.0 | 0.0 | 0 |
| needs-an-instance, tree | 2/3 | 268 (207–382) | 19.3 | 642 (478–814) | 30.3 (23.1–35.4) | 0.031 | 18.3 | 0.0 | 0 |
| add-severity, shell | 0/3 | 874 (303–1800) | 32.0 | 877 (612–1239) | 8.0 (0.2–12.9) | 0.020 | 35.0 | 0.0 | 1 |
| add-severity, service | 1/3 | 1339 (1208–1429) | 41.0 | 1559 (781–2112) | 18.3 (14.9–22.0) | 0.036 | 40.0 | 0.0 | 0 |
| add-severity, tree | 0/3 | 1694 (1481–1800) | 57.0 | 1555 (847–2587) | 8.3 (0.2–24.6) | 0.052 | 42.3 | 0.0 | 3 |
| dispatch-table, shell | 2/3 | 57 (46–78) | 10.3 | 238 (159–385) | 12.1 (9.7–16.3) | 0.013 | 9.3 | 0.0 | 0 |
| dispatch-table, service | 2/3 | 42 (37–48) | 14.7 | 129 (111–156) | 9.3 (8.1–10.9) | 0.009 | 13.7 | 7.7 | 0 |
| dispatch-table, tree | 3/3 | 45 (40–53) | 12.0 | 148 (96–208) | 9.9 (9.0–11.3) | 0.010 | 11.0 | 5.3 | 0 |
| affected-tests, shell | 3/3 | 19 (18–20) | 6.3 | 106 (102–112) | 3.7 (3.5–4.1) | 0.006 | 5.3 | 0.0 | 0 |
| affected-tests, service | 3/3 | 22 (16–26) | 7.0 | 94 (91–95) | 4.6 (3.2–5.3) | 0.006 | 6.0 | 0.0 | 0 |
| affected-tests, tree | 3/3 | 23 (18–29) | 7.3 | 107 (89–139) | 4.5 (3.4–5.8) | 0.006 | 6.3 | 0.0 | 0 |
| tests-with-a-hang, shell | 2/3 | 1148 (746–1800) | 24.5 | 657 (348–913) | 9.1 (0.1–15.7) | 0.024 | 21.7 | 0.0 | 1 |
| tests-with-a-hang, service | 1/3 | 522 (309–831) | 13.3 | 350 (204–522) | 8.4 (7.2–10.2) | 0.013 | 12.3 | 0.0 | 0 |
| tests-with-a-hang, tree | 2/3 | 708 (468–922) | 9.0 | 232 (99–379) | 5.6 (0.5–10.2) | 0.015 | 14.7 | 0.0 | 1 |
| unused-exports, shell | 3/3 | 64 (39–112) | 10.7 | 220 (152–289) | 9.2 (8.2–10.5) | 0.012 | 9.7 | 0.0 | 0 |
| unused-exports, service | 3/3 | 49 (33–63) | 22.0 | 259 (116–342) | 9.3 (6.7–10.9) | 0.015 | 21.0 | 14.0 | 0 |
| unused-exports, tree | 1/3 | 50 (34–59) | 14.7 | 299 (182–372) | 9.1 (6.8–10.7) | 0.015 | 13.7 | 5.7 | 0 |
| all m0, shell | 13/18 | 9 | 5.3 | 44 | 1.6 | 0.002 | 4.3 | 0.0 | 0 |
| all m0, service | 13/18 | 10 | 6.2 | 52 | 1.6 | 0.002 | 5.2 | 1.6 | 7 |
| all m0, tree | 12/18 | 10 | 6.7 | 51 | 1.7 | 0.002 | 5.7 | 1.8 | 7 |
| all realistic, shell | 18/18 | 25 | 13.4 | 105 | 4.1 | 0.006 | 12.4 | 0.0 | 2 |
| all realistic, service | 16/18 | 32 | 11.2 | 108 | 3.4 | 0.005 | 10.2 | 1.3 | 3 |
| all realistic, tree | 17/18 | 31 | 12.7 | 124 | 3.5 | 0.005 | 11.7 | 1.7 | 5 |
| all harder, shell | 20/27 | 384 | 19.2 | 525 | 12.7 | 0.019 | 19.1 | 0.0 | 7 |
| all harder, service | 20/27 | 326 | 18.1 | 423 | 11.6 | 0.016 | 17.1 | 3.6 | 2 |
| all harder, tree | 18/27 | 363 | 15.2 | 397 | 9.4 | 0.015 | 16.5 | 2.3 | 5 |

Every run of both models is in [`results-sonnet.json`](results-sonnet.json) and
[`results-haiku.json`](results-haiku.json), with each criterion, the tool calls by name
and the answer.

## Time

Ratio of an arm's wall time to the shell's, medians per task, geometric mean over the
tasks. Below 1 the server arm was faster.

| | Sonnet, tree | Sonnet, service | Haiku, tree | Haiku, service |
| --- | --- | --- | --- | --- |
| set 1 (12 tasks) | 0.88 (faster on 9) | 0.86 (8) | 1.13 (6) | 1.09 (6) |
| set 2 (9 tasks) | 0.89 (6) | 0.91 (6) | 0.99 (5) | 1.00 (4) |
| all (21 tasks) | 0.89 (15) | 0.88 (14) | 1.07 (11) | 1.05 (10) |

The box was shared (load 12 at the median, 16 at most), so only the differences with a
visible cause count. With Sonnet there are two. Seconds of each run:

| task | shell | tree | service |
| --- | --- | --- | --- |
| `rename-common-function` | 107, 217, 470 | 83, 92, 94 | 84, 93, 101 |
| `change-signature` | 80, 376, 900 | 119, 180, 210 | 108, 164, 343 |
| `change-common-signature` | 245, 257, 274 | 200, 221, 223 | 225, 237, 276 |
| `rename-record-field` | 282, 285, 350 | 353, 389, 425 | 244, 303, 426 |

- `rename-common-function`: one `medaka_rename` call and one `medaka_check` call do what
  a script and a shell loop of `medaka check` did. This is the task PR #5872 was made
  for. Before it, a dependents check on these sources reached 113 of 210 entries in 231
  seconds; it now reaches all of them in about 30.
- `change-signature`: the same, `medaka_check` on many files in one call.
- `change-common-signature` gains little. In the two server runs read, the check takes
  25 and 28 seconds and `medaka test` in a shell loop takes 65 to 85 seconds a loop, twice.
  No Sonnet run called `medaka_test`.
- `rename-record-field` is no faster with a server: a rename of a field takes 96 to 135
  seconds a call, and most runs call it twice, once as a dry run.

`medaka_check` took 27 to 29 seconds at the median on the compiler's sources and 76 at
most. `medaka_find` took about 9 seconds there, `medaka_explain` under a second.

Haiku gained no time overall.

The same by pairs of arms, with the tokens: for each set the median over its tasks of
(second arm - first), then the number of tasks where the second is lower and where the
first is. Sonnet:

| set, second - first | tasks | wall s | uncached input k | cache read k | output k |
| --- | --- | --- | --- | --- | --- |
| m0, service - shell | 6 | -1 (4:1) | -0.0 (3:3) | +3 (2:4) | -0.2 (4:2) |
| m0, tree - shell | 6 | -1 (5:1) | -0.0 (3:3) | +1 (3:3) | -0.2 (5:1) |
| m0, tree - service | 6 | +0 (1:5) | -0.4 (4:2) | -1 (5:1) | -0.0 (3:3) |
| realistic, service - shell | 6 | -2 (4:2) | +1.0 (2:4) | +11 (1:5) | -0.3 (4:2) |
| realistic, tree - shell | 6 | -3 (4:2) | -0.3 (3:3) | +11 (2:4) | -0.3 (4:2) |
| realistic, tree - service | 6 | -0 (3:2) | -1.0 (5:1) | -2 (4:2) | +0.0 (2:4) |
| harder, service - shell | 9 | -6 (6:3) | -2.9 (7:2) | +1 (4:5) | +0.1 (3:6) |
| harder, tree - shell | 9 | -9 (6:3) | -4.9 (7:2) | +3 (4:5) | +0.0 (4:5) |
| harder, tree - service | 9 | -3 (6:3) | -2.3 (6:3) | -6 (6:3) | -0.2 (6:3) |
| all sets, service - shell | 21 | -2 (14:6) | -0.9 (12:9) | +4 (7:14) | -0.1 (11:10) |
| all sets, tree - shell | 21 | -1 (15:6) | -0.7 (13:8) | +3 (9:12) | -0.1 (13:8) |
| all sets, tree - service | 21 | +0 (10:10) | -0.9 (15:6) | -1 (15:6) | -0.0 (11:10) |

Haiku:

| set, second - first | tasks | wall s | uncached input k | cache read k | output k |
| --- | --- | --- | --- | --- | --- |
| m0, service - shell | 6 | -2 (4:2) | +0.7 (3:3) | -5 (4:2) | -0.3 (4:2) |
| m0, tree - shell | 6 | -0 (3:2) | +0.3 (3:3) | +4 (2:4) | -0.0 (4:2) |
| m0, tree - service | 6 | +1 (2:4) | -0.1 (3:3) | -1 (3:3) | +0.1 (3:3) |
| realistic, service - shell | 6 | +4 (2:4) | -1.3 (3:3) | +16 (2:4) | -0.2 (3:3) |
| realistic, tree - shell | 6 | +0 (3:3) | -0.9 (3:3) | +5 (2:4) | -0.7 (4:2) |
| realistic, tree - service | 6 | +2 (2:4) | +0.0 (3:3) | -1 (4:2) | -0.1 (5:1) |
| harder, service - shell | 9 | +5 (4:5) | -5.2 (7:2) | -68 (7:2) | -1.9 (6:3) |
| harder, tree - shell | 9 | -5 (5:4) | -8.9 (7:2) | -140 (7:2) | -4.8 (7:2) |
| harder, tree - service | 9 | +3 (4:5) | -4.0 (9:0) | -72 (7:2) | -1.6 (7:2) |
| all sets, service - shell | 21 | +3 (10:11) | -2.4 (13:8) | -8 (13:8) | -0.3 (13:8) |
| all sets, tree - shell | 21 | -0 (11:9) | -1.6 (13:8) | -7 (11:10) | -0.6 (15:6) |
| all sets, tree - service | 21 | +2 (8:13) | -1.6 (15:6) | -3 (14:7) | -0.1 (15:6) |

## Context

| | shell | tree | service |
| --- | --- | --- | --- |
| tokens of a run's first request, Sonnet | 8,247 | 9,309 | 9,456 |
| added by the server, on every task | 0 | 1,062 | 1,209 |
| input per run, median, Sonnet, k | 67 | 65 | 67 |
| input per run, set 2 without `add-severity`, mean, Sonnet, k | 131 | 129 | 124 |
| the same, Haiku, k | 481 | 253 | 281 |
| dollars, all 63 runs, Sonnet | 5.87 | 5.99 | 6.41 |
| dollars, all 63 runs, Haiku | 0.61 | 0.49 | 0.56 |

The first evaluation's service added 8,928 tokens to every request and its runs read 36
to 47 percent more input than the shell's. With tool search on that cost is gone. An
agent now spends a turn on `ToolSearch` before its first call to a server (43 and 51
such calls in the 63 runs of the tree and service arms), which is why server runs have
more turns (7.2 and 7.6 against 5.8) on the same input.

`add-severity` is left out of one row because no server tool was called on it and its
runs differ by a factor of two in every arm: the service arm's three read 1,660,000
tokens each on average, the shell's 877,000.

With Haiku a server halves the input of set 2, mostly on the two renames and the wide
signature change, where a call replaces many turns of editing by hand.

## Were the tools used?

| runs with an MCP call | Sonnet, tree | Sonnet, service | Haiku, tree | Haiku, service |
| --- | --- | --- | --- | --- |
| set 1 | 23 of 36 | 29 of 36 | 24 of 36 | 20 of 36 |
| set 2 | 13 of 27 | 9 of 27 | 13 of 27 | 13 of 27 |
| calls | 62 | 65 | 124 | 149 |

| calls by tool | Sonnet, tree | Sonnet, service | Haiku, tree | Haiku, service |
| --- | --- | --- | --- | --- |
| `medaka_find` | 19 | 18 | 55 | 80 |
| `medaka_check` | 17 | 17 | 18 | 13 |
| `medaka_explain` | 13 | 8 | 26 | 30 |
| `medaka_rename` | 13 | 14 | 18 | 21 |
| `medaka_test` | 0 | 0 | 7 | 2 |
| `medaka_test_job` | | 0 | | 3 |
| `medaka_search`, `medaka_docs`, `medaka_status` | | 8 | | 0 |
| `medaka_preview_edit` | 0 | 0 | 0 | 0 |

Holding the descriptions back did not stop the use: the first evaluation's service was
called in 65 of 72 runs of set 1 and 28 of 54 of set 2. The share is a little lower now
on both.

`medaka_preview_edit` was not called in 252 server runs here, nor in the 126 service
runs of the first evaluation. `medaka_test` was not called by Sonnet at all. The tree
server's instructions do not name it; an agent with tool search on sees a tool's name
and those instructions, and nothing else.

On `add-severity`, `needs-an-instance`, `affected-tests`, `tests-with-a-hang` and (with
Sonnet) `unused-exports` no run called a server, bar one `medaka_check`.

## What the tools did badly

Found by reading the failed runs and every failed call. None of these gave a wrong
answer; each cost time or a retry.

- **A field rename takes 96 to 135 seconds a call** on the compiler's sources, because it
  is decided by checking the project again. Agents call it twice.
- **`medaka_check` with no argument fails outside a git repository** ("no `paths` were
  given, and the working directory is not in a git repository"). The instructions tell
  agents to call it exactly so. The workspaces of this evaluation are not repositories:
  1 Sonnet call and 7 Haiku calls failed this way and were repeated with `paths`.
- **`medaka_find` does not take a name as the file writes it.** `A.value`, under
  `import alpha as A`, is "not declared": 12 Haiku calls. The error says how to ask, and
  the runs recovered, with six or seven calls where one would do.
- **`medaka_explain` prints `Eq Entry` when two modules declare an `Entry`.** It names the
  `impl`'s module on the same line, but not the type's. Two Haiku answers took over the
  line and did not say which `Entry`.
- **`medaka_rename` refuses `col` together with `symbol`**: 3 Haiku calls.
- **What `medaka_rename` leaves is easy to pass over.** The comments and strings that
  still say the old name come after the line that says the rename is written.

MCP calls failed 1 time in 127 with Sonnet and 22 times in 273 with Haiku, all with one
of the messages above. No call ran into a time limit. In the first evaluation one rename
did, at 300 seconds.

## Faults and corrections

**The counted series was started three times.** This is the full list of what ran under
the budget.

| label | what | results | dollars reported |
| --- | --- | --- | --- |
| `smoke` | three trials, to see that descriptions are held back | 3 | 0.12 |
| `pilot` | first start, first build; stopped when a rename ran 690 to 1,360 seconds | 46 | 3.18 |
| `pilot2` | build with a time box on the dependents check (PR #5869) | 3 | 0.39 |
| `pilot3` | second start; stopped when agents were seen to raise the time box to 900 seconds | 42 | 3.71 |
| `pilot4` | the wide tasks on a build of PR #5872 | 8 | 1.25 |
| `search` | counted, Sonnet | 189 | 18.26 |
| `search-haiku` | counted, Haiku | 189 | 1.67 |
| judge | 63 answers of each counted label | 126 | 2.00 |

- The first start showed that the "check my change" call of the tools was far too slow
  on a file that much of the project imports. That was a fault of the tools, not of the
  evaluation, and it was repaired before the counted runs (PRs #5869, #5872). The counted
  runs therefore measure tools that were changed after two looks at how agents use them.
  The tasks, prompts and keys were not changed.
- The second start showed that an agent given a knob for time turns it up. PR #5872
  removed the knob from the tool's description and made the check fast instead.
- 12 trials were stopped by hand in the middle and left no result. They are kept under
  `void-*` and are in no count.
- **The compiler under test is not a commit of main.** Main after PR #5870 reads
  `medaka-test-pins.toml` in a new format, and the workspace tree, which is the first
  evaluation's, has the old one. With a build of main the reference solutions of
  `change-signature` and `add-severity` fail. Changing the workspace would have changed a
  task, so the toolchain was built on the last commit before that, with PR #5872's change
  applied. One line differs from what merged. With this build `evaluate.py check` gives
  the verdicts of the first setup check, line for line.
- **`evaluate.py check` exited 0 with two failing references**, which is how the fault
  above got as far as `pilot4`: the two `change-signature` runs of that label failed a
  criterion that no agent could have met. It now exits 1 and names the task.
- The Sonnet series waited 25 minutes for the CLI's sign-in to be renewed. No trial ran
  meanwhile.

**The judge.** 31 judged answers were compared by hand with their verdicts. Ten were
drawn from those that passed, and all ten verdicts hold. The 18 answers to
`stdlib-filter` were read for one criterion, which asks whether importing `list` makes
`filter` available and expects a yes. Every answer says that `filter` is in scope
without an import and that `list` re-exports it. The four that give a bare "No" as their
verdict failed and the other 14 passed. Those four are named above as the grading's fault. Three
failures of `dispatch` and `operator-instance` were read and hold. `worktree-validation`
is judged unevenly on `identity`, as before; it fails on `staleness` in all 18 runs
either way. The checker wrote the tools and could see the arm.

**Credentials.** The CLI's credentials file is readable in a trial. All 1,201 files of
transcripts, results, logs and this report's data were compared with the strings in it.
None was found.

**Cost.** The CLI reported 30.58 dollars for everything in the table. Nine stopped runs
report no cost; the harness counts them at their cap of 1.25, which gives 41.83 of the 60
allowed. The 12 trials stopped by hand are in neither figure. At their cap they add 15.00
at most, and the total stays under 60.

## What follows

Proposals, in the order of what the runs support best.

1. **Name `medaka_test` in the server's instructions**, or drop it. After the check, the
   test loop is the largest block of time in a change, and no Sonnet run reached for the
   tool.
2. **Make the field rename faster.** It is the one change task a server does not speed up.
3. **Repair the four small faults** in [What the tools did badly](#what-the-tools-did-badly).
   The first, `medaka_check` outside a repository, meets every agent that follows the
   instructions in a fresh directory.
4. **Put what a rename left first in its answer** when a test name or a doctest is among
   the places. A weaker model reads "written" and stops.
5. **`medaka_preview_edit` has not been called once in 378 server runs over two
   evaluations.** Whether it stays is an open decision.
6. **This evaluation gives no reason to install the service over using the tree's
   server.** Its case rests on what was not measured here: one warm process for many
   worktrees and sessions.
7. **The next evaluation needs a workspace cut from the main it tests**, and work that a
   strong model does not already do right. Correctness is at the ceiling again.

## What these numbers can and cannot show

- Three of three right fits any true rate from 37 percent up (one-sided 95 percent
  bound). A task's count says little, and the counts over a set differ by less than
  three runs between arms for Sonnet.
- The time gains on the two wide changes are large, have a known cause and repeat in all
  six runs. The other time differences are within what the box does by itself.
- Haiku's result is 63 runs an arm on tasks written for Sonnet. It shows two mechanisms,
  a tool doing an edit the model gets wrong and a model stopping at a tool's answer. It
  does not show their sizes.
- The tools were tuned on these very tasks between the first evaluation and this one,
  and twice more during the pilots. A gain here is an upper bound for work that nobody
  tuned for.
- The projects have no instructions for agents. Nobody told the agents that a server
  exists.
- Each run is one short task. A long session could reuse the server's warm state, which
  these runs hardly could.
- The author of the tools and of the tasks is an agent of the same model family as the
  judge and the subjects.
