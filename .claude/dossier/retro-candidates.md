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
- **A packet whose slice adds backticked names to stdlib doc comments names `diff_compiler_doc_stdlib_reference`.**
  First sighting: interp-v3-1-split-program, 2026-11-12: a `buildWithGc` doc comment wrote `` `brew` ``, the
  gate (which requires every backticked name to resolve on the page) went red in `gates_2` after the queue
  started, and no implementer check listed it. Held: relevance. Checked: the gate's `sources` already list
  `stdlib/*.mdk`, so derivation is not the gap. Second sighting: stdlib-prelude-owed (2026-11-27): the contract
  named the gate as expected red until the regen slice, which hid a backticked letter (`z`,
  `stdlib/string.mdk:253`) until S-regen-mech refused; routed to MedakaLang/medaka#5406 (doc_stdlib_reference
  prose half as its own test), row stays until it closes. Would land in: `sprint-packet` §4. Expires: 2026-12-23.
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

- **A contract's §4 lists every producer and consumer of a fact by naming the fact in a grep per stage (frontend, types, driver, tools, eval, ir, the emit mangler), not by the type alone.** First sighting: names-nm3-reexports, 2026-11-26: the carrier grep (`expValueOrigins`, `ModuleExports {`) missed the typechecker's own definer and method tables, which cost FIX-1, FIX-2 refusals and a contract amendment. Held: cost (a grep per stage at plan time) and one sighting. Would land in: `sprint-plan` step 3. Second, partial sighting: stdlib-io-error-codes (2026-11-26): both moves of `main` falsified a contract site list unseen; routed to MedakaLang/medaka#5397, row stays (Held: cost). Third sighting: interp-v3-6-stdlib-interfaces (2026-11-27): five refusals from site lists and golden counts copied from reports instead of run; routed to MedakaLang/medaka#5411 (a `sprint-sites.sh` the dispatch step re-runs and diffs); the row stays until that issue closes. Expires: 2027-01-06.

- **The `gh workflow run ci.yml --ref sprint/<stage>` unnarrowed-run step (`sprint-orchestrator` end-of-sprint step 1b) is deleted while work lands on GitLab.** First sighting: interp-v3-5-vm-parity, 2026-11-26: a GitLab sprint never dispatches it, since the MR pipeline and merge train run the full suite, and nothing in the sprint's STATUS or NOTES records a dispatch. Held: relevance (GitLab is interim and the step returns when the org is unflagged, so a deletion would be undone). Would land in: `sprint-orchestrator` end-of-sprint step 1b, as a GitHub-only note. Expires: 2027-01-07.
- **A census report's unjudged rows (nonzero exit with zero results, or no output) are counted, each with a cause, and the census slice's acceptance is zero or listed.** First sighting: names-nm5-resolve-every-path, 2026-11-26: 45 of 140 doctest-census rows had no per-example verdict and were called "not judged"; one of them, `sqlite/lib/sqlexec.mdk`, was the module the rule then rejected, found only by the merge-request pipeline. Held: relevance (the census script is sprint-local; `sprint-plan` step 4 already says the census is a run of the new rule over the tree). Would land in: `sprint-plan` step 4. Expires: 2027-01-06.
- **A packet's output paths never reuse a name a cut-time artifact has.** First sighting: names-nm5-resolve-every-path, 2026-11-26: a packet wrote `RESULTS-<sha7>.txt` with sha7 equal to the cut sha and the implementer overwrote the cut's probe results file. Held: relevance (later packets already say to write under a fresh `mktemp -d`). Would land in: `sprint-packet` §2. Expires: 2027-01-06.
- **A contract that declines a mechanism (a lock, a retry, a check) in §2 restates, in the same line, which property of its goal it gives up, and every acceptance or help text that states that property is edited to the weaker one.** First sighting: packages-medaka-add, 2026-11-26 (RETRO.md): §2 declined a lock across processes while B6/Q3 kept "two concurrent `add`s never lose a line", so the slice built the narrower mechanism faithfully, the end review ranked the loss S0 (REVIEW 1: 2/80 and 7/150 runs lost a line, both printing `added`), and F1 amended the contract to a lock (B10). Held: relevance (one sighting). Would land in: `sprint-plan` step 3, contract sections §2/§4. Expires: 2027-01-07.
- **A sprint planned against an unmerged sprint's contract re-derives the expected output values, not only the site lines, at dispatch.** First sighting: packages-medaka-add, 2026-11-26 (RETRO.md, held back by the cap of three): the contract carried expected outputs written against the OLD reader, and the dispatch re-check re-derived site lines but not behaviour-dependent values; the orchestrator corrected `e11` and added E9 and e16/e17 (NOTES 2026-11-26, S-dep-line-edit packet). Held: relevance (one sighting, caught before dispatch). Would land in: `sprint-plan` step 3 or the dispatch checklist. Expires: 2027-01-07.
- **A "Not probed" line in a slice report about logic the slice itself added is run as one probe before the report is accepted, not deferred to the re-read.** First sighting: packages-one-file-one-package, 2026-11-27 (RETRO.md): F2 Notes 4 and 7 (root-package `keyAccepted`, the `medaka test` door) became two confirmed S2 at the re-read and a fourth fix packet (F4). Held: relevance (one sighting; the re-read caught it, so the cost was one packet, not an escape). Would land in: `sprint-orchestrator` triage of a slice report. Expires: 2027-01-07.
- **Deletion: the `sprint-orchestrator` standing rule "Never background a build you then abandon" and its pointer to `[B-NO-EDIT-DURING-BUILD]`/`[B-STDERR]`.** First sighting: packages-one-file-one-package, 2026-11-27 (RETRO.md): the second sentence only points at two rules loaded every session, and no report of the last four sprints touches the first. Held: relevance (the incident behind the first sentence is unchecked in `.claude/dossier/sprint.md`). Would land in: `sprint-orchestrator` standing rules. Expires: 2027-01-07.
