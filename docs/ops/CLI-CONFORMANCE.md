# CLI-CONFORMANCE.md — the ratified `medaka` command-line contract

**Status:** RATIFIED (conventions) / IN PROGRESS (conformance) — the four conventions below
are decided; the table records which cells already obey them and which are open defects the
`cli-one-program` sprint (#2354, umbrella #2301) drains.

---

## 0. What this document is, and how to re-derive it

`medaka` is twenty verbs behind one binary. It is also the highest-frequency first-hour
surface in the project: a stranger types four or five `medaka` invocations before reading one
line of `docs/spec/SYNTAX.md`, and cross-verb drift reads as slop immediately.

This file is the **single normative source** for how those twenty verbs handle arguments. It
ratifies four conventions (§1–§4), tabulates every verb against them (§5), re-derives every
claim #2301's body made (§6), and records two dispositions so the next agent finds a ruling
instead of re-deriving one (§7).

**Every column in §5 is machine-derivable, and none of it is hand-maintained.** Re-derive the
whole thing in one command:

```sh
make cli-conformance-census          # or: sh test/cli_conformance_census.sh
```

The census EXECUTES every verb of the built `./medaka` and reports the (exit code, stream,
message class) triple for each dimension. It derives the verb list from the binary's own usage
block, each verb's flag vocabulary from that verb's own `--help`, and whether a flag is really
parsed by *running the verb with it* — never by grepping the source for a literal, which
cannot attribute a flag to a verb. It asserts nothing and always exits 0: the non-conforming
cells below are known open defects, so a gate here would be red the day it landed. The
enforcing gate is the help/parse-arm agreement gate (sprint slice S-4).

> ⚠️ **Everything in §5 and §6 was derived by running a binary built from
> `cfa6aee8a7f7136dfe1abd7bbacac7ca72a60c3d`**, with `MEDAKA_STRICT=1` set on every probe so a
> stale binary would have failed loudly rather than answered (`[B-STALENESS]`/`[B-STDERR]`).
> A cell re-read off a stale binary is a census of last week's CLI.

---

## 1. Convention C1 — value syntax

> **Both `--flag <value>` and `--flag=<value>` are accepted, by every value-taking flag of
> every verb. Neither spelling is ever silently dropped, silently ignored, or reinterpreted as
> a positional argument. In prose — help texts, docs, this file — write `--flag <value>` for a
> single value and `--flag=<v1,v2>` for a comma-separated list.**

**Rationale.** The obvious ratification is to pick one spelling. Measurement says both single
choices break live callers, in opposite directions:

* the pre-commit hook depends on the `=` form — `.githooks/pre-commit:164` runs
  `"$MEDAKA" lint --only="$GATED_LINT_RULES" --deny="$GATED_LINT_RULES" "$f"`;
* the snapshot suite depends on the space form — `test/snapshot_bless.sh`
  runs `"$MEDAKA" snapshot --new --root "$ROOT" --out "$SNAPDIR/$sub" --stages "$stages"`.

More importantly, **the spelling is not the harm.** The harm is that the *unsupported*
spelling is, on four verbs, absorbed silently or misread as a filename:

```
$ medaka check-policy --allow=IO ok.mdk
No such file or directory                          # `--allow=IO` became the FILENAME
$ medaka manifest --fn=main ok.mdk
No such file or directory                          # ditto
$ medaka snapshot --check --stages=parse ok.mdk    # `--stages=parse` silently DROPPED:
                                                   # every stage renders, no message
$ medaka test --filter=zzz ok.mdk
medaka test: unrecognized flag '--filter=zzz' (known: …)   # loud — the conforming shape
```

> ⚠️ **Pre-C1 transcript.** The four lines above were captured before S-2 landed C1. Re-run
> today, all four now parse cleanly on both spellings — including the `test` line, which is no
> longer a rejection: `medaka test --filter=zzz ok.mdk` now behaves identically to `--filter
> zzz`. Left in place because it is still the correct illustration of *why* C1 was ratified
> (the three silent misreads it foreclosed); do not read it as current `test` behavior.

Accepting both spellings everywhere removes all three silent misreads at once and breaks
nothing. `lint` already models the loud half of this convention in the direction it does not
support, and its message is the wording to mirror:

```
$ medaka lint --deny rule-unused-import ok.mdk
medaka lint: --deny require a value in the form --flag=<rule1,rule2,...> (a bare
'--flag <rule>' space-separated form is not supported and would be silently ignored,
so it is rejected instead)
```

Under C1 that message stops being needed for `lint`, because the space form starts working —
but the *principle* it states ("would be silently ignored, so it is rejected instead") is the
one C1 generalises.

**Non-conforming cells:** `check-policy --allow=`, `manifest --fn=`, `snapshot --stages=` /
`--out=` / `--root=`, `codemod --strip=` / `--rename=`, `build -o=`, `lint --deny ` /
`--only ` / `--disable ` (space form). → **slice S-2** ✅ **DRAINED** — re-verified directly:
`check-policy --allow IO`/`--allow=IO`, `manifest --fn main`/`--fn=main`, `lint --deny
rule-not-eq`/`--deny=rule-not-eq`, `build -o=<path>`, and `snapshot --check --stages=parse` all
now parse the flag on either spelling instead of misreading it as a filename or dropping it.

**A value flag's value is consumed once, even when it is flag-shaped.** `medaka test --filter
--json f.mdk` takes `--json` as the filter substring and leaves JSON mode off: one token is
never both a value and a mode switch. Pinned by `test/diff_native_cli.sh`
(`test/filter-value-is-not-a-mode`).

---

## 2. Convention C2 — unknown-flag disposition

> **Every verb rejects an unrecognized `--`-shaped token appearing in a flag position. The
> rejection goes to stderr, names the offending token AND the verb's known flag set, and exits
> 1. No verb may treat an unrecognized `--` token as a filename, and no verb may ignore one.**
>
> **The wording is `medaka test`'s (#2316), verbatim in shape:**
>
> ```
> medaka <verb>: unrecognized flag '<token>' (known: <a>, <b>, <c>)
> ```

**Rationale.** Naming the valid set is what turns a rejection into a fix. **At the time this
convention was ratified** the tree carried **five** wordings for the same event — `unknown
flag: X` (`fmt`, `run`, `gate list`), `unknown option 'X'` (`new`, `repl`, `lsp`), `unknown
argument 'X'` (`mcp`, `codemod effect-labels`), `unknown codemod 'X'` / `unknown subcommand
'X'` (`codemod`, `gate`), and `unrecognized flag 'X' (known: …)` (`test`) — only the last of
which told the user what to type next. It was also the newest wording, landed by the
`test-vehicle-floor` sprint as the #2316 fix, and became the reference implementation this
convention generalises. **`S-unknown-flag-floor` and `S-help-truthfulness` have since unified
every verb onto this wording** (§5a); the five-wordings state above is history, not the
present tree — re-derive with `make cli-conformance-census` to see the current, unified set.

> ⚠️ **Two live behaviours C2 must not destroy**, both verified:
>
> * `dispatchSub` (`compiler/driver/medaka_cli.mdk:359-366`) intercepts `--help`/`-h` **at the
>   first position only**, deliberately (#1348). `medaka run prog.mdk --help` must keep
>   handing `--help` to the *program*:
>   ```
>   $ medaka run argv.mdk --help
>   ["--help"]
>   ```
> * Everything after the first positional under `medaka run <file>` is the program's argv,
>   `--`-shaped or not:
>   ```
>   $ medaka run argv.mdk -- --foo
>   ["--", "--foo"]
>   ```
>   Note that `--` is passed through as an ordinary argument, not consumed as a separator.
>   That is the current contract and C2 does not change it.
>   `--policy`, `--no-confine` or `--engine` there (`medaka run prog.mdk --policy p.toml`)
>   reaches the program and has no effect on the run; one line on stderr says so and where
>   to write the flag. A `--` before it silences the line, as does `--json`.
> * `medaka run -` takes the program text from standard input and names it `<stdin>` in every
>   diagnostic; the words after `-` are the program's argv. The program's own stdin is already
>   consumed, so its `readAll`/`readLine` see end-of-file; a script that is also a filter must
>   be run from a file. A stdin program has no directory, so relative imports and the
>   `medaka.toml` walk-up resolve against the current working directory. Text that is empty,
  unreadable or not valid UTF-8 is refused, as a source file that is not UTF-8 is.

**The disposition classes**, as the census reports them:

| Class | Meaning | Conforms? |
|---|---|---|
| `REJECT-NAMED` | rejected, message names the token | ✅ (⚠️ only `test` also names the known set) |
| `REJECT-VAGUE` | rejected, but the message prints the command's *shape*, not the mistake | ❌ |
| `AS-FILENAME` | not rejected — the token became a positional and the verb tried to `open()` it | ❌ **S0-shaped** |
| `SILENT-ACCEPT` | exit 0, nothing printed — indistinguishable from a clean run | ❌ **the worst cell** |

**Non-conforming cells (AS OF THE PRE-SPRINT BASELINE):** `lint` (SILENT-ACCEPT), `check` /
`doc` / `check-policy` / `manifest` (AS-FILENAME), `build` / `new` / `snapshot` (REJECT-VAGUE),
plus `snapshot`'s *second* hole — with a mode supplied, any unknown flag was dropped without a
word:

```
$ medaka snapshot --check --zzz-not-a-flag ok.mdk
ok.mdk: FAIL no snapshot at ok.md …          # ran normally; --zzz never mentioned
```

→ **slice S-2** ✅ **DRAINED**, through ONE shared rejection helper (each verb supplies its name
and its known-flag set; the helper owns the check, the wording and the exit code). Re-verified
against the current binary: every one of the twenty verbs now falls in the `REJECT-NAMED`
class, **`new` included** — ✅ **DRAINED by S-5**: `runNewCmd`'s arity-mismatch arm (0 or 2+
args) now scans for a leading-dash token and C2-names it before falling back to the generic
usage line, so `medaka new --zzz ok.mdk` (the census's own 2-positional probe shape) no longer
reads as `REJECT-VAGUE` just because it also has too many args; the genuine single-arg case
(`medaka new --zzz`) already rejected this way since S-2. `snapshot`'s second hole is closed
too: `medaka snapshot --check --zzz-not-a-flag ok.mdk` now answers `medaka snapshot:
unrecognized flag '--zzz-not-a-flag' (known: --check, --new, --bless, --isolate, --worker,
--out, --root, --stages)`, rc 1.

---

## 3. Convention C3 — exit-code semantics

> **Three codes, two of them used:**
>
> | Code | Means | Examples |
> |---|---|---|
> | **0** | the verb did what it was asked and the answer is *clean* | `check` with no errors; `fmt --check` on formatted input; any `--help` |
> | **1** | **everything else the verb can report** — usage error, unknown flag, missing or unreadable target, an empty target set, findings that constitute failure, compile error, runtime error | all of the below |
> | **2** | **RESERVED. No `medaka` verb may exit 2.** | — |
>
> **And "no `.mdk` files found" is a usage error**: one (stream, code) pair, `(stderr, 1)`,
> for every verb. A target set that matched nothing is never success.

**Rationale, part one — why 2 goes away.** Today `2` is emitted by `fmt`, `codemod` and `new`
only, and it does not mean one thing even there: in `fmt` it covers both "unknown flag" and
"no `.mdk` files found", while `check`/`run`/`test` report the very same usage errors as `1`.
A third code that distinguishes nothing is worse than two codes that distinguish one thing,
and *no in-tree consumer branches on it* — derived, not assumed: every `-eq 2` / `= "2"`
comparison under `test/`, `scripts/` and `.githooks/` is a gate script testing its **own**
skip code or another *script's* exit status, never a `medaka` verb's. Note in particular that
`fmt` already exits **1**, not 2, for its main finding ("unformatted files present",
`test/diff_compiler_fmt_write_safety_test.mdk:60`), so converging 2→1 leaves that gate untouched.

**Rationale, part two — why "found nothing" is a failure.** The three verbs that accept a
directory disagree on the empty case in all three dimensions at once:

```
$ medaka fmt  empty/    → stderr "medaka fmt: no .mdk files found"    exit 2
$ medaka test empty/    → STDOUT "medaka test: no .mdk files found"   exit 0
$ medaka lint empty/    → (nothing at all)                            exit 0
```

`test` is the load-bearing one: **a test command that ran zero tests and exited 0 is the
"didn't run looks like passed" failure the whole test arc exists to close.** `lint`'s silence
is the same defect one degree worse. Both must become `(stderr, 1)`.

> This convention is the **one decision that spans slices S-2 and S-3** and is made here, once:
> S-2's new rejections and S-3's convergence both use **exit 1**. If S-2 chose per-verb and S-3
> converged afterwards, S-2's fixtures would pin the wrong number and S-3 would re-bless
> goldens it should never have touched.

**Non-conforming cells (AS OF THE PRE-SPRINT BASELINE):** `fmt` (2 on usage error and on empty
target set), `codemod` (2), `new` (2), `test` (0 on empty target set), `lint` (0 on empty
target set, 0 on unknown flag). → **slice S-3** ✅ **DRAINED** — re-verified against the
current binary: `fmt`, `codemod` and `new` now exit **1** on both a usage error and an unknown
flag; `test`'s and `lint`'s empty-target-set case are now `(stderr, 1)`, matching every other
verb (`sh test/cli_conformance_census.sh`, "usage-error exit code + stream" and
"empty-directory target" sections, current run).

---

## 4. Convention C4 — stream discipline

> **stdout carries the ANSWER the verb was asked for** — inferred schemes, generated Markdown,
> the TOML manifest, formatted source, the JSON envelope, help text, and the user program's own
> output under `medaka run`.
>
> **stderr carries everything else** — diagnostics, usage errors, unknown-flag rejections,
> warnings, progress, timing.
>
> A plain-text diagnostic carrying a `help` ends with a `  help: <text>` line after its caret block;
> under `--json` the same text is the diagnostic's `help` field.
>
> **Under `--json`, the answer channel carries exactly one JSON document and nothing else.**
> For fifteen verbs the answer channel is stdout. `medaka run` is the single deliberate
> exception: its stdout belongs to the user program, so `run --json`'s envelope goes to
> **stderr**, and *stderr is therefore `run`'s machine channel* and must be equally pure.
>
> 🚨 **A human-readable writer that would corrupt the machine channel is ROUTED, never
> SUPPRESSED** (`[W-QUIETER]`). Silencing the staleness warning under `--json` would make a
> stale binary invisible to every MCP/LSP consumer — a severity increase dressed as a fix. It
> belongs in the envelope (the mechanism already exists: `noticedResult`,
> `compiler/tools/mcp.mdk`) or on a documented third channel.

`medaka test --json` answers on stdout, an abort of the target's code included. A doctest, property or
test that stops its process (a stack overflow, a panic), or that `--timeout` ended, is a row of the report with status `error`, on
every engine, and the envelope on stdout is one complete document. Stderr carries prose: the `[perf]`
lines when `MEDAKA_PERF` is set, what the tests wrote there themselves on the eval engine (a compiled
probe's is in the row's `detail`), and the staleness notice. Only an abort of the `medaka test` process
itself, with an interpreting engine selected and after its phases start, leaves no report: it writes the
`run --json` error envelope to stderr with the seed as a top-level `seed` member, after any such prose.

A program refused before any of it runs, because it cannot be read, does not parse, does not load or does
not check, is that one JSON document as well, on the verb's own channel and with its usual exit code:
`check`, `build` and `lint` print the `{"files":[...]}` envelope on stdout, `run` prints the same envelope
on stderr, and `test` prints its report on stdout with the refusal's text in `typeError`. A usage error (an
unknown flag, a missing argument, a directory where a file is wanted) is not about a program and stays prose
on stderr.

On `run --json` the staleness notice and the `[perf]` lines ride inside the envelope on an abort, except
that an abort raised in the C runtime drops the notice; what the program wrote to stderr itself comes before
the envelope and is outside the contract.

**Rationale.** A machine consumer reads one stream. A verb that answers on the other one is
unavailable to it however well-formed its JSON is — and a verb that mixes prose into the
answer stream is worse, because the consumer parses *most* of the time.

**Measured violations (AS OF THE PRE-SPRINT BASELINE — all four ✅ DRAINED by slice S-3;
re-verified against the current binary below each).**

*(a) `run --json`'s channel is corrupted by two different writers.* Both reproduce:

```
$ MEDAKA_PERF=1 medaka run --json panic2.mdk 2>&1 >/dev/null
[perf] load	0.04289889335632324s	panic2.mdk
[perf] check	0.07178306579589844s	panic2.mdk
{"files":[{"file":"panic2.mdk","diagnostics":[{"code":"E-DIV-ZERO", … }]}]}

$ MEDAKA_ROOT=/var/tmp/fakeroot medaka run --json panic2.mdk 2>&1 >/dev/null
warning: this ./medaka was built from compiler or stdlib source that differs from
/var/tmp/fakeroot; rebuild with `make medaka`
{"files":[{"file":"panic2.mdk","diagnostics":[{"code":"E-DIV-ZERO", … }]}]}
```

⚠️ This is **not** the defect the 2026-08-30 adversarial pass reported, which was about
`check`. On `check` the envelope is on stdout and both writers are on stderr, so `check --json`
is clean — see §6, exemplar **X9**. The `--json` corruption is real and it lives on `run`,
where the envelope shares stderr with the prose. Fixing the wrong verb would have left it.

✅ **DRAINED by S-3 — routed, not suppressed.** Both writers now land INSIDE the JSON envelope
as extra fields, re-verified:

```
$ MEDAKA_PERF=1 medaka run --json panic2.mdk 2>&1 >/dev/null
{"files":[{"file":"panic2.mdk","diagnostics":[{"code":"E-DIV-ZERO", …}]}],"perf":["[perf] load\t0.036s\tpanic2.mdk","[perf] check\t0.065s\tpanic2.mdk"]}

$ MEDAKA_ROOT=/tmp/fakeroot medaka run --json panic2.mdk 2>&1 >/dev/null
{"files":[{"file":"panic2.mdk","diagnostics":[{"code":"E-DIV-ZERO", …}]}],"staleBinary":"warning: this ./medaka was built from compiler or stdlib source that differs from /tmp/fakeroot; rebuild with `make medaka`"}
```

stderr now carries exactly one JSON document on both paths. (`MEDAKA_STRICT=1` combined with
`MEDAKA_ROOT` still hard-exits before any envelope is produced, per `[B-STALENESS]` — that is
strict mode doing its job, not a residual of this defect.)

*(b) `check-policy` puts its verdict — the thing it was asked for and the reason for its
nonzero exit — on stdout, while every sibling verb reports failure on stderr:*

```
$ medaka check-policy ok.mdk ; echo "rc=$?"
rejected. no 'transform' entry found          # ← stdout
rc=1
```

✅ **DRAINED by S-3** — re-verified: `medaka check-policy ok.mdk` now prints `rejected. no
'transform' entry found; …` to **stderr**, stdout empty, rc 1.

*(c) `codemod` prints its usage error to stdout* (`medaka codemod` with no arguments: exit 2,
usage on stdout, stderr empty).

✅ **DRAINED by S-3** — re-verified: `medaka codemod` with no arguments now prints its usage
block to **stderr**, stdout empty, rc **1**.

*(d) `test`'s "no .mdk files found" is on stdout* — see §3.

✅ **DRAINED by S-3** — see §3's re-verification above: now `(stderr, 1)`.

→ **slice S-3**, closed. The `run --json` routing choice landed as envelope-embed (extra
`perf`/`staleBinary` fields), not a documented third channel.

### 4b. Environment switches of the emit entries

The LLVM and Wasm emit entries read these once per process into the Core IR pass
configuration; `medaka build` passes its environment and its stderr through to the
emitter child, so they work on a build with no CLI flag.

| Variable | Effect |
|---|---|
| `MEDAKA_CORE_LINT` | `1` checks the Core IR after every lowering pass (and the input), and a finding aborts the emit naming the pass; `0` checks nothing. Unset, the two emit entries behind `medaka build` check the program the last pass leaves: a finding aborts the build as an internal error, names no pass and says to set `1`, and a fault that one pass leaves and a later pass removes is not seen. On the emit of the compiler's own CLI graph the unset check is about 0.2% of the emitter's instructions and `1` about 4% (2026-12-23). `test/run_gates.sh`, `make test` and the two-stage `make medaka` that CI takes set `1`, so the passes are checked one by one there; the builder of a one-stage `make medaka` runs with `0`. Library callers of the lowerings (tests, tools, the interpreter's lowerings) never lint unless they pass a config whose `lint` says to. Any value other than `1` or `0` is a usage error (exit 1) naming the valid values. |
| `MEDAKA_EMIT_AUDIT` | `1` has the LLVM emitter validate the Core it is given and audit every call and symbol of the text it prints; `0` keeps only the extern refusals. Both checks fail only on a compiler defect, and the output is the same either way. The default is on; `test/build_native_medaka.sh` turns it off for the builder of a one-stage `make medaka`. Any value other than `1` or `0` is a usage error (exit 1) naming the valid values. |
| `MEDAKA_DUMP_CORE_AFTER` | A comma-separated list of lowering pass names, `input`, or `all`; the program after each named pass is written to stderr under a `[core-after <pass>]` line. `input` is the program before the first pass (the one the lint checks under that name), and `all` means every pass but not `input`. An unknown name is a usage error (exit 1) naming the valid names. |
| `MEDAKA_SPECIALIZE_REPORT` | `1` writes a deterministic dictionary-specialization report to stderr during emitting lowering; unset or `0` collects no report. Other values are usage errors. The report names selected/reused workers, full dictionary evidence, budget usage and the first applicable rejection reason for original dictionary application sites. See [the specialization design](../../archive/design/DICTIONARY-SPECIALIZATION-MVP.md#developer-report). |

---

## 5. The conformance table

Derived by `make cli-conformance-census` at base `cfa6aee8a`. ✅ conforms · ❌ does not ·
`—` not applicable.

### 5a. Unknown-flag disposition (C2) and usage-error exit code (C3)

Probe: `medaka <verb> --zzz-not-a-flag ok.mdk` (disposition), `medaka <verb>` (usage error).

**Re-derived against the current binary (post S-2/S-3/S-4/S-5) — this table no longer matches
the pre-sprint baseline captured when it was first written; every cell below is current.**

| Verb | Unknown flag → | rc | stream | C2 | Usage error rc | C3 |
|---|---|---|---|---|---|---|
| `check` | `medaka check: unrecognized flag '--zzz…' (known: --json, --types, --quiet, --allow-internal, --target, --changed, --since)` | 1 | stderr | ✅ | 1 | ✅ |
| `fmt` | `medaka fmt: unrecognized flag '--zzz…' (known: --check, --stdout, --write, -w)` | 1 | stderr | ✅ | 1 | ✅ |
| `new` | `medaka new: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ **DRAINED by S-5** (was REJECT-VAGUE — `runNewCmd`'s 2+-arg arm now C2-names a leading-dash token before its generic usage line) | 1 | ✅ |
| `fetch` | `medaka fetch: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ | 1 (more than one target) | ✅ |
| `add` | `medaka add: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ | 1 (no argument, or more than one) | ✅ |
| `build` | `medaka build: unrecognized flag '--zzz…' (known: --keep-ir, --allow-internal, --json, …)` | 1 | stderr | ✅ | 1 | ✅ |
| `regions` | `medaka regions: unrecognized flag '--zzz…' (known: --allow-internal, -o, --budget)` | 1 | stderr | ✅ | 1 (no program, or more than one) | ✅ |
| `run` | `medaka run: unrecognized flag '--zzz…' (known: --json, --allow-internal, --release, --target)` | 1 | stderr | ✅ | 1 | ✅ |
| `test` | `medaka test: unrecognized flag '--zzz…' (known: --native, --json, --engines, --filter, --seed, --cases)` | 1 | stderr | ✅ **reference** | 1 | ✅ |
| `snapshot` | `medaka snapshot: unrecognized flag '--zzz…' (known: --check, --new, --bless, --isolate, --worker, --out, --root, --stages)` | 1 | stderr | ✅ | 1 | ✅ |
| `doc` | `medaka doc: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ | 1 | ✅ |
| `docs` | `medaka docs: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ | 0 (lists the topics) | — |
| `lint` | `medaka lint: unrecognized flag '--zzz…' (known: --fix, --json, --cache, --disable, --only, …)` | 1 | stderr | ✅ | 1 | ✅ |
| `codemod` | `medaka codemod: unknown codemod '--zzz…'` | 1 | stderr | ✅ (names the token; the sub-name arm doesn't have a flag set to name, same shape as `gate`) | 1 | ✅ |
| `check-policy` | `medaka check-policy: unrecognized flag '--zzz…' (known: --allow, --policy, --fn, --target)` | 1 | stderr | ✅ | 1 | ✅ |
| `manifest` | `medaka manifest: unrecognized flag '--zzz…' (known: --fn, --tests, --target)` | 1 | stderr | ✅ | 1 | ✅ |
| `gate` | `medaka gate: unknown subcommand '--zzz…' (expected: list, run, verify, explain, reach, ci, balance, budget)` | 1 | stderr | ✅ | 1 | ✅ |
| `interface` | `medaka interface: unknown subcommand '--zzz…' (expected: write, show, verify)`; per subcommand, `medaka interface write: unrecognized flag '--zzz…' (known: --help, -h, --stdlib, --target)` | 1 | stderr | ✅ | 1 | ✅ |
| `repl` | `medaka repl: unrecognized flag '--zzz…' (known: --engine)` | 1 | stderr | ✅ (`--engine eval\|vm`, default `vm`; `eval` is the tree evaluator) | 0 (starts a session) | — |
| `lsp` | `medaka lsp: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ | 0 (starts the server) | — |
| `mcp` | `medaka mcp: unrecognized flag '--zzz…' (known: none)` | 1 | stderr | ✅ (an empty `ArgSpec`, the same shape as `lsp` and `repl`) | 0 (starts the server) | — |
| bare / `help` / `--help` / `-h` | prints usage | 0 | stdout | — | — | ✅ |
| `--version` / `-v` / `version` | `medaka 0.1.0-preview` | 0 | stdout | — | — | ✅ |

`medaka run` uses the bytecode VM. `--engine vm` and `--engine=vm` select
it explicitly. Use `--engine eval` or `--engine=eval` for the tree evaluator.
Put the option before the file name. Arguments after the file belong to the
program, including arguments spelled `--engine`.

`medaka test --engines vm` checks and compiles doctests, properties and named tests
to bytecode. Each probe section runs in a fresh VM process with the invocation's
seed. A mixed list such as `--engines vm,native` requires every selected engine
to pass. Plain `medaka test` uses the native engine.

`medaka test` picks one program-RNG seed per invocation: `MEDAKA_SEED` when set (a malformed value is
a usage error, exit 1), else OS entropy. Every engine uses it, the in-process eval engine and each
spawned native probe, props worker and per-file child alike. A run in which tests, doctests or
properties ran and something failed prints `seed: N (rerun with MEDAKA_SEED=N)` once, before its
summary lines, and a directory run prints it after the last file; a green run, and a refusal before anything
ran (a type error, a missing capability, a bad target, a program that did not build), print nothing extra.

A file whose tests did not start ends with `<file>: not run (<why>)` on stderr in place of a `P/T passed`
line: `type error`, `name error`, `parse error`, `not loaded`, `no prelude`, `not readable`, `pin error` or
`build failed`. The exit code is 1, as for a failed test. Under `--json` the two are told apart by
`typeError`, or by `buildError` for a program that did not build; the tests it holds are `error` rows whose
`detail` opens with `not run: `. A test that fails with a message of that opening (`fail "not run: ..."`, for a
tool the machine lacks) is shown as `NOT RUN`, is counted apart in the summary (`, N not run`), and
still makes the run exit 1.

`medaka test --timeout SECONDS` ends a test, doctest or property that runs for longer and reports it as
an error; the tests after it still run. There is no limit without the flag. A failing `--json` run adds the same N as a top-level integer `seed` member
(a green run and a refusal add none). Code under test that aborts under the eval engine (a runtime error, a panic raised in the evaluator's own compiled code, a stack overflow, running out of memory) stops the interpreter's child process and is reported as an `error` row, so the run still prints its summary, its seed line and, under `--json`, its envelope on stdout. An abort before the target's tests start (a parse error, a type error the typechecker reports, a refusal) prints no seed, and neither does `medaka run`. A file with tests and no doctests runs untyped, so a type error in it surfaces as a runtime error after the tests start and prints the seed. The native engine's summary and seed line are unchanged. `medaka repl` draws from the same stream and honours `MEDAKA_SEED`, with no print.

There is no residual C2 cell left in this table — `new` was the last one and S-5 drained it.

`test`'s usage-error cell holds only **outside a project**, which is where the census probes
from (a scratch directory with no `medaka.toml` above it). Since #3443, a no-target `medaka
test` inside a project is not a usage error: it tests the project at the nearest `medaka.toml`
at or above the cwd, walked like a directory target, and names that root on stderr (a
no-target `medaka lint` finds its root the same way). Outside a project it exits 1 on stderr
and names both fixes. `medaka test --json` with no target is refused `(stderr, 1)` either way,
because `--json` reports on a single file.

### 5b. Empty target set (C3) — probe `medaka <verb> empty/`

**Re-derived against the current binary — every row below is current, not the pre-sprint
baseline.**

| Verb | Message | stream | rc | C3 |
|---|---|---|---|---|
| `fmt` | `medaka fmt: no .mdk files found` | stderr | 1 | ✅ |
| `test` | `medaka test: no .mdk files found` | stderr | 1 | ✅ |
| `lint` | `medaka lint: no .mdk files found` | stderr | 1 | ✅ |
| `codemod` | `medaka codemod: missing codemod name — 'empty' is a path, and a codemod name must come first` | stderr | 1 | ✅ (no longer reads the directory as a codemod NAME) |
| `check` | `medaka check: no .mdk files found` | stderr | 1 | ✅ |
| `doc` / `check-policy` / `manifest` / `build` | `medaka <verb>: empty: Is a directory` | stderr | 1 | ✅ names the verb and the path |
| `run` | `medaka run: empty: Is a directory` | stderr | 1 | ✅ names the verb and the path; a missing file path is reported as `error: no such file: <path>`, and under `--json` as an `R-FILE-NOT-FOUND` envelope |
| `snapshot` | usage line | stderr | 1 | ✅ |

### 5c. `--json` availability and channel (C4) — probe `medaka <verb> --json bad.mdk`

**Re-derived against the current binary.** The probe target (`bad.mdk`) is a STATIC TYPE ERROR
(`main = println (1 + True)`, `test/cli_conformance_lib.sh`), not a missing file, so `run`'s row
below exercises the SAME compile-error path §4(a) covers directly — §2798 drained it, and this
census confirms the drain from the outside.

**Order.** Within one file's `diagnostics`, the typechecker's errors come before its warnings,
wherever they stand in the source. This holds for the `Display` error on a `main` that cannot be
printed too. A consumer that wants source order sorts by `range`.
Pinned by `test/check_json_fixtures/order_errors_before_warnings.mdk`.

| Verb | Channel | rc | Verdict |
|---|---|---|---|
| `check` | stdout | 1 | ✅ |
| `build` | stdout | 1 | ✅ |
| `lint` | stdout | 0 | ✅ |
| `test` | stdout | 1 | ✅ |
| `run` | stderr | 1 | ✅ envelope on STDERR — a stdout consumer sees nothing; deliberate that stdout is the program's own (§4), and §4(a)'s routing (perf/staleness INTO the envelope) applies here too |
| `doc` | none | 1 | ✅ honestly rejected (`medaka doc: unrecognized flag '--json' (known: none)`) — was accepted-and-ignored |
| `docs` | none | 1 | ✅ honestly rejected (`medaka docs: unrecognized flag '--json' (known: none)`); its output is Markdown |
| `check-policy` | none | 1 | ✅ honestly rejected (`medaka check-policy: unrecognized flag '--json' (known: --allow, --policy, --fn, --target)`) — was read as the FILENAME |
| `manifest` | none | 1 | ✅ honestly rejected (`medaka manifest: unrecognized flag '--json' (known: --fn, --tests, --target)`) — was read as the FILENAME |
| `snapshot` | none | 1 | ✅ honestly rejected (`medaka snapshot: unrecognized flag '--json' (known: …)`) — was accepted and silently ignored |
| `fmt` | none | 1 | ✅ honestly rejected (`medaka fmt: unrecognized flag '--json' (known: …)`) |
| `codemod` | none | 1 | ✅ honestly rejected |
| `gate` | none | 1 | ✅ honestly rejected at top level — `--json` is a per-subcommand flag. `medaka gate list --json` emits the registry array on stdout, rc 0. (`gate run --json` writes the run report; `--dry-run` short-circuits before it, so it is not exercised by this probe.) |
| `interface` | none | 1 | ✅ honestly rejected at top level — `--json` is not a flag of any `interface` subcommand. |

**The prelude's elaborated trees (`stdlib/core.mdke`).** `medaka interface show <file.mdke>` prints
the header (format, source hashes, compiler identity), the declaration, evidence and binder counts,
the id counters and the digest; `interface verify` is `fresh` only when `core.mdki` and `core.mdke`
both are and the counters describe the rows, and names a bad `.mdke` as `stale: elaborated trees
(.mdke) <component>`. The digest covers the counters line. A stale `core.mdke` (header mismatch,
truncation, unknown format, bad digest, counters that do not describe the rows) makes `run`,
`build`, `test`, `check-policy`, `manifest` and `repl` elaborate core as before and print one
stderr line per verb invocation, `prelude trees stale: elaborating stdlib/core.mdk (<component>)`.
A fresh `core.mdke` beside a `core.mdki` that does not load is the same stale verdict, because the
tree arm needs both: the component is `interface` for a missing `core.mdki` and `interface
<component>` (`compiler`, `file`, `format`, `sources`) for a stale one. A missing `core.mdke`, or
`MEDAKA_NO_INTERFACE=1`, is silent. Under `--json`, `run` and `build` carry the line as the
envelope's `stalePreludeTrees` field (routed like `staleBinary`, §4) and print it as prose on a
non-envelope exit. `MEDAKA_STRICT=1` exits 1 on the stale line for each of those verbs. An emitter
child never prints the line and never exits on it.

**The prelude's declarations (`stdlib/core.mdkd`).** `medaka interface show <file.mdkd>` prints the
header (format, source hashes, compiler identity), the declaration counts, the two binder runs
(`Nr`, `B0r`, `Nc`, `B0c`) and the digest. `interface verify <module.mdk>` is `fresh` only when
`core.mdki`, `core.mdke` and `core.mdkd` all are, and names a bad `.mdkd` as `stale: declarations
(.mdkd) <component>`: `verify` applies the acceptance the loader applies, so a digest-valid file whose
body does not decode, or whose counters do not describe its trees, is stale there too. A stale or missing `core.mdkd` makes the verb parse and desugar the runtime and
core texts as before and print one stderr line, `prelude decls stale: parsing stdlib/core.mdk
(<component>)`. The verbs that print it are `check`, `check --json`, `lsp`, `mcp`, `run`, `run --json`,
`build`, `build --json`, `check-policy`, `manifest`, `repl` and plain `test` (which also exits 1 on it
under `MEDAKA_STRICT`); `doc` and `test --json` load silently. The set is the callers of
`loadCheckPrelude`, `takeShippedPrelude`, `reportChildTrees`, `nativeTreesReport` and
`jsonPreludeNotices` under `compiler/driver/` and `compiler/tools/`, and of `holdTestPrelude True` in
`compiler/tools/test_cmd.mdk`; `make cli-conformance-census` lists the verbs but not which load
the prelude's files.
Under `--json`, `run` and `build` carry the line as the envelope's `stalePreludeDecls` field, and
`check --json` prints it on stderr only. `MEDAKA_STRICT` (any non-empty value) stops the verb on the
line with exit 1, as it does for the trees line.

**The other stdlib modules' interfaces (`stdlib/<module>.mdki`).** `medaka interface write
<module.mdk>...` (or `--stdlib`, below) checks every module named in one drive per profile (the full IO join and
`wasmgc/browser-worker`, or each `--target`) below the stdlib directory that holds `runtime.mdk`
and `core.mdk`, and writes `<module>.mdki`, `<module>.mdke` and `<module>.mdkd` beside each checked module. A module's file holds one section per
distinct interface, each listing the joins it is valid under, and is keyed by the module's import
closure (its id, its source digest, its imports' key digests, the two prelude digests and the
compiler), not by a path or a process. A module that does not check under a profile has no section
for it; a module that checks under none, or that imports one that does not, leaves no file, has its
diagnostics printed, and makes the command exit 1, while the other modules named are still written.
A module that does not load fails the whole command (`medaka interface write: cannot load <paths>:
<the loader's message>`) and nothing is written. The `.mdke` holds the module's marked declarations, evidence and grant information. Its digest of the companion `.mdki` ties both files to the same recording. `interface show <file.mdki>` reads the header tag
(`medaka-module` for a module's file) and prints the key fields, the high-water (the largest
existential or pattern-authority id the sections hold: a quantified id is replaced by a fresh
variable when a scheme is instantiated, and a module holding a weak top-level variable is never
written), the section count and, per section, its joins and counts. `interface verify <module.mdk>...` reads
the facts header and every tree section, including its matching facts, and prints `fresh`, `stale: <component>` (`module`, `source`, `imports`, `prelude`,
`compiler` or `format`; `source` also when the module does not load) or `missing`, exit 0 only on
`fresh`; with several modules each line is `<module.mdk>: <verdict>`. `--stdlib`, on `write` and on
`verify` in place of the modules named, stands for every non-test module below the stdlib directory
the binary resolves (`MEDAKA_ROOT/stdlib`, else the binary's own directory): `core`, `runtime` and
the others, with the prelude written first as always; a module named beside it is a usage error
(exit 1). That list has one producer, `driver.interface_files.stdlibModulePaths`; `make medaka` and
both CI binary setups call `interface write --stdlib` and `interface verify --stdlib`, so
`runtime.mdki` is written too and a module that imports `stdio_async` is served. The format version
is 11. The index line repeats the header's high-water, which the header's digest covers, and a
header whose `(high n)` is not the index's is refused (`stale: file`) before any section is read.

Each module's `.mdkd` holds the located declarations returned by the parser before the loader
resolves imports, in three parts, each a line of its own with its own digest: the module's
imports, its heads (every declaration, a body an importer does not read replaced) and the whole.
A reader takes one part and neither hashes nor decodes the others: plain `check` takes the heads
of each stdlib module it serves from its interface file, a `run` that may be answered from its
kept object takes the imports (the heads under `--policy`), and every other reader the whole. A
load that took parts and then needs a body (a module `check` turns out to check, a `run` with
nothing kept) is taken again whole, each module parsed once. Both forms of `check` and plain
`run` on either engine read this file for
sources in the physical stdlib directory. Its header identifies the module, exact source bytes,
format and compiler. A missing
file or a different source text falls back to parsing. A misplaced or damaged file produces a
diagnostic and falls back, or exits 1 under `MEDAKA_STRICT`. `MEDAKA_NO_INTERFACE` disables this
reader as well. `interface verify` checks the syntax body and its digest alongside the other files.
The editor consults saved syntax on a dependency's first parse-cache miss. Open buffers supply
their current text. An unusable file falls back to the parser, and the language server reports a
damaged file in a `window/logMessage` warning while continuing to publish source diagnostics.
Project diagnostics and type queries also reuse a fresh checked stdlib interface. An edit to
a library or its imports selects the current source graph silently. Repeated requests preserve
the identity of a verified interface while its bytes, import closure and selected IO join match.

`check`, `check --json` and a linked `run --engine vm` serve a stdlib module from its `.mdki` when the file is fresh (its key
matches the module's import closure now) and holds a section for the drive's IO join; every other
module is checked, and so is every module that imports one that was. A file that is missing, or has
no section for the join (`--target wasmgc/edge`), is checked silently. A file that is stale or does
not decode makes the verb check that module and print one stderr line,
`stdlib module interfaces stale: checking stdlib/<module>.mdk (<component>), ...`, naming each such
module with `module`, `source`, `imports`, `prelude`, `compiler`, `format` or `file`; `check --json` prints it
on stderr too, not in the envelope. When the prelude's text moved, core's own line
(`prelude interface stale: ...`) comes first. `MEDAKA_NO_INTERFACE=1` turns every module's file off
with core's, silently. `MEDAKA_STRICT` (any non-empty value) stops the verb on the stale line with
exit 1, as it does for core's. Files that another compiler wrote are all stale for that one
reason, so of the lines on stderr that say `(compiler)` a process prints only the first, and none
after the warning that the binary is older than its sources; `MEDAKA_STRICT` and the JSON channels
are as they were. A section other than the one the join selects is not read on this
path, so only `interface show` verifies it. The VM run takes the full drive when the package
does not apply, `MEDAKA_VM_LINK=closed`, or `--json` is selected. If user-only lowering
cannot handle a program after a served drive, the run retries with the full drive.

Plain `run` with the eval engine and the emitter child of a plain native `build` read the matching tree section and its companion facts.
A plain multi-module `test` reads the same files. Interpreter doctests reuse the same
relocated imports when they elaborate the entry a second time with its examples.
A test sibling can use its subject's private bindings because the parent checks that module from source.
Each reader moves the saved evidence into a fresh range and matches the saved binders to the declarations
in this process. This lets one program import libraries written by separate compiler processes.
A missing tree section falls back to source. A damaged tree file or a missing or mismatched
facts companion follows the same stale-file reporting and strict-mode rules as `check`.

✅ **DRAINED by S-5.** `check --types` under `--json` used to be a silent drop: `medaka check
--types ok.mdk` printed `main : Unit`; `medaka check --json --types ok.mdk` printed the same
envelope as without `--types`, no message, no note in `checkHelpText`. The envelope has no
field for a human-text scheme dump, so composing the two was a bigger design decision than
this residual warranted — instead the no-op is now EXPLICIT: `medaka check --json --types
ok.mdk` writes `medaka check: --types has no effect under --json; the envelope carries no scheme dump
field)` to stderr before the (byte-identical) JSON envelope on stdout, and `checkHelpText`
documents it under `--types`. `check --quiet`, which prints the diagnostics and the verdict and no
scheme, is refused beside `--json` and beside `--types` (exit 1): each asks for another output.

### 5d. `--help` (C4) — probe `medaka <verb> --help`

**Every one of the twenty-one verbs answers `--help` on stdout with exit 0.** This column is
fully conforming and is the CLI's best-behaved dimension. `dispatchSub` covers sixteen verbs
centrally; `build`, `new`, `repl`, `lsp`, `mcp` special-case it internally (#1348).
A verb with subcommands answers `medaka <verb> <subcommand> --help` the same way, with the
verb's text: `gate`, `interface` and `codemod <name>`.

### 5e. Help/parse-arm agreement — derived

The census probes **every `--`-shaped token each verb's own `--help` advertises** against that
verb (walking each subcommand for the multi-subcommand verbs) and reports any the verb
rejects. **At this base that list is empty**: no verb advertises a flag its own parse arms
lack.

The census's *second* agreement probe covers what the first is blind to — a help text naming
**another** verb's flag in passing. That one finds exactly one row, and it is #2301's:

```
── help-prose cross-references (every 'medaka <verb> --flag' phrase) ──
CITED IN             CITED AS               VERDICT        evidence
build                --release              NOT-PARSED     error: medaka build takes exactly one input file
```

> ⚠️ **The bound on this column, stated rather than hidden** (E5's pre-licensed second
> discharge form applies to S-4's gate, which inherits it): the probe answers *"is this flag
> rejected as unknown"*, not *"is this flag honoured"*. A flag that is accepted-but-ignored
> reads as PARSED here, because from outside the process it is. That residue is closed by a
> source-side derivation in S-4, not here. Today exactly one such flag exists and it is
> **honest** — `gate run --jobs` is documented as `ACCEPTED BUT IGNORED — this runner is
> sequential` in its own help (`compiler/tools/gate_cmd.mdk`) and echoes the requested
> value back in its summary line. That is documented dead surface, which E6 permits.

### 5f. Dead / silent surface

| Site | Behaviour | Disposition |
|---|---|---|
| `notYet` (`medaka_cli.mdk`) | `medaka: subcommand 'X' not yet in native CLI` | ✅ **DRAINED by S-help-truthfulness** — renamed `unknownSubcommand`; now `medaka: unknown subcommand \`X\`; run \`medaka help\` for the list of subcommands`, rc 1. Derivation of reach: `dispatch` matches every verb by literal, so this arm receives exactly the NON-verbs — for every input it can get, "not yet" was false. |
| `snapshot --root`, `snapshot --worker` | parsed, absent from `snapshotHelpText` entirely | ✅ **DRAINED by S-help-truthfulness** — both now documented; `--worker` is marked INTERNAL (the supervisor re-spawns this binary with it) rather than presented as user-facing. Now GATED, property C of `test/diff_compiler_cli_help_conformance.sh`. |
| top-level `usage` vs `checkHelpText` | usage advertised `medaka check [--json]`; the verb also parses `--types` and `--allow-internal` | ✅ **DRAINED by S-help-truthfulness** — usage now reads `medaka check [--json] [--types] [--allow-internal] <file.mdk>`. The `run` line had the same shape (it advertised ONLY the no-op `--release`) and was fixed with it. **NOT gated**: under-documentation in the top-level block is invisible to properties A/B/C — see §5g. |
| top-level `usage` vs `docHelpText` | usage said `medaka doc [file.mdk]` (optional); help says `medaka doc <file.mdk>`; the binary **requires** it | ✅ **DRAINED by S-help-truthfulness** — usage now reads `medaka doc <file.mdk>`, and `runDocTargets`'s own empty-argv usage line (which said `[file.mdk]` too, contradicting its sibling arm) with it. **NOT gated**: positional arity is not a flag, so no property sees it — §5g. |
| `doc <a> <b>` | second and later positionals silently ignored, exit 0 | ✅ **DRAINED by S-unknown-flag-floor** — `medaka doc a.mdk b.mdk` now answers `usage: medaka doc <file.mdk> (doc takes exactly one file)`, rc 1. |
| `lint --only=nosuchrule` / `--disable=nosuchrule` | unknown rule name silently accepted, exit 0 | ✅ **DRAINED by S-unknown-flag-floor** — both now answer `medaka lint: unknown rule <name> (known: …)`, rc 1. |
| `fmt --write --stdout` | mutually exclusive modes both accepted; `--stdout` wins, no write, exit 0 | ✅ **DRAINED by S-unknown-flag-floor** — now `medaka fmt: --stdout --write are mutually exclusive; pass one`, rc 1 (`snapshot`'s own mode-conflict rejection was already the right model, now mirrored here). |
| `fmt --write` / `-w`, `codemod --write`, `lint --fix` on a byte-pinned file | the guard is `compiler/support/pinned_paths.mdk`. Every `test/pinned_paths.txt` from the file's directory up to `/` is consulted, each list's entries relative to its own directory, and a file listed by any of them that the write would change is refused: the message names the file and `test/pinned_paths.sh` on stderr, nothing is written, the file counts as failed (rc 1), and the remaining files are still processed. A file needing no change is not refused (for `codemod`, a rewrite byte-identical to the source counts as no change), and a tree with no list behaves as before. Three outcomes fail closed, each refusing the write: a list that cannot be read, a `test/` directory the guard cannot look into, and a target that `canonicalizePath` cannot resolve. A rewrite replaces the file: the text goes to a new file beside it, at the file's permission bits, which is renamed over it, following a symbolic link to the file it names (`compiler/support/replace_file.mdk`). So another hard link to a pinned file may be rewritten, gets a file of its own, and leaves the pinned file as it was. Paths are compared, not files: a bind mount of a listed file is not covered, because `statFile` reports no inode or device. MCP `medaka_fmt` (`file`) and LSP `textDocument/formatting` consult the same guard and answer an error instead of edits. A multi-file `fmt --write` run that refused or failed a file reports `formatted N file(s); M not rewritten (see above)` instead of `already formatted` | ✅ conforming |
| the output file of `build` (`-o`, `--emit-rt-obj`, `--emit-prelude-obj`, native and wasm) | made whole in the build's scratch directory and renamed over the name, so a build that fails or is killed leaves the file of an earlier build, and a link is replaced rather than followed. Refused before anything is built: an empty name, a directory, a missing parent directory, the build's own source, an existing `.mdk` file, and a `--keep-ir` whose IR would replace the source. A pipe or a device is written to | ✅ conforming (`outputPathFault`, `compiler/driver/build_cmd.mdk`) |
| `doc --out`, `lint --write-baseline=`, `snapshot --new` / `--bless`, `gate run --report`, `new` | a file is replaced whole or left as it was. `doc` replaces a page that is a link and leaves the file it names; it writes no page when one cannot be written. `--write-baseline` refuses an existing file that is no baseline, `--bless` one that is no snapshot, and `--new` counts a snapshot it cannot read as an error. `new` takes back what it made when a file of the project cannot be written | ✅ conforming |
| `codemod --write --stdout` | refused, rc 1: they are two answers to one question | ✅ conforming |
| `gate run --jobs <n>` | accepted, ignored, **documented as such** | ✅ conforming dead surface (E6) |

### 5f-lint. `medaka lint` registry-view and activation flags

Declared by `lintArgSpec` (`medaka_cli.mdk`); text in `lintHelpText` (`compiler/tools/lint_cmd.mdk`).
The rule lists these print come from the registry (`compiler/tools/lint_registry.mdk`), never a hand copy.

| Flag | Behaviour | Disposition |
|---|---|---|
| `--list-rules` | prints every rule with its metadata (scope, ratchet, tier, category); `--json` is the machine form | conforming |
| `--explain <rule>` | prints one rule's summary and documentation; an unknown name is rejected, rc 1 | conforming |
| `--scope=universal\|internal` | with `--list-rules`: keeps one scope; any other value is rejected, rc 1 | conforming |
| `--ratchet=gated\|baselined` | with `--list-rules`: keeps one ratchet; any other value is rejected, rc 1 | conforming |
| `--tier=file\|cross` | with `--list-rules`: keeps one rule tier; any other value is rejected, rc 1 | conforming |
| `--fix` pass limit | a run that still has fixes after 32 passes writes what it fixed (unless the file is byte-pinned, which refuses the write and prints no `run again` line), prints `<file>: stopped after 32 passes; run again` to stderr and exits 1 (C3: everything but clean); a second run continues | conforming |
| `--fix` on a byte-pinned file | refused as `fmt --write` and `codemod --write` are; see the byte-pinned row in 5f, which governs all three | conforming |
| `--unsafe-fixes` | with `--fix`: also applies fixes that may change behavior or stop the program from compiling: those whose rule ceiling is `Unsafe`, and those that drop what decided a type in a declaration without a signature; `Suggest` fixes are never applied (a rule with `SuggestOnly`, or a fix whose edit overlaps a comment); without `--fix` it is rejected, rc 1 | conforming |
| `--json` | emits the `{"files":[...]}` envelope; a finding whose rule attaches a fix carries `fix: {applicability, edits: [{range, replacement}]}`, with the range zero-based as the diagnostic range is, and the field is absent when there is none; `--fix` is ignored, so no file is written. `applicability` is the value `--fix` acts on: a comment-overlapping edit, which `--fix` withholds, is reported `suggest` | conforming |
| `--markdown` | with `--list-rules`: renders the page committed as `docs/ops/LINT-RULES.md` | conforming |
| (side effect, no flag) | a run whose surviving rules read the declaration index writes per-file row shards, best-effort and silently: the stdlib's under `${XDG_CACHE_HOME:-$HOME/.cache}/medaka/lint-index/` (a relative `XDG_CACHE_HOME` or `HOME` is invalid per the XDG specification and is ignored, falling back and then to no cache), a project's under `<project root>/.medaka/lint-index/` of the project of each linted file (the nearest `medaka.toml`, else the file's own directory) when a surviving rule, per-file or project, needs project rows (the directory name is the one constant `indexCacheDir` in `compiler/tools/lint_index.mdk`). When `MEDAKA_LINT_CACHE_DIR` is an absolute path, a project's row shards and its `--cache` answer cache go under `$MEDAKA_LINT_CACHE_DIR/<hash of the project root>/` (`lint-index/`, `lint-cache/`) instead of `<project root>/.medaka/`; a relative or empty value is ignored. A shard is named by the file's name and a 64-bit hash of its path only, so the cache holds one shard per distinct path and a changed stamp or content rewrites it in place; it is keyed inside by format version, build stamp, path and content hash (the 64-bit `hashStringHex` digest of the source), so a stale or corrupt shard is a miss. Each write is staged in a per-process directory and renamed into place; a write that fails changes neither output nor exit code | conforming |
| `--internal` | runs the internal-scope rules on every target; without it they run only for a file held by a `medaka-lint.toml` with `internal = true`, or under a manifest whose `[lint]` section says `internal = true`, both found from the target's own directory, never the working directory's (CLI and `medaka_check` with `lint` over MCP alike) | conforming |
| (settings file, no flag) `medaka-lint.toml` | the nearest one at or above a target holds it, unless its `outside` list names the target's path. Keys: `internal` (a boolean), `baseline` and `exempt` (the files `--baseline` and `--exempt` take), `outside` (a list of paths), with every path relative to the settings file. A finding of a `gated` rule in a file held with a baseline is an error, and a row for such a rule covers nothing; a `baselined` rule's count may not pass its row. A cross-file finding stays a warning on a plain run. `--baseline` and `--exempt` replace the keys of the same names; an unknown key, a value of another shape or a table that cannot be read is an error, rc 1. A tree with no such file is linted by the flags and `[lint]` alone. Reader: `compiler/tools/lint_settings.mdk` | conforming |
| `--changed` | lints the `.mdk` files under the working directory that differ from a commit or are untracked, and reports only the findings the change added; `--since <rev>` names the commit, HEAD when not given, as for `check`. A finding the commit's text of the file has too, by rule, line text and message, is not reported, and cross-file rules are compared over the whole tree the change is in. The last lines count the findings and name the changed files that a settings file leaves outside, which are not linted. rc 1 when an added finding is an error or a changed file does not parse; a change with no `.mdk` file is rc 0. `--changed` with a file, `--fix`, `--json` or `--write-baseline`, and `--since` alone, are rejected, rc 1 | conforming |
| `--only=` / `--deny=` naming an internal rule | where internal rules are not active for a target the rule would match nothing and the run would read as clean, so it is rejected, rc 1, naming the rule and telling to pass `--internal`, or set `internal = true` in a `medaka-lint.toml` or under `[lint]` | conforming |
| `--list-rules` / `--explain` with a target, `--fix`, `--unsafe-fixes`, `--cache`, `--internal`, `--disable`, `--only`, `--deny`, `--baseline`, `--write-baseline`, `--exempt`, `--changed` or `--since` (and `--explain` with `--json` or a list filter, `--markdown` with a filter or `--json`) | the view prints the registry and reads nothing else, so the flag would be accepted and ignored; rejected, rc 1 | conforming |
| `--explain ''` | an empty rule name is rejected, rc 1, rather than matched to the nearest rule | conforming |

### 5g. What is now GATED, and what still is not

`test/diff_compiler_cli_help_conformance.sh` (S-help-truthfulness, #2354) is the enforcing
gate for the help/parse-arm columns above. It shares ONE derivation with this doc's census —
`test/cli_conformance_lib.sh`, sourced by both — so the map and the gate cannot give two
answers to the same question. It asserts three properties, all derived from the binary:

| | Property | Catches | Derived from |
|---|---|---|---|
| **A** | advertised ⊆ parsed | a help text promising a flag the arms lack | running the verb with each flag its own `--help` names |
| **B** | cross-references resolve | a help text citing ANOTHER verb's missing flag (X7) | running each `medaka <verb> --flag` phrase found in ANY help text against the verb it names |
| **C** | parsed ⊆ advertised | an arm no help text mentions (`snapshot --root`/`--worker`) | each verb's own `(known: …)` roster, printed by `assertCliFlags` |

**Coverage is REPORTED on every run, per verb, including what is uncovered** — a gate that
silently checks nine verbs of sixteen while reading as complete is worse than the drift.

**What NO property sees**, stated so nobody reads the green as broader than it is:

* **C covers only the verbs whose rejection carries a real `(known: …)` roster.**
  ✅ **Narrowed by S-5**: `doc`, `lsp`, `new` and `repl` all route their unknown-flag rejection
  through `unknownFlagMessage`, which renders `(known: none)` for a genuinely flagless spec —
  that IS a roster (an empty one), so `cli_known_flags_of` now distinguishes it (via
  `cli_had_roster`) from a verb with no roster at all, and these four are listed `(roster
  present, zero flags)` and counted as covered, not `NO ROSTER (uncovered)`. `mcp` joined
  them with an empty `mcpArgSpec` of its own.

  **`codemod` is the one documented exemption.** Its flag vocabulary is a runtime table, not
  an `ArgSpec`: each registered codemod's own `mk` (`compiler/tools/codemod.mdk`) decides
  which `--flag value` pairs it accepts, so there is no static set for a `(known: …)` roster
  to name, and its rejection keeps its own "unknown codemod 'X'" wording. The exemption is
  the `CLI_ROSTER_EXEMPT` list in `test/cli_conformance_lib.sh`, and the gate reports it as
  `C EXEMPT`. Any other verb that prints no roster now FAILS property C instead of being
  listed as uncovered.
* **Positional arity is not a flag.** `medaka doc [file.mdk]` vs `<file.mdk>` — the §5f row
  above — is a claim about a POSITIONAL, and no property can reach it.
* **Under-documentation in the top-level `usage` block is not a lie**, only an omission, and
  the block is deliberately abbreviated. Property B checks that what usage DOES cite resolves;
  nothing checks that it cites everything.
* **Prose semantics.** `run --help`'s `--json` paragraph describes WHEN an envelope appears.
  §2798 drained the resolve/type half of what used to be a blanket "any compile-time failure"
  KNOWN GAP; the help text now names only the residual (a usage error or a load/parse failure)
  as still prose-only, plus two silences — a clean run emits no envelope at all
  (`flushRunEnvelope`'s `([], []) => ()`), and the warnings of a library the program imports
  are left to `check --json` (`projectWarnings`, `compiler/driver/diag_report.mdk`). Whether any of those claims holds is a
  flag-existence question A/B/C are still blind to.
* **A and B ask "is this flag rejected as unknown", not "is it honoured."** An
  accepted-but-ignored flag reads as parsed — which is why `gate run --jobs`, conforming dead
  surface under E6, is correctly not flagged.
* A help text can also evade B by citing a flag WITHOUT the `medaka ` prefix. `runHelpText`'s
  replacement sentence does exactly that ("There is no `build --release`") — correctly, since
  the claim is a negative, but the loophole is real for a positive one.
* **Single-dash flags are graded in neither direction.** `cli_help_flags_of` and
  `cli_known_flags_of` both pattern-match `--`-prefixed tokens only, so a single-dash flag
  like `fmt`'s `-w` or `build`'s `-o` — both real, both documented — is invisible to
  properties A and C alike. No false pass is known to exist from this today, but it is a
  genuine gap, found by the end-of-sprint review and not by any slice; still OPEN after S-5
  (this slice widened the REJECTION floor for undeclared single-dash tokens, not the census's
  grading of *declared* ones) — a residual filing candidate.

  ✅ **The AS-FILENAME half is DRAINED by S-5**, though: an undeclared single-dash token
  (`-foo`, not a declared short flag) used to fall through as a positional on `check`, `doc`,
  `build`, `manifest`, `check-policy`, `test`, `lint` and `snapshot` — §2's C2 scope was
  `--`-shaped only, so this reproduced the same AS-FILENAME defect via `-foo` instead of
  `--foo`. `stdlib/args.mdk` now carries a per-verb opt-in (`ArgSpec.strictDash` /
  `withStrictDash`, ArgSpec value, opt-in not tree-wide): those eight specs now C2-reject an
  undeclared `-foo` exactly like `--foo`, e.g. `medaka check -foo` → `medaka check:
  unrecognized flag '-foo' (known: --json, --types, --allow-internal)`, rc 1. `fmt` and `run`
  already rejected single-dash unknowns their own way (unaffected); `new`'s leading-dash check
  already covered it too (§5a). `codemod`'s per-codemod vocabulary is unchanged (out of scope).
  `gate`'s six migrated subcommand arms (`list`, `run`, `verify`, `explain`, `reach`, `budget`)
  were an S-3 regression this fixed left open — S-5 did not touch `gate_cmd.mdk` — and are now
  DRAINED too (F1, review finding, #2355): the same `withStrictDash` opt-in restores the
  base-behaviour floor there, e.g. `medaka gate reach -paths-from x --json` →
  `unrecognized flag '-paths-from' (known: --registry, --root, --paths-from, --json; use
  \`--\` before a path starting with '-')`, rc 1. `gate ci`/`gate balance` remain unmigrated
  onto `args.mdk` entirely (residual issue #1, filed separately) and so stay out of scope here.

---

## 6. #2301's exemplars, re-derived

Every claim in #2301's body and in the sprint contract's §1 table, re-run on a binary built
from `cfa6aee8a` with `MEDAKA_STRICT=1`. Verdicts: **CONFIRMED** (reproduces as stated) ·
**STALE** (was true, no longer is) · **CORRECTED** (true in substance, wrong in a detail that
would have misdirected a fix).

| # | Claim | Verdict | Deciding command and its actual output |
|---|---|---|---|
| **X1** | `medaka fmt --foo ok.mdk` → `medaka fmt: unknown flag: --foo`, exit 2 | **CONFIRMED** | `medaka fmt --zzz-not-a-flag ok.mdk` → stderr `medaka fmt: unknown flag: --zzz-not-a-flag`, rc 2 |
| **X2** | `medaka test --foo ok.mdk` → `unrecognized flag … (known: …)`, exit 1 | **CONFIRMED** | `medaka test --zzz-not-a-flag ok.mdk` → stderr `medaka test: unrecognized flag '--zzz-not-a-flag' (known: --native, --json, --engines, --filter, --seed, --cases)`, rc 1 |
| **X3** | `medaka check --foo` → tries to open a file named `--foo`, exit 1 | **CONFIRMED — and the exemplar is load-bearingly exact** | `medaka check --foo` → stderr `No such file or directory`, rc 1. ⚠️ **`medaka check --foo ok.mdk` does NOT show it**: two positionals hit the arity arm and print `usage: medaka check […] <file.mdk>`, rc 1. The AS-FILENAME cell needs the *single*-positional form. A fixture written with the two-token form would pass on the broken binary. |
| **X4** | `medaka doc --foo ok.mdk` → `No such file or directory`, exit 1 | **CONFIRMED** | `medaka doc --zzz-not-a-flag ok.mdk` → stderr `No such file or directory`, rc 1 (`doc` reads only the first positional, so the flag *is* the target here) |
| **X5** | `medaka lint --foo ok.mdk` → nothing at all, exit 0 | **CONFIRMED — the worst cell** | `medaka lint --zzz-not-a-flag ok.mdk` → no stdout, no stderr, rc 0 |
| **X6** | `check`/`doc` share `dropFlags` (`:833-839`), last arm passes unknown tokens through as positionals | **CONFIRMED** | `grep -n dropFlags compiler/driver/medaka_cli.mdk` → definition `:833-839`, consumers `check :459`, `run :2041`, `doc :2668`. ⚠️ **`run` is a consumer but is NOT vulnerable**: `runRunCmd` re-checks the first positional for a leading `-` (`:2054`, the #219 fix) and rejects it — which is why `run` is REJECT-NAMED and `check`/`doc` are AS-FILENAME. |
| **X7** | `runHelpText` documents `--release` as "kept for symmetry with `medaka build --release`"; `build` has no such arm, so `medaka build --release ok.mdk -o out` dies with `takes exactly one input file`, exit 1 | **CONFIRMED — now FIXED and GATED (S-help-truthfulness)** | `medaka build --release ok.mdk -o /tmp/outbin` → stderr `error: medaka build takes exactly one input file`, rc 1. Found *mechanically* by the census's cross-reference column, not by reading. **Drained by fixing the SENTENCE, not by adding a `build --release` arm** (a native build is always optimized — there is no mode to select); `--release` on `run` is unchanged and still accepted. That column is now an assertion, property B of `test/diff_compiler_cli_help_conformance.sh`. |
| **X8** | The top-level `usage` (`:377`) advertises `medaka run [--release]` too | **CORRECTED — not a defect** | `medaka run --release ok.mdk` → stdout `1`, rc 0. `run` really does accept `--release` (`dropFlags` strips it). The false claim is the *cross-reference* to `build --release` in `runHelpText`, not the top-level usage line. A fix that deleted `[--release]` from `:377` would remove a true statement and leave the false one. |
| **X9** | The `--json` stdout-purity defect (adversarial pass, 2026-08-30) | **STALE on `check` — LIVE on `run`** | `MEDAKA_PERF=1 medaka check --json ok.mdk` → stdout exactly `{"files":[{"file":"ok.mdk","diagnostics":[]}]}`, **stderr only the `[perf]` rows** (`check` and `total`), rc 0 — no defect, confirming the contract's negative result: the envelope on stdout is never touched by the perf writer. But `run --json` answers on **stderr**, and there the `[perf]` writer and the staleness warning both land in front of the envelope — see §4(a) for the two pasted transcripts. |
| **X10** | "no `.mdk` files found" is three different contracts (`test` 0/stdout, `lint` silent/0, `fmt` msg/2) | **CONFIRMED** | see §5b — reproduced exactly, all three |
| **X11** | `notYet` (`:399-401`) tells the user a subcommand is "not yet in native CLI" | **CONFIRMED — now FIXED (S-help-truthfulness)** | `medaka bogusverb` → stderr `medaka: subcommand 'bogusverb' not yet in native CLI`, rc 1. Reachable for **any** unmatched token, including a `--`-shaped one: `medaka --zz` → the same message, which is also why `--zz` never reaches a flag check. |
| **X12** | #2301's headline: "`medaka test` exposes **two flags total**" | **STALE** | `medaka test --zzz-not-a-flag ok.mdk` names six: `--native, --json, --engines, --filter, --seed, --cases`. `test-vehicle-floor` landed the other four and closed #2316. `medaka test` is now the **most** conformant verb in the tree. |
| **X13** | `lint` guards only value-taking flags and uses `--flag=v`; `test` uses `--flag v`; the two syntaxes coexist | **CONFIRMED at the time, now STALE — DRAINED by C1 (S-unknown-flag-floor)** | Original repro: `medaka lint --deny=rule-unused-import ok.mdk` → rc 0; `medaka lint --deny rule-unused-import ok.mdk` → rc 1 with the "not supported … rejected instead" message; `medaka test --filter zzz ok.mdk` → rc 0; `medaka test --filter=zzz ok.mdk` → rc 1 `unrecognized flag`. **Current binary**: both spellings now succeed on both verbs — `medaka lint --deny rule-not-eq ok.mdk` → rc 0, and `medaka test --filter=zzz ok.mdk` → rc 0 (`running doctests …`). C1 applied to `test` itself closed the second half; §5a's `test` row and §3's `test` row describe only the (still-accurate) unknown-flag/empty-target-set dimensions, not this one. |
| **X14** | Six verbs reject unknown flags, at three wordings | **CORRECTED — five wordings, and one more verb** | `mcp` also rejects (`unknown argument 'X' (mcp takes no arguments; …)`), and `codemod`/`gate` reject via a *sub-name* arm (`unknown codemod 'X'`, `unknown subcommand 'X'`). A `grep` for `unknown flag\|unknown option` — the derivation behind the "three wordings" claim — cannot see any of those three. S-2's unification target set is therefore larger than the contract's §4 row implies; the census's disposition column (§5a) is the complete list. |

---

## 7. Recorded dispositions — do not relitigate

**#1822 (`medaka lint` exits 0 on findings unless `--deny` is given) — NOT a drift, and NOT
touched by this sprint.** It is deliberate policy. Making `lint` exit nonzero on findings by
default would redden the pre-commit hook and `make preflight` tree-wide on a tree that is not
lint-clean (`[H-FMT]`; run `make fmt-clean-census` for the current set). The cell and its
rationale are recorded here; changing it is a ratchet decision for the 0.1.0 epic's open
lint-baseline question, not a CLI-conformance slice.

⚠️ Note the distinction C2 preserves: #1822 is about **findings**. `medaka lint --zzz-not-a-flag`
exiting 0 is about an **unrecognized flag**, which is a usage error and is squarely in scope
(§2, §3). Fixing the second does not touch the first.

**#2291 (`bench` is dead syntax) — NOT a CLI issue.** `grep -n bench
compiler/driver/medaka_cli.mdk` is empty: `bench` is a dead *declaration keyword*
(parser/typecheck/fmt/LSP surface), not a verb. Wrong subsystem, wrong gates. It stays open on
its own leg.

**A bare `--` is an unrecognized flag, not an end-of-flags separator (#2371).** Every verb
that validates flags rejects `--` in a flag position with the same named message as any other
unknown flag (`unrecognized flag '--' (known: …)`), so `medaka check -- -weird.mdk` is a usage
error. Two places differ on purpose: under `medaka run <file>`, `--` after the file is passed
through to the program as an ordinary argument (§2), and `medaka gate reach` treats it as a
separator. A dash-leading filename is passed with a path prefix (`./-weird.mdk`). Revisit only
if a real caller needs `--` as a separator.

**Splitting `medaka_cli.mdk` (line count: `make arch-census`) — out of scope.** The
de-grab-bag issue #2282 closed 2026-10-03; placement debt here is owned by the
architecture epic #4206 (laws A8 and A10). This document makes it more tempting, not
less; note findings there rather than acting on them.

---

## 8. Where each cell goes

| Slice | Owns |
|---|---|
| **S-2** `S-unknown-flag-floor` | §2 in full (one shared rejection helper, `test`'s wording, exit 1), plus C1's silent misreads (§1) and the silent-drop rows in §5f (`doc` extra positionals, `lint` unknown rule names, `fmt` mode conflict) |
| **S-3** `S-exit-and-stream-floor` | §3 in full (2→1, one `(stderr, 1)` for the empty target set) and §4 in full (`run --json` channel purity by ROUTING not suppressing; `check-policy` and `codemod` stdout/stderr) |
| **S-4** `S-help-truthfulness` | §5e and §5f's documentation rows (`notYet`, `snapshot --root`/`--worker`, the `check` and `doc` usage/help disagreements, the `build --release` cross-reference), plus the mechanical agreement gate. Import this document's census rather than re-deriving the flag rosters — that is the single-implementation obligation the contract names. |
| **S-5** `S-cli-residual-filings` | anything above still marked ❌ after S-2..S-4, filed **per class** (one issue per conformance row, naming every offending verb), ranked by first-hour reachability |
| **F1** `fix-gate-strictdash` | §5's single-dash-flags paragraph, `gate`'s six migrated subcommands (`list`, `run`, `verify`, `explain`, `reach`, `budget`) — the S-3 migration onto `args.mdk` silently dropped their single-dash rejection floor; `withStrictDash` restores it, matching S-5's fix for the eight `medaka_cli.mdk` verbs |

---

## 9. See also

* `test/cli_conformance_census.sh` — the derivation, and the bounds of what it can decide
* `compiler/driver/medaka_cli.mdk` — all verb dispatch (`runCli`, `dispatchSub`, `usage`)
* `compiler/driver/cli_args.mdk` — `requireArgs`, the flag floor every verb shares
* `compiler/tools/*_verb.mdk` — each verb's `ArgSpec`, modes and exit codes
* `compiler/tools/gate_cmd.mdk` — `gate`'s subcommands and help
* `compiler/driver/build_cmd.mdk` — the build that `compiler/tools/build_verb.mdk` asks for
* `compiler/ERROR-QUALITY.md` — the rubric for the *content* of a diagnostic (this file governs
  only the CLI's **argument-handling** messages; a type error's wording is #2302's)
