# Retro candidates — rules seen once

A general workflow rule enters the sprint skills only on its second independent sighting. The
first sighting is one entry here (`.claude/agents/sprint-retro.md`, routing question 3). Each
retro reads this list: a match from a different sprint promotes the entry into the skill named
in its row, and the orchestrator's retro PR deletes it here. An entry whose expiry date passes
without a second sighting is dropped by the next retro PR. Expiry is six weeks after the first
sighting, which is about five sprints at the current pace.

Tool fixes and sprint-family rules never come here; they go to an issue and to
`.claude/dossier/sprint-families.md`.

Row shape: **rule, in one line** — first sighting (sprint, date): the evidence. Would land in:
skill and section. Held: the doubt that kept it here, when it is not just a first sighting
(`cost`: it would add a per-slice step or a build or gate run to every sprint, so a second
sighting alone does not promote it; `relevance`: unclear outside the sprint that saw it).
Expires: date.

## Open

The five entries below were demoted from the sprint skills on 2026-11-04, when this list was
created; each had one recorded incident behind it.

- **A survey or decision slice that proposes a variant measures the variant's retention
  (heap rows) beside its instruction counts, before the landing slice is cut.** First sighting:
  arch-p2 stage 6e (rule added 2026-10-21), whose landed variant breached the +5% heap bound (+20.9%), which
  cost a carrier slice and a three-arm measurement. Would land in: `sprint-plan` step 3,
  acceptance shape. Expires: 2026-12-16.
- **Grep the other arcs and docs for your issue numbers before scoping a slice**
  (`grep -rn '#<NNN>' docs/ .claude/`). First sighting: one sprint scoped a slice that was
  verbatim another arc's claimed work. Would land in: `sprint-plan` step 1. Expires: 2026-12-16.
- **A "red on base" claim names a commit on `origin/main` (the sprint's cut SHA), never a sprint-branch
  commit; a packet that attributes a red states the base SHA it measured against.** First sighting:
  core-pass-pipeline, 2026-11-06, where two regressions were dismissed as red on base because the
  "base" was a sprint commit; the review found them green at the cut `f52a37d57`. Possible form: a
  `scripts/red_on_base.sh <gate> [sha]` that reads the base from the STATUS.md header. Would land in:
  `sprint-packet` §4 (attribution line). Expires: 2026-12-16.
- **A spike's "unproven / leans on" list becomes a numbered acceptance line in the implementing packet, with a
  mutant that goes red without the guard.** First sighting: alloc-size-and-kind, 2026-11-10, where the
  `S-ptrfree-design` spike left incremental-mode collection unmeasured, the implementing slice added a
  `GC_is_incremental_mode()` guard, and the review found no gate row that fails without it (#5091). Would land
  in: `sprint-plan` step 3, acceptance shape. Expires: 2026-12-22.
- **A spike or design slice for a process-global resource (stdio, signals, fds) states its endpoint matrix
  (pipe, tty, file, socket, same-fd, legacy path already used) as numbered acceptance lines, one per cell, before
  the implementing slice is cut.** First sighting: mcp-runtime-05-stdio-channel, 2026-11-11, where the end review
  found a read-ahead loss, a sticky stdin EOF and a merged-stderr leak (#5143) that each were one unlisted cell.
  Held: relevance. It overlaps the candidate above ("A spike's unproven list becomes a numbered acceptance
  line"); that one concerns an unmeasured item, this one an unenumerated environment matrix, so the next retro
  decides whether they merge into one promotion. Would land in: `sprint-plan` step 3, acceptance shape.
  Expires: 2026-12-22.
- **A packet whose premise is "verb X follows stage Y" cites a probe on X itself, not on Y.** First sighting:
  tc-s0-1-the-prelude-is-a-module, 2026-11-11, where the scope-class packet expected `run` to follow the
  typechecker's scope class and `run` was wrong on the base binary for a reason outside `compiler/types`.
  Held: relevance. It overlaps "A spike's unproven list becomes a numbered acceptance line"; the next retro
  decides whether they merge. Would land in: `sprint-packet` §4. Expires: 2026-12-23.
- **Trigger the unnarrowed full CI run once, on the head after the last fix-round commit.** First sighting:
  tc-s0-1-the-prelude-is-a-module, 2026-11-11: the run before the fix round (43117273266) did not cover the
  fix round and a second run (43129958684) was needed. Second sighting: interp-v3-1-split-program,
  2026-11-12: the run (43136531690) was on the head before FIX-1; the fix round, two generated-file commits
  and the land-time resync then hit `compiler-soundness` and `gates_2` reds in the PR run instead. Third
  sighting: tc-s0-2-accepted-means-runnable, 2026-11-12: the run (43175095675) before the fix round found two
  real reds (`bc_vm_test`, the fmt roster count) the slices missed, then a second run (43200263016) on the
  head after the fix round was needed as the new gate's cost sample. Held: cost.
  Look for a tool route first: `pr.sh` could warn when a full run exists only for a non-head SHA. Would land
  in: `sprint-orchestrator` end of sprint, step 1b. Expires: 2026-12-23.
- **A packet whose slice adds backticked names to stdlib doc comments names `diff_compiler_doc_stdlib_reference`.**
  First sighting: interp-v3-1-split-program, 2026-11-12: a `buildWithGc` doc comment wrote `` `brew` ``, the
  gate (which requires every backticked name to resolve on the page) went red in `gates_2` after the queue
  started, and no implementer check listed it. Held: relevance. It may belong in a preflight derivation for
  `stdlib/` doc edits instead; check that first. Would land in: `sprint-packet` §4. Expires: 2026-12-23.
- **A `gh` body file gets a unique name (`mktemp`), never a fixed scratch path.** First sighting:
  mcp-runtime-06-owned-group, 2026-11-11: `Write` refused a fixed `pr-body.md` that an earlier sprint left in the
  shared scratch dir, and the following `gh api -X PATCH -F body=@pr-body.md` published that other sprint's body
  on the PR until a read-back caught it. Held: relevance. One slip, corrected by [W-GH-WRITE-VERIFY]'s read-back.
  Would land in: `sprint-orchestrator` standing rules. Expires: 2026-12-23.
- **A packet that adds or deletes a refusal runs the rule over the whole corpus and probes the deleted refusal's victims.**
  First sighting: interp-v3-2-shared-dictionaries, 2026-11-12, twice: the "any header collision is a load refusal" rule
  broke corpus `dict_tag_collision_ok`, and deleting the dictionary-taking refusal was called harmless before probing p11/p16 (two
  S0s at review). Held: relevance. It overlaps "a packet's refusal list is that run's output" and the spike-unproven-list
  candidate, so the next retro decides whether they merge. Would land in: `sprint-plan` step 4, next to the census rule.
  Expires: 2026-12-24.
