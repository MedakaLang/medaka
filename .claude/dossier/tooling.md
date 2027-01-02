## [H-FMT] fmt bare-mode silence + tree cleanliness + float literal history

Bare `medaka fmt <file>` (no flag) behaves like `--check` — reports files that aren't
formatted, exit 1 if any; it never writes.

#1348 — the bare `medaka fmt <file>` form used to default to writing, silently, with no
output. Fixed so `--write` is the only mutating mode and always says what it did
(`formatted <path>` for each file, then a count; or `already formatted`). `medaka fmt --help` (and `--help`/`-h` on any
subcommand) prints that subcommand's flags.

Tree-cleanliness verified 2026-07-14: `sqlite/lib/varint.mdk` and `stdlib/byte_parser.mdk` both
fail `fmt --check`. AGENTS.md used to claim "the whole tree is clean" — it isn't.

#1794 (2026-08-22): that hand-typed two-file list rotted, in both directions at once —
`gzip/lib/inflate.mdk` landed on `main` unformatted with no entry anywhere (fixed by
reformatting it in the same PR that added this paragraph, plain `fmt --write` — no deliberate
reason it was left unformatted, unlike a possible varint.mdk/byteparser.mdk rationale that
turned out not to apply either), and separately, by the time anyone re-checked, varint.mdk and
byteparser.mdk had themselves *already* been reformatted clean, so the "known exceptions" were
stale in the other direction too. There was never a documented root cause tying those two files
together (no dossier entry beyond "verified not clean on this date") — so there was nothing to
match `inflate.mdk` against. The fix: stop hand-typing the list. `make fmt-clean-census`
(`test/fmt_clean_census.sh`) derives it fresh from `git ls-files` + `medaka fmt --check`,
excluding `test/` the same way the pre-commit hook does. On-demand only, not a CI gate — see the
script's own header for why (blast-radius caution, same spirit as #1654).

`fmt --write` on a file holding a float literal ≥ 1e15 (#51, CLOSED 2026-07-15; re-probed
2026-07-16 per #361): it still writes `9e+15`, but the lexer now reads that back correctly
(`main = println 9000000000000000.0` → `fmt --write` → `main = println 9e+15` →
`check`/`run` both round-trip to the same `9e+15`, verified on the current binary at the time).
No longer a destructive operation.

## [H-LINT] why the hook also runs a whole-project scan

The tree is at 0 findings and the hook is a MAX RATCHET: all ~20 rules gated, so any NEW
finding of any rule fails the commit. The cross-file rule `rule-duplicate-body` can't be
checked per-staged-file (it needs the whole project graph to detect a duplicate), so the hook
additionally runs one whole-project scan, `medaka lint compiler stdlib sqlite`, on top of the
per-file checks.

What a file is held to is `medaka-lint.toml` at the repository root, which every `medaka lint`
reads, so a plain `medaka lint <file>` gives the hook's verdict on the file and a rule added to
`compiler/tools/lint_registry.mdk` is enforced with no hook edit. The hook runs ONE
`medaka lint --cache` process per commit over the staged files plus the project roots (the roots
replay from the cache), with `--deny` for the cross-file rules. `medaka lint --changed` reports
what a change adds, cross-file findings included. Internal-scope rules
(this repository's conventions; `--list-rules --scope=internal`) run only under `--internal`,
a `medaka-lint.toml` or a manifest whose `[lint]` section says `internal = true`, in the CLI and in `medaka_check` with `lint`
over MCP alike. Adding a rule: `.claude/skills/add-lint-rule/SKILL.md`.

## [H-SNAPSHOT] what the snapshot check actually covers

Gates on `test/diff_compiler_snapshot_frontend_test.mdk` over ANY staged `.mdk` — `test/` fixtures
included, since they're in the corpus too — plus `test/snapshots/*.md` itself. The reason it
must cover fixtures and the `.md` goldens both: a compiler-source change, or even a pure
`medaka fmt` reflow with no semantic change, can move a snapshot. A stale snapshot fails the
commit rather than reading as unrelated tooling breakage.

## [H-SNAPSHOT-NEW] --new is suite-wide, not --bless's sibling

Measured 2026-08-14 creating `test/snapshots/compiler/route_key.md`: running `--new` produced
1 new, 0 blessed, 201 skipped, honestly reporting "0 compared, 201 skipped: NOTHING COMPARED
(this is not a pass)". The subsequent plain check read 202/202 — that re-check is what makes it
a pass. The lesson: `--new` never overwrites existing goldens, but by itself it proves nothing
about the rest of the corpus.

## [H-SNAPSHOT-UNSTAGED] unstaged snapshot diff invisibility, fixed by #1179

Before #1179, a `--bless` an agent forgot to `git add` was invisible to the pre-commit snapshot
check — it "passed" because the disk looked current, while the commit about to be made still
carried the OLD golden. This was a SILENT version of the exact "bless in the same commit" hazard
the check exists to prevent. Fixed: an unstaged snapshot diff now fails check 4 outright,
unconditionally, before the suite runs.

## [H-REGISTER-UNSTAGED] the lint count ratchet reads the disk, not the index

Check 2 lints each staged file as it sits on disk, and the comment-register counts are lint
rules (`rule-comment-*`, #4504), so a partially staged file is judged on its unstaged edits: a
clean staged blob can be rejected, and a violating staged blob can pass. The mitigation is
procedural: `git add` every edit before committing. The CI twin,
`test/diff_compiler_lint_baseline.sh`, runs the same ratchet over a clean checkout of the
commit, so a locally wrong verdict cannot reach main (#3039). Check 6 (shout diff) is not
affected: it lints the staged blob read from the index.

## [H-DEFER] why the defer flag is sound despite skipping check 4

"Bless in the same commit" and "goldens are re-cut in their own terminal commit" are only in
tension for a source-only commit whose golden isn't blessed yet — that legitimately fails check
4, since the golden for the staged source is by construction not staged. That's correct: the
property check 4 protects (`main` never observes a moved source with a stale golden) is a
per-push, not per-commit, property — the merge queue tests the PR's merged result, not each
intermediate commit — so a source commit followed by a separate terminal golden-recut commit
within the same PR already satisfies it. That's the reasoning `PRECOMMIT_SNAPSHOT_DEFER=1`
relies on: it only needs to buy one commit room, not weaken the real guarantee.

## [H-DEFER-VS-GUARD] PR #1638 — DEFER doesn't reach the unstaged guard

Measured 2026-08-14 on PR #1638, where the intended commit order was source → pin (a `.mdk`) →
goldens. `PRECOMMIT_SNAPSHOT_DEFER=1` opts a commit out of check 4's *suite*, but the
unstaged-snapshot guard ([H-SNAPSHOT-UNSTAGED]) is a separate mechanism it doesn't reach — so a
later `.mdk`-staging commit still tripped on the blessed-but-unstaged snapshot from the earlier
deferred commit. This is why "goldens in their own terminal commit" and any later `.mdk`-staging
commit are mutually exclusive under this hook, and why the remedy is to bless/stage goldens LAST.

## [H-EDIT-CHECK] why the check after an edit is a hook, and a cold one

Added 2026-12-24. A survey of other languages' agent tools found diagnostics after every edit to
be the one feature that does not depend on an agent choosing to call a tool, and 23 of 26 worktree
sessions on the development box had never connected to the MCP server at all. So the check is a
hook after a tool's use (PostToolUse) that runs `medaka check <file>` itself, and needs neither the server nor a
plugin install.

It is not served by the warm server because that buys nothing for one file: a check of a file
with its imports took 2.0 s, 3.3 s and 12 s in a warm server for a leaf, `types/tc_infer.mdk` and
`tools/mcp.mdk`, and 3.1 s, 4.5 s and 13.9 s as a new process under a load of 12. The server's
gain is in the checks of dependents, which a hook after every edit cannot afford (21-47 s).

Whether any of it is used is read from records, not from impressions: `scripts/agent_usage.py`
(`docs/ops/MCP.md`, "Whether agents use it"). Its first reading, of 2026-12-22 to 2026-12-25 on the
development box, before the supervisor was installed in most sessions: 27 session-days, none with a
call of the server's tools, 20 in which the server did not connect, and 1,789 `medaka check`
commands run in a shell. That is the number to compare a later reading with.

The settings run it in the background, to wake the model on exit (asyncRewake): the edit does not wait, and exit code 2 hands standard
error to the model as a reminder. A client that does not know the field runs the hook in the
foreground, where exit code 2 does the same. Its tests are a section of `test/pr_helper_test.sh`,
with a stub compiler.

## [SC-SCRIPT] why a throwaway script is a `.mdk` file

In the week to 2026-12-25 agents ran 8,879 Python heredocs and wrote 533 shell and 239
Python files to a scratchpad, against 104 `.mdk` files there, 19 of which were tools and
the rest probes of the compiler. A heredoc is a program nobody checks: the Bash classifier
reads its first words, and the harness prompts for it or lets it through by its prefix. A
`.mdk` script under `medaka run --policy` is checked before its first step against a file
that says what it may reach, and on Linux the kernel holds the run and the programs it
starts to that file (#4419, part of #4412).

`scripts/agent/read.toml` is the policy for the common shape, a script that reads and
reports: every file readable, `git` startable, nothing written and no network. It grants
`FileRead` whole because the files such a script reads are not known beforehand, and
leaves out `Net`, so what it reads goes to standard output and nowhere else. A script
that writes or calls `gh` runs under a copy with those lines added, which the harness
treats as any other command.

The allowlist of `.claude/settings.json` names the run under that policy, so it needs no
prompt (Val, 2026-12-25). What makes that safe is the kernel: the policy check covers the
script's own calls, and only Landlock holds `git` and what `git` starts. Measured with
`--no-confine`, `git init` under the same policy made a repository. So two `ask` rules
sit beside the allow rule, for `--no-confine` and `--allow-internal`, and a second
`--policy` is refused by `medaka run` itself. The rule is worth what it is worth on
Linux only.

What made this practical, measured on main at 82d2dbe90: `medaka run` of a file starts in
20 to 60 ms after its first run (Python: 12 ms), megabyte text jobs take two to four
times Python's time and stay under a second, and `process.run` takes a program name,
so a policy can say `Exec = ["git"]` (before that a script had to look the path up, and
its policy had to grant every program). `python3 scripts/agent_usage.py` prints the
scripts written by language and day; that table is how to tell whether the rule is
followed.

The rule was first a sentence here and a hook that added a note beside a Python file edit
(2026-12-25). A day on, Python was still what agents wrote: over the week to 2026-12-26
the hook's present pattern matches 14,414 of 92,947 Bash calls (15.5%) and 260 Writes, in
347 of 516 transcripts, and 79% of those scripts replace text in a file. So the hook
refuses them (Val, 2026-12-26: close to a prohibition, with a way through for what Medaka
cannot do). The way through is a line in the script, `python-because: <reason>`, modelled
on the `shell-because:` header of a shell gate; `scripts/agent_usage.py` prints the
reasons given, and each is a gap to close in Medaka or a reason to push back on.

Three facts about the hook that cost time to find:

- The first pattern, `python3 (-c|- <<|<<)`, missed `python3 -I - <<`: 4,345 of the week's
  Bash calls, a third of the inline Python. The pattern now takes flags, the wrappers
  (`timeout`, `systemd-run`), a program piped in, a heredoc to a scratch `.py`, and a
  scratch `.py` that is run.
- A match counts only where a command starts, and not in the body of a heredoc that is a
  page, a message or a file kept in the checkout. Without that a `grep` for the text, a
  commit message and a report quoting a command are refused.
- The file keeps the name `script-reminder.py`. A running session goes on calling the
  path it loaded; `python3` exits 2 on a file that is gone, and a PreToolUse hook that
  exits 2 refuses the call, so the rename refused every Bash and Write call of the session
  that made it. The way out was the Edit tool, which that hook does not match. A hook is
  never renamed or removed in the commit that stops naming it, and it ends 0 on any
  failure of its own.

## [D-JSON-HOLE] #1362 discovery narrative

Confirmed over a real JSON-RPC call to the `medaka mcp` `medaka_check` tool (`isError: false`)
on a multi-module project with an internal-extern restriction violation: exit 0, empty
diagnostics, where the human `check` arm correctly rejects at exit 1. Root cause:
`analyzeProject`'s `resolvePass` calls the unguarded `resolveModule` instead of the guarded
`resolveModulesErrorsG` variant. Scope was derived, not assumed: `env.internalGuard` has exactly
one read site, confirming this is specifically the internal-extern restriction and not the whole
diagnostic channel; a single-file target is unaffected (different code path); `run --json` does
not share the omission. This is silent wrongness in the very tool used to detect wrongness —
notable because it inverts the general advice ("prefer `--json`, key off `code`") in exactly the
one place that advice bites back.

## [D-RUN-VS-BUILD] why the pair is a genuine codegen/runtime test

`medaka run` and `medaka build` share the whole front end — both typecheck with the same
binary; they differ only in the execution engine (interpreter vs emitted native + runtime). So
comparing `run` against `build` is a genuine test of codegen and runtime behavior — it is how
several miscompiles were caught — but it is not two independent observations of anything at or
before typecheck.

## [D-CORE-IR-TYPED] the 2026-07-16 dict-routing investigation

An agent chasing a run-path dict bug on 2026-07-16 called
`compiler/entries/core_ir_typed_modules_dump_main.mdk` *"the single highest-value tool here — it
turned three days of plausible speculation into a 10-minute proof"*. It disproved a wrong root
cause that had been briefed to that agent — printing the actual `CDict`/`CMethod` route settled
in minutes what days of source-reading couldn't.

## [D-CORE-IR-TRAP] why the obvious-named tool is a trap

`core_ir_dump_main.mdk` is prelude-free and typecheck-free, so on a dict-routing bug it shows a
clean tree with no `$dict` param at all — and reads as confirmation there is no bug, when really
it just never reaches the typed/dict-passed lowering. The typed sibling's own header states this
explicitly; the problem was it wasn't reachable/discoverable from AGENTS.md before this trap was
written up.

## [D-KEEP-IR] the "prints it" wording bug and the dict-routing S0

AGENTS.md said `medaka build --keep-ir` "prints it" until 2026-07-17 — actually it only prints
the *path* (`kept IR: <path>`), never the IR text. This cost an agent a grep cycle looking for IR
that was never going to arrive on stdout.

Separately, an agent debugging a dict-routing S0 on 2026-07-16 called `--keep-ir` the single
highest-value tool in that investigation — it turned "I think the wrong impl is selected" into
`call @mdk_impl_S__List_a___s` visible on screen, which disproved the filed root cause outright.

## [D-EMITTER-CLI] the exit-0-empty-stdout history, fixed by #440

Until 2026-07-17, every error path of `./medaka_emitter` (wrong CLI usage, nonexistent input
file, or a real typecheck error — not just a wrong arity) exited **0** with **empty stdout**.
That handed a redirecting harness an empty artifact plus apparent success. Fixed (#440,
`compiler/entries/entry_support.mdk`'s `failWith`): every error path now exits 1 with a stderr
diagnostic.

## [D-BUILD-PIPE] the near-miss

Two reviewers in one session nearly reported *"build fails at exit 0"* as a defect after piping
build output through `tail` to keep it short — the compiler was exiting 1 correctly the whole
time; `tail`'s own exit code was what they were reading. Same trap the must-fail suite's own
header calls out for `run` (`test/diff_compiler_must_fail.sh`) — it applies to every verb, and
bites hardest on `build` because its interesting output is on stderr, which invites `2>&1 | tail`.

## [D-TWO-ARM] the exeDir mechanism and why it makes a two-worktree comparison sound

`exeDir = dirOf (executablePath ())`, `defaultMedakaRoot = exeDir`, `defaultMedakaEmitter =
joinPath exeDir "medaka_emitter"` (`compiler/driver/install_root.mdk`, the "exe-relative
install-layout defaults" block); every `<root>/stdlib/...` read goes through `envOr
"MEDAKA_ROOT" defaultMedakaRoot`. This is what makes a two-worktree comparison sound: a
base-arm binary invoked on files in a branch worktree still uses base's stdlib and base's
emitter, so the only variable is the compiler under test. Verify from the consequence, not the
source: copy `./medaka` alone into an empty directory and run it from inside a real checkout —
it reports `cannot read the stdlib prelude at "<that-empty-dir>/stdlib/runtime.mdk"`, naming
the binary's own directory, with cwd and the source file both elsewhere. The miss diagnostic
offers "run from the project root" as a remedy; measured, cwd being a directory that HAS
`stdlib/` did not rescue it — only `MEDAKA_ROOT` or an exe-adjacent `stdlib/` did.

## [D-TWO-ARM-STDLIB] PR #1640 — fourteen retracted findings

Measured 2026-08-15 on PR #1640: a reviewer reported 14 `base=1 → pr=0` stdlib divergences
running a base binary against a branch worktree's `stdlib/*.mdk` files, then **retracted all
14** after swapping which tree each binary pointed at reversed the direction entirely. The
variable was the file's location relative to the binary (the internal-extern guard trusts a
stdlib file only when it sits under the binary's own `MEDAKA_ROOT`), not the compiler under
test. Re-running with each binary against its own tree's `stdlib/` (tree prefix normalized
before diffing) produced 0 divergences across all 29 modules.

## [D-TWO-ARM-RUNTIME] the 2026-08-11 session

The complete exe-adjacent set is `medaka` + `medaka_emitter` + `stdlib/` + `runtime/`:
`runBuildNativeRoots` (`compiler/driver/build_cmd.mdk`) computes
`rtC = joinPath root "runtime/medaka_rt.c"` off that same `root`, and hands it to `clangLink`
as a clang input — so a binary with only `stdlib/` beside it checks and runs perfectly and then
dies at the link step. Derive the mechanism rather than trusting a paragraph:
`grep -n 'medaka_rt.c' compiler/driver/build_cmd.mdk` shows the `joinPath root` site and the
`clangLink cc rtC …` call.

Two reviewers in one 2026-08-11 session independently hit the missing `runtime/` symlink in an
alt-dir two-arm setup: `check` and `run` succeed and "prove" the alt-dir arm is fully wired up,
and the first `build` — usually exactly where a two-arm differential review gets interesting —
is where it breaks, failing at the clang link step with a `medaka_rt.c` not-found error.

## [D-GATE-OVERRIDE] #1431 and the "Four honour an override" miscount

AGENTS.md said "Four honour an override" until 2026-08-09, *while citing the very
`grep -rln 'MEDAKA="${MEDAKA:-' test/*.sh` command that returns more than twice that*. Nobody
had actually run it — the number came from a report, was repeated verbatim into issue #1431,
and reached AGENTS.md unverified. The correction: a claim that ships its own derivation command
is only honest if someone executed it; this one failed at the last inch. `test/preflight.sh`'s
own "Word-boundaries" comment models the discipline this trap is asking for. Also noted: this
harness mangles a `${…}` inside a quoted inline shell argument and returns zero matches for a
pattern that is really there — run the grep through a script file, not inline.

## `fmtSentinel`'s `\u{01}` escape

`compiler/eval/eval.mdk`'s `fmtSentinel` (the 0x01 marker a preformatted runtime diagnostic
must print verbatim) is written as `\u{01}`, not a raw 0x01 byte, because `medaka fmt`'s string
escaper used to pass control characters through untouched — the raw byte survived every
reformat. The same defect put a literal NUL in `printer.mdk`, which made that file BINARY to
grep (see `printer.mdk`'s `escStringLit` note). The escaper now emits `\0` and `\u{XX}`, so the
`\u{01}` form round-trips instead of being lowered back to a raw byte.

## Pre-commit hook bullets — full text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

`.githooks/pre-commit`: fmt+lint+baselined-lint+shout-diff always,
snapshot+lextok if staged,
over staged `.mdk` (`test/` fixtures excluded). Re-install: `cp .githooks/pre-commit
"$(git rev-parse --git-common-dir)/hooks/pre-commit"`.

- **[H-FMT] Format** — **Run `medaka fmt --write <changed.mdk>` and re-`git add` before
  committing any `.mdk` edit.** Bare `medaka fmt <file>` is READ-ONLY. ⚠️ **Tree is NOT
  fully fmt-clean** — the list of which files fail `medaka fmt --check` is DERIVED, not
  hand-typed (a hand-typed list here rotted twice over, #1794): `make fmt-clean-census`
  (`test/fmt_clean_census.sh`) reports the current set on demand. → dossier
- **[H-LINT] Lint** — **MAX RATCHET, all ~20 rules gated.** Also runs `medaka lint compiler
  stdlib sqlite`. **Run `medaka lint` on files you touch.** Disable inline: `-- lint-disable-
  next-line <rule>` (also `-line`, `-file`; omit rule = all). ⚠️ `--fix` bails on any decl with
  an interior comment. 🚨 Exit code alone does not reflect findings unless `--deny` is used
  (#1822) — read the output, not just `$?`.
- **[H-SNAPSHOT] Snapshot** — CHECK ONLY. **Run `make snapshot-check` first**; bless with `sh
  test/snapshot_bless.sh --bless <file.mdk>`, re-stage `test/snapshots/`.
  - **[H-SNAPSHOT-NEW]** New source file → `--new` (**SUITE-WIDE**, never overwrites). ⇒ run
    `--new`, `diff -rq` vs a before-copy to verify, **RE-RUN the plain check**. → dossier
  - **[H-SNAPSHOT-UNSTAGED]** ⚠️ Reads the **WORKING TREE**: `git add` any blessed snapshot
    before committing.
  - **[H-DEFER]** **`PRECOMMIT_SNAPSHOT_DEFER=1 git commit ...`** opts one source-only commit
    out of check 4 alone (fmt/lint/lextok stay live; `--no-verify` drops all four).
  - **[H-DEFER-VS-GUARD]** 🚨 Does NOT reach [H-SNAPSHOT-UNSTAGED]. **Bless and stage goldens
    LAST**, after every `.mdk`-staging commit is in — or stash across it. `--no-verify` and
    `core.hooksPath=/dev/null` are not substitutes. → dossier
- **[H-LEXTOK] Lextok** — OPPORTUNISTIC (needs `test/bin/lex_main` + a sibling
  `.lextok.golden`). Stale golden: `sh test/capture_goldens.sh --frozen lextok`,
  re-stage `.lextok.golden`.
- **[H-LINT-BASELINE] Baselined lint** — a per-file COUNT ratchet for a rule the tree isn't
  clean of yet (`rule-stdlib-reimpl`), scoped to `$LINT_ROOTS` (`compiler stdlib sqlite`).
  A count may only fall; regenerate via `sh test/diff_compiler_lint_baseline.sh --write`,
  never by hand. See `.githooks/pre-commit` check 2b.
- **[H-EMOJI-SHOUT] Shout diff** — rejects a commit that adds a shout comment line to a staged
  `.mdk`: the HEAD and staged blobs are linted with `rule-comment-emoji` (a 🚨/⚠️/🔒 sigil) and
  `rule-comment-shout` (3+ consecutive ALL-CAPS words), and a (rule, line text) pair found more
  often staged than at HEAD fails, so stripping the sigil off a shout is not a drain. Rewriting
  an existing sigil-bearing line makes a new pair: drop the sigil in the same edit or the
  check reds. A line moved unchanged within its file passes. A sigil outside a comment is not
  checked (#4504). See `.githooks/pre-commit` check 6 and `[T-COMMENT-REGISTER]`; CI twin
  `test/diff_compiler_comment_shout_diff_test.mdk`.
- **[H-COMMENT-REGISTER] Comment-register baseline** — the eight comment-register classes are
  the Baselined internal lint rules `rule-comment-*` (#4504), so their per-file counts are rows
  in `test/lint_baseline.toml` under [H-LINT-BASELINE]: a count may only fall, and a nonzero
  count with no row fails closed. Regenerate via `sh test/diff_compiler_lint_baseline.sh
  --write`, never by hand. Report: `make comment-census`.

Bypass: `git commit --no-verify`. Unbuilt `medaka`: the hook refuses (exit 1, #437); `MEDAKA=<path>` points it at a binary. `scripts/sprint-resync.sh` commits before it builds, so a fresh worktree fails there (MedakaLang/medaka#5600).

## [D-TWO-ARM-STDLIB] — full rule text

*Full `AGENTS.md` text as of 2026-10-03, moved here verbatim when AGENTS.md was slimmed; AGENTS.md keeps the rule and the command.*

🚨 **[D-TWO-ARM-STDLIB] Two-arm differential is UNSOUND when the target is a `stdlib/*` file**
— manufactures false FINDINGS, because a `medaka` binary resolves emitter + stdlib from
`exeDir` ([D-TWO-ARM]), never cwd. ⇒ **Give each arm its own tree or set `MEDAKA_ROOT` per
arm.** → dossier

Writing a diagnostic: `compiler/ERROR-QUALITY.md` + `compiler/DIAGNOSTIC-CODES-DESIGN.md`.

**Playground e2e:** `cd playground/e2e && ./run.sh`. Needs node v24+,
`playground/dist/playground.wasm` pre-built. See `playground/e2e/README.md`.
The spec takes a base url as its first argument, so it also verifies a LIVE
origin: `node tests/playground.spec.mjs https://medaka-lang.dev /tmp/shots`.
