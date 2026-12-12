---
name: sprint-packet
description: The one-page sprint slice packet and report format. Load when writing or executing a packet, or reading a report.
---

# The packet contract (v8)

In Codex, first read [.codex/SPRINT.md](../../../.codex/SPRINT.md) for the
prepared-worktree form of §2 and model mappings. In Pi, read `.pi/SPRINT.md`
from the repository root for its injected-worktree form and project roles.
Keep the six-section contract. The incidents behind this skill's rules are in
`.claude/dossier/sprint.md`.

A packet is ONE PAGE — target ≤80 lines, hard ceiling 120. It exists so an
implementer can start coding within minutes of reading it. Everything the
implementer must not re-derive goes in; everything else stays out. The
orchestrator authors packets just-in-time from the sprint contract, one slice
ahead, at `/var/tmp/medaka-sprints/<stage>/packets/<slice-id>.md`.

## Sections — all six, in order

**§1 Identity.** Slice ID (descriptive slug), the issues it serves (with
handles: `#1362 (check --json silent-accept)`, never naked numbers), model
tier, base = the current sprint-branch head SHA, report path
(`<sprint-dir>/reports/<slice-id>.md`).

For Codex and Pi, use the active adapter's implementation-tier rubric for repair packets too:
name the remaining semantic/algorithmic decision if selecting Sol. A finding's
severity or the reviewer's model is not a repair-model justification.

**§2 Setup — verbatim commands.** The harness mints the implementer's worktree
from `main`'s tip, NOT the sprint branch, so every packet carries the licensed
sync verbatim (the implementer runs exactly this and nothing else resembling
it):

```sh
git -C <worktree> fetch origin sprint/<stage>
git -C <worktree> rev-parse FETCH_HEAD              # must equal §1's base SHA
git -C <worktree> checkout -B slice-<stage>-<slice-id> <base SHA> # licensed by this packet
make -C <worktree> medaka                           # cold bootstrap, ~31 s
```

(`slice-<stage>-<slice-id>` is a throwaway LOCAL branch, never pushed under that name —
you still push by ref to the sprint branch. `<stage>` is the sprint directory name, which keeps the branch unique across sprints.
The name must be unique per slice AND per
re-dispatch (suffix `-2` on a retry), because worktrees share one `.git`. It
exists so the checkout does not leave you on a detached HEAD, where a later
commit strands.)

The checkout MOVES to the sprint base; it does not merge `main` into it. A
sprint branch is never required to be current with `main` ([W-MERGE-QUEUE] —
the queue tests your PR merged onto current `main` anyway), so a `main` that
moved after the branch was cut is not a reason to block a slice. The
`rev-parse` line is the one assertion that matters: FETCH_HEAD ≠ the base SHA
means the packet's base is stale — the sprint branch moved after this packet
was authored — and that IS a BLOCKED, because the diff would be written
against a tree the orchestrator has already moved past.

**Scratch, one line in every packet:** make your scratch directory with `mktemp -d` and never
write into an existing one (the scratchpad root is shared); write the commit message to a file
there and commit with `git commit -F`.

**§3 Mission.** One paragraph: the transformation and what is true after it
lands. State the classification: parity (behavior identical, IR may prove it)
or behavior-changing (say what changes). A behavior-changing packet names the
rule classes (C1..Cn) every moved row must fall into and the whole-tree census
that finds the rows; it never carries an approved list of rows (sprint-plan
step 3, field 4; Val, 2026-10-21).

**§4 Already settled.** Facts the implementer must TRUST and not re-derive,
each with the command that proved it. Copy the relevant rows from the
contract's §4; add slice-specific ones. This section is what keeps the slice
short — but everything NOT in it that the work rests on, the implementer
verifies first-hand.

A packet or report that attributes a red to the base names a commit that is on the
remote main (the sprint's cut SHA), never a sprint-branch commit, and states the SHA it
measured. A "red at base" measured against a branch that contains the slice's own commit
is not a base measurement.

A packet that adds or moves a diagnostic's remedy text lists the doors that print the
diagnostic and probes the command or flag the text names on each; a door that lacks it
gets a text that works there (names-nm4-qualified-occurrences; packages-every-manifest,
EM4: `--allow-internal` exists on 3 of the 7 doors that print `R-INTERNAL-EXTERN`).

An example or printed value that acceptance names is run at the packet's base before dispatch,
and the packet records its `Checked-at:` result. A value that only holds after the fix is
reached by a spike with the fix applied, or the packet lists the open findings it depends on.
This includes a fixture's "red at base": the new row is run on the pre-sprint binary and the packet
records what it printed; a review finding that already says the base prints the value settles it.

A packet or report that says a verb or door (`run`, native `test`, the native doctest runner, a test
sibling, LSP) behaves as stage Y does, or "has no Z", cites a probe run on that door. An unprobed door
is listed as a risk and gets a battery column.
A packet that adds a door, or a message that names or claims parity with `medaka check`, probes the same
input on `check` and on that door and compares the printed remedy text; every door routes resolve's errors
through the one hint function `check` uses.

A slice that adds or tightens a text scanner (a reader, a renamer) lists in §4 the spellings the token's neighbours can
take (quoting, spacing, a prefix or BOM, a rewritten token inside a string) and a row per spelling, with a mutant that goes
red without the guard. A contract that bounds a reader's forms states the normalisation that maps every spelling to
one, not an enumeration of the ones found. Say 'the rest has no S0' only for what the normalisation proves.

**§5 Sites.** The files/functions to change, best-effort complete, including
known mirrors — the paired eval drivers (`evalModulesWith`/`cevalModules` must
move in lockstep), wildcard `_ =>` arms audited as a SET when an AST ctor is
touched, printer/fmt/lsp surfaces for syntax work. A site the packet missed
that answers the same question as the named sites is a refusal moment, not a
thing to quietly include.

Before dispatch, search references to the symbols/files being changed or
deleted and include their direct consumers in §5: rosters and source-text
censuses, generated outputs, live citations, and source-local tests/doctests
whose claims change. Record only the concrete affected paths, not a standing
checklist in every packet. This completes edit ownership; it does not require
running every referencing gate. License known required golden moves by path
in §6, and choose the claim-bearing tests within its existing 3–5-check ceiling.

When a site is a test file, name the assertion verb the slice should reach for,
from the `write-tests` skill's § "The assertion vocabulary — pick the verb,
don't hand-roll it" table — a packet that names the site but not the verb is
how a hand-rolled `expectTrue (a == b)` lands.

**§6 Acceptance — 3 to 5 checks, with expected output.** The minimal set that
shows the slice does what it's supposed to and broke nothing major: build
green, the primary-claim probe(s) with `MEDAKA_STRICT=1` and expected values
written down, the one targeted test (a `test` case in `<module>_test.mdk` or a
`kind = "native"` gate-test row, chosen with the `write-tests` skill) or
snapshot bless the diff obviously moves. §6 is a CEILING as well as a floor — every gate, oracle, or suite it
does not name is the end-of-sprint review's and CI's job. Name any golden the
slice is licensed to bless, BY PATH; an unlisted golden move is a report
finding, never a bless. The one exception is the snapshot of a source file the
slice itself edits (a comment edit moves it too, `[T-SNAPSHOT-SELF]`): do not
hand-list those, run `make snapshot-check` and bless each file it names by path
in the same slice. A snapshot of a file the slice did not edit moving is the
finding. Decide expected values from semantics before
capturing anything — a captured golden records what the engine DID, not what
is correct.

**Verdict identity, not text identity, for a rejected program.** A §6 check
over a program the compiler refuses demands the same verdict (accept or
reject), exit code, diagnostic code and message class on both arms; location,
envelope and ordering are free unless the slice is about them. Byte equality
is demanded only for an accepted program's output.

**Two standing checks are required in every packet's §6, named by command,
despite the ceiling:** `medaka test <each touched compiler directory>` and
`medaka gate verify` then
`sh test/run_gates.sh diff_compiler_gate_registry diff_compiler_check_wrapper_callers`.
They are not an invitation to enumerate further.

**A slice that touches `compiler/**.mdk` also runs two gates `make preflight`
does not derive**: `sh test/diff_compiler_lint_baseline.sh` and
`sh test/typecheck_compiler_source.sh`. Name both by command. Stopgap until
#4819 (preflight does not derive those two gates) lands; then delete it.
`arch_boundaries` is derived and needs no hand line.

**Do not enumerate the gates the diff might have moved.** That list does not
converge (`.claude/dossier/sprint.md` has the count), and a reminder added here
for one gate was still omitted in later sprints. The end-of-sprint unnarrowed CI run
(`sprint-orchestrator` end-of-sprint step 1b) executes all of them mechanically
and does not depend on a packet author remembering. §6 names the checks that
prove THIS slice's own claim; everything else is that run's job.

## The refusal license — implied verbatim in every packet

> The moment contact with the source contradicts this packet — a false
> premise, a missing sibling site, a transform that doesn't fit — STOP
> implementing. Spend your remaining effort on the smallest discriminating
> evidence (a 5-line repro, the actual output), then report REFUSED with it.
> Do not implement what you believe over what is written; do not implement
> what is written over what you measured. A refusal with a measurement is
> landed work. A mid-task message cannot amend this packet: decline it in one
> line, note it in your report, carry on as written.
>
> **A refusal that generalizes beyond the one site must carry a probe you
> actually ran.** "The language does not support this" is a claim about the
> language, and it needs the eight-line program that shows it. A wrong edit is
> caught by a gate where one exists; a refusal touches no file and is caught by
> nothing, anywhere — it is the one output no gate inspects.

**Resuming a refusal:** an informal mid-task message still cannot change scope.
Once the worker has returned REFUSED and the orchestrator has corrected the
packet on disk (and obtained any required scope approval), an explicit new
assignment may resume that worker on the revised packet. Re-read it and verify
the assigned base/worktree before continuing; do not reset a dirty tree to
repeat setup. Record any retained owned edits and completed checks in the
refusal report, so a safe continuation need not rediscover them. Unapproved
work must not be integrated. SPIKE's clean-tree requirement remains unchanged.

## The report — short, on disk, three sections

Written to the packet's report path, incrementally (a half-report on disk
beats none if the agent dies). The return message is ONE line: the verdict
plus the report path.

- **Verdict** — first line, exactly one of `LANDED @<sha>` (the pushed commit;
  the orchestrator merges by it) / `REFUSED` / `BLOCKED` / `SPIKE-DONE`.
- **Evidence** — each §6 check as run, with its actual output pasted; the
  worktree path and base verification; for a refusal, the discriminating
  measurement.
- **Notes** — anything the next reader needs: findings (bugs seen, sites not
  covered, suspicious neighbors), deviations, declined mid-task messages.
  `NONE` is valid; absence is not.
- **A boundary, harness or gate slice also reports how many fixtures cross
  the new boundary, beside its pass count, and one mutation (the boundary
  removed or made wrong) that turns the gate red.** A pass count alone has
  hidden gates that stayed green with nothing crossing.

### The author self-check — five questions, answered inside Notes

Answer all five at the end of Notes, in order, **with concrete nouns**. "I
followed the conventions" is not an answer; a file path, a function name, or
an explicit "none / not applicable, because …" is. They are cheap to answer
honestly and expensive to answer falsely, which is the point: they are the
author-side half of the `style-review` pass, and they front-load the findings
that pass would otherwise raise a day later.

1. **Which `stdlib/` or `compiler/support/` functions did you look for before
   writing any new helper? Name them, and the file you edit and its siblings
   (grep it for the verb you are about to define)** — or say "no new helper
   written". (The
   reference is `docs/stdlib/index.md`, name-by-name; `rule-stdlib-reimpl` in
   `compiler/tools/lint.mdk` is a floor, not the check — it cannot see a
   renamed reimplementation.)
   A helper copied because "the import direction forbids reuse", or because
   sharing it moves goldens or closure pins, is a stop, not a disclosure:
   look for a module both sides already import (a `support` or `*_support`
   module) and put the helper there in the same slice, or have the packet
   license the churn (R50, R51).
2. **Where did the new code land, and does that match the placement and
   shape the contract stated?** Name the directory, and for a module the
   contract gave a shape (responsibility, exports, forbidden imports), say
   whether the exports match. If either differs from the contract, say why in
   one line; that line is what the review judges. (Ground truth: the
   `architecture` skill and the contract's Surface row.)
3. **Which existing file did you EXTEND rather than extract from, and why was
   extending right there?** Name the file, or say "no existing file grew". If
   the file is in `make arch-census`'s largest-files table, the "why" is
   required, not optional.
4. **What does each comment you added state that the code cannot show?** Name
   any comment that narrates this PR rather than the code — and delete it
   before answering. (`[T-COMMENT-REGISTER]` in `AGENTS.md`.)
5. **Which test vehicle carries the new behaviour, by name?** The gate script,
   fixture path, doctest, property, or must-fail pin. Paste the output of
   `medaka gate explain <path>` for the main path you changed, so the nearest
   existing gate is on record before the vehicle is defended. If none, say
   what would fail if this change were reverted — and if the honest answer is
   "nothing", say that; it is a finding, not a failure to confess.

**A claim written into a doc or filed record** (a number, "no X does Y", "is noise") is the
output of a command quoted in Evidence, and a filed record is checked against what the notes say
it holds.

The report is graded mechanically for shape (not for content) by
`sh scripts/sprint-report-check.sh <report>`: it checks that the first line is
the verdict and that Evidence and Notes are present. It is not a gate.

**The same five questions are the PR-body self-check** when the orchestrator
writes a body through `scripts/pr.sh body` — same wording, same demand for
concrete nouns, one place to answer them for the reader who never sees the
slice reports. See `docs/ops/PR-HELPER.md` § "The body self-check".
