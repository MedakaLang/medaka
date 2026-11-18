# Multi-account PDS: the crash matrix (MA2)

**Status:** Landed with MA2.

The row IDs below (G*, M*, R*, E*, UP*, X*, §9's A*, NB*, AS*, and §10's SB*, SF*, DV*, AV*, T*, ST*, NX*) are cited by source comments and test labels. The decision letters (D-a to D-t) are defined in "Decisions" at the end.

Written 2026-11-17 against the layout-1 baseline, commit `61784331a` (the `pds-multi-account`
tip before MA2). Companion to [`ATPROTO-PDS-MULTI-ACCOUNT-DESIGN.md`](ATPROTO-PDS-MULTI-ACCOUNT-DESIGN.md)
(§5 startup, §6 layout). The facts below were established by reading the code and by throwaway
probes (an event-log crash probe, and an exhaustive model of per-account genesis); the probe
and model sources are not kept in the tree, and their results are stated in prose where used.

## Verdict first

- **No row is blocking.** Every crash point in the three sequences, and in recovery over many
  heads, has a rule that converges.
- **D-d is CONFIRMED, with three precisions.** None of them changes the rule. Each one is a
  place where an implementation that follows the hypothesis literally would still be wrong:
  1. **The genesis decision is planned before any write** (ordering law D-i). The plan uses
     the next sequence *predicted after recovery*, which is `staged.seq + 1` when recovery is
     `Owed` and the current next sequence otherwise. It is *not* "next + 1". If a genesis
     refusal (two open plans, or `n ∉ {S, S+1}`) came after `establishCredential`, the next
     start would refuse for a different reason ("credential exists and secrets/password is
     still present"). That cascade exists at the baseline: `completeGenesisEvents`
     (`refuseLostPointer`) runs at `pds/serve.mdk:977`, after `establishCredential` at
     `:947`.
  2. **"Planned 4 at S" with `n = S+1` owes a write of `complete`, not nothing.** If the
     account is left "open", the next start after any other append sees `n > S+1` and
     refuses forever. The model's mutation `NO_CLOSE` shows this: 3048 failing histories at 3
     accounts. `GenesisOwed` gains a third case (see §5).
  3. **On the `n = S` branch, the log must hold no entry numbered `S`.** This is
     `refuseLostPointer` generalized from `n = 1` to the open plan's `S`. Crash-only histories
     never reach this state. Pointer loss or rollback (damage) does, and at that state "S"
     would re-emit, so the step would be emitted twice.
- **The "past S" mutation is invisible to every crash-only history.** The model finds 0
  failures for it with open-plan-first kept, because after recovery `n` is always `S` or
  `S+1`. **Its mutation control must therefore use a damage row** (G-D2: a plan whose `S`
  is at least 2 behind the log). Grading it on crash rows would leave the control green
  under the mutation.
- **Genesis file format:** one LF-terminated ASCII line, exactly `unplanned\n`,
  `planned <k> <S>\n` or `complete\n`, decoded canonically (§5).
- **Write orders:**
  - **(2) `--init`:** `layout` is written FIRST, not last. The account is staged under
    `accounts/.staging/<did>/` and committed by one directory `rename`.
  - **(3) `upgrade-layout`:** `layout` is written LAST, as D-c says. The key moves FIRST and
    `head` second, so that a layout-1 binary started on a half-upgraded directory refuses
    before it writes anything.
  - Why the two orders differ: "no `layout` and not fresh" must mean "layout 1 or a partial
    upgrade" and nothing else, so that D-l's refusal is never wrong (§3, §4).

## Method and established facts

Baseline facts (read, then confirmed by probe where marked). File:line at `61784331a`:

| # | Fact | Source |
|---|---|---|
| E1 | A promote writes the entry file, then `.last`, then unlinks `.staged`. Each of the first two is `replaceDurablyIn` (tmp, fsync, rename, fsync dir). The unlink has **no** barrier of its own; the next stage's `fsync(events/)` makes it durable. | `pds/shell/eventlog.mdk:231-235`, `:119-126`, `:192-204` |
| E2 | Recovery promotes an owed entry by re-running the same promote. The entry's name is `seq-time` taken from the staged entry, so re-promoting overwrites the same file. | `eventlog.mdk:276-287`, `:198` |
| E3 | **Crash probe.** A `.staged` resurrected with `seq = .last` (power loss undid the unlink) is re-promoted idempotently: 4 entries, `.last=4`, next 5. | the event-log crash probe |
| E4 | **Crash probe.** A staged entry with `seq < .last` is planned `owed`, and recovery moves the pointer BACKWARDS (`.last` 4 → 2, next = 3). The next append would mint a second seq-3 entry. No crash reaches this state (E1: only the last promote's unlink can be undone). It is damage, and recovery has no guard against it. | same probe |
| E5 | **Probe S1, the victim of the deleted sequence-located rule.** At the baseline, `completeGenesisEvents` for a second DID over a log at next=5 emits **nothing** (the log stays at 4 entries). So a second account gets no quartet under the sequence-located rule. | same probe |
| E6 | **Crash probe.** At the baseline, a staged entry anchored to account B's head, planned against A's head only, is `orphaned`. That means it is discarded, though it was owed. | same probe |
| E7 | `generateSessionSecret` writes `data/session-secret` with `writeFilePrivate` (open/truncate/write). It is not staged and renamed, so a crash leaves a torn file, and the next start refuses it as "constant or near-constant" or as the wrong length. | `pds/serve.mdk:542-551` |
| E8 | `toInt` accepts `"012"`, `"+12"`, `"-0"` and rejects `" 12"`, `"12 "`, `""`, `"1e3"` and values past 64 bits. A decoder that wants one spelling per value must check `intToString n == text`. | a scratch probe |
| E9 | `rename` is `rename(2)` and works on directories. | `runtime/medaka_rt.c:3805-3812`; a scratch probe |
| E10 | `.lock/` persists after exit. A contender that finds a live holder refuses without creating a generation. Taking a stale lock creates `gen.<n+1>`, which is a write. | `pds/shell/dirlock.mdk` header |
| E11 | There is no recursive remove (`removeDir` is `rmdir`). | `stdlib/runtime.mdk:161` |

**Exhaustive model.** The genesis model (a throwaway script, not kept) puts every durable write in its
own atomic action: plan write, stage, entry, `.last`, unlink, close. It allows a crash between
any two, and a power-loss variant that undoes the last unbarriered unlink. A restart may host
the same accounts in ANY order, or one more account added while stopped. It checks: each
hosted account has steps 1..4 exactly once and in order; sequence 1..last has no hole or
duplicate; a crash-only history never refuses.

| Rule | 1 then 2 accounts | 2 then 3 accounts |
|---|---|---|
| **D-d** (open plan first; `n` must be `S` or `S+1`) | 273 starts, **0 failures** | 3056 starts, **0 failures** |
| mutation: "past S" (open-first kept) | 0 failures (invisible, see verdict) | 0 failures |
| mutation: no open-first (S/S+1 kept) | 900 failures, all REFUSED (wedge, no loss) | 26434 failures |
| mutation: no open-first and past S | 959 failures: **lost steps** (`A has steps [2,3,4]`) | 32880 failures: lost steps |
| mutation: `planned 4 S` resolved without writing `complete` | 96 failures (REFUSED) | 3048 failures |

Depth was 2 crashes. A 3-crash run at 1→2 accounts adds no new states (the state space is
closed under deduplication).

## 1. Notation

- `n`: the log's next sequence (`.last + 1`, or 1 with no `.last`).
- `X/genesis`: the file `data/accounts/<X>/genesis`. Its values are `U` (unplanned), `P k S`
  (planned: step `k` is to be emitted at sequence `S`) and `C` (complete).
- Emitting step `k` of account `X` is these atomic actions, in order:
  - **[p]** write `X/genesis` = `P k n`;
  - **[s]** stage the entry `seq n` (`events/.staged`, rename plus `fsync(events/)`);
  - **[e]** write the entry file `entries/<n>-<t>`;
  - **[l]** write `.last = n`;
  - **[u]** unlink `.staged`.
  - After step 4, **[c]** writes `X/genesis` = `C`.
- **Open plan**: an account whose file is `P k S`. Accounts A < B < C < D are in ascending DID
  order (D-j).
- A start runs in this order: refusal predicates (no writes) → lock → load every account
  (read-only) → **plan recovery over every head** → **plan genesis** (`genesisResumeOrder`,
  then `genesisOwed` against the predicted post-recovery `n`) → supplied secrets → *(first
  write)* generated secrets and credentials → apply recovery → apply genesis.

## 2. Sequence (1): per-account genesis over ONE shared log

### 2.1 One account's step, each crash point

These apply to any account at any position. The 2- and 3-account rows below compose them.

| Row | Crash after | On disk | Next start does | Why correct |
|---|---|---|---|---|
| G1 | before [p] of step `k` (file still `P k-1 S-1`, step k-1 done; or `U` for k=1) | `P k-1 S-1`, `n = S` | `n = (S-1)+1` → step k-1 emitted → [p] `P k S` → emit k | the step k-1 entry is promoted (`.last = S-1`); nothing else appended (open first) |
| G1u | before [p] of step 1 | `U`, `n = S` | no open plan; X runs in DID order: [p] `P 1 n` … | nothing of X's quartet was emitted |
| G2 | [p] | `P k S`, `n = S`, no staged | `n = S` → step k unemitted → emit at S | [p] is barriered before [s] (`replaceDurablyIn` fsyncs `accounts/X/`), and the log did not move |
| G3 | [s] | `P k S`, staged `seq S` | recovery: unanchored → owed; step 3 is anchored to X's head, which is on disk → owed. Promote → `n = S+1` → emitted → [p] `P k+1 S+1` | the staged entry IS step k; finishing it is the existing recovery rule |
| G4 | [e] | as G3, plus `entries/S-t` | the same promote rewrites the same name (E2) → `n = S+1` | idempotent |
| G5 | [l] | `.last = S`, staged `seq S` | recovery re-promotes (E3), predicted `n` = `staged.seq + 1` = `S+1` → emitted | idempotent; this is why the prediction is `staged.seq + 1` and not "n + 1" |
| G6 | [u] | `P k S`, `n = S+1`, no staged | emitted → next plan | — |
| G6p | [u] then power loss before the next barrier on `events/` (model variant) | `.staged` resurrected (`seq S`), and `X/genesis` may already be `P k+1 S+1` (the [p] fsync was on `accounts/X/`, not `events/`) | recovery re-promotes seq S idempotently → `n = S+1` → plan `P k+1 S+1`, `n = S+1` = its S → unemitted → emit | E1/E3: only the last unlink can be undone, and its `seq = .last` |
| G7 | [u] of step 4, before [c] | `P 4 S`, `n = S+1` | **`GenesisOwesClose`**: write `C`, emit nothing | without the close, X stays open forever and the next append wedges every later start (model `NO_CLOSE`) |
| G8 | [c] | `C` | nothing | — |

Any `Err` (not a crash) inside a step makes `configure` refuse and exit. The disk is then in
one of G1–G8, and the same row applies.

### 2.2 Two and three accounts, including a changed order

| Row | Run 1 | Crash at | Start 2 (order) | Next start does | Why correct |
|---|---|---|---|---|---|
| M1 | {A,B} | B at any of G1–G7, A `C` | {A,B} | B is the open plan → resolved first (it is also next in DID order) | as G* |
| M2 | {A,B} both `U` | A at G2–G7, B `U` | {A,B} | A first, then B from `P 1 n` | one open plan at most |
| **M3 (D-d's case)** | {B} | B at G2 (`P 2 S`, `n = S`) | {A,B}: A (< B, `U`, composed in while stopped) | **open first:** B emits 2,3,4 at S..S+2, writes `C`; then A at S+3..S+6 | Without open-first, A would take S..S+3 and B's `P 2 S` would see `n = S+4`. Under "past S" that misreads as emitted and **loses B's `#account`**; under S/S+1 it refuses. Model: mutation rows 3–4 |
| M4 | {A,B,C} | B at G3 (step 3 staged, anchored to B's head), A `C`, C `U` | {A,B,C,D} with D < A added | recovery over heads {A,B,C,D}: anchor = B's head → owed → `n = S+1`; B resolves → step 4, `C`; then D, then C (DID order, unplanned) | many-heads recovery (R1) composed with open-first; B is not first in DID order |
| M5 | {A,B,C} all `U` | B at G5 | {A,B,C} | A `C`, B open → B first, then C | — |
| M6 | {A,B} | B open (`P k S`) | {A} (B's directory removed while stopped) | no open plan among the hosted; A unaffected | B's partial quartet was emitted while B was hosted; no event is minted for a non-hosted account |
| M7 | {A,B} | A at G6p (resurrected staged) | {B,A} | recovery re-promotes, A first | G6p |

### 2.3 Damage rows (not crash-reachable; the start must refuse before any write)

| Row | On disk | Next start | Why |
|---|---|---|---|
| G-D1 | two accounts with `P` (e.g. one imported without D-m's reset) | refuse, naming both files | `genesisResumeOrder` → `Err`. No order is safe: whichever runs first appends at the other's `S` |
| **G-D2** | `P k S` with predicted `n ≥ S+2` (log from a later backup, or an imported plan) | refuse | **the "past S" mutation control.** "Past S" would call step k emitted on no evidence |
| G-D3 | `P k S` with `n < S` (log restored from an older backup) | refuse | the log lost events the plan saw |
| G-D4 | `P k S`, `n = S`, but `entries/` holds a name with seq `S` (pointer lost or rolled back) | refuse | generalized `refuseLostPointer`; "S" would re-emit k (a duplicate) |
| G-D5 | `n = 1` (no `.last`) and `entries/` non-empty, at any start | refuse (today's `refuseLostPointer`, kept, moved into the plan half) | unchanged rule, earlier position |
| G-D6 | `genesis` missing in a hosted account directory | refuse, naming the two legitimate values (`unplanned` to announce in this log, `complete` if this log already did) | "missing = unplanned" would mint a second quartet (a duplicate) for a directory our code never leaves without the file (§3, §4) |
| G-D7 | `genesis` undecodable (truncated, CRLF, `012`, step 5, extra field) | refuse, naming the file and the bytes found | §5 |
| G-D8 | owed staged entry with `seq < n−1` (amended 2026-11-17: a staged entry AHEAD of the log, `seq > n`, is the lost-pointer state serve_e2e case 64 requires to start and promote; only the backwards case is refused) | refuse (new guard) | E4: recovery would move the pointer backwards and the next append would duplicate a sequence number |

## 3. Sequence (2): fresh `serve --init --did D --handle H` of layout 2

**Write order.** "fs" = `shell.datadir.replaceDurablyIn`, the helper `shell.persist` uses.
`<a>` = `data/accounts/<D>/`, `<st>` = `data/accounts/.staging/<D>/`.

0. **Plan, with no writes and before the lock** (so a refusal is byte-identical): flags (D-a);
   `makeAccount D H`; key `secrets/accounts/<D>/key.hex` read and mode-checked;
   `secrets/accounts/<D>/password` present (a fresh account has no credential, so `--init`
   without a password refuses *here*, not after a repository write as at the baseline); `token.hex`;
   `readLayout`. The layout must be `LayoutFresh`, or `LayoutAccounts` with zero hosted
   accounts (`.staging` excluded). Anything else refuses: `LayoutLegacy` → the D-l message;
   one or more accounts → "already hosts; start without --init".
1. Acquire the lock, then re-run `readLayout` and the predicate under it (TOCTOU). Read the
   supplied `session-secret` if present. Plan recovery with heads `[]` (anchored → orphan,
   unanchored → owed). Plan genesis: D is going to be `U`.
2. **`data/layout` ← `2\n`** (fs: staged `data/layout.tmp`, barrier `data/`). Skipped if it
   already says 2.
3. `ensureDirIn data/ data/accounts`, `ensureDirIn data/accounts data/accounts/.staging`,
   `ensureDirIn … <st>`. An existing `<st>` from an interrupted run is reused.
4. Into `<st>`, each fs or barriered:
   - `handle` ← `H\n`;
   - `genesis` ← `unplanned\n`;
   - the repository (`persistSave`: blocks, then `head`);
   - `credential` (`persistCredential`).
   The order within `<st>` is free, because nothing reads `<st>`.
5. **COMMIT:** `rename <st> → <a>`, then `fsync data/accounts/`, then
   `fsync data/accounts/.staging/`.
6. The session secret, if none was supplied: **fs** (`data/session-secret.tmp` →
   `data/session-secret`). This replaces E7's `writeFilePrivate`.
7. Apply recovery. Apply genesis for D (§2: `P 1 n` … `C`). Then the lock beat, and serve.

| Row | Crash after | On disk | Next `serve` | Next `serve --init` | Why correct |
|---|---|---|---|---|---|
| I0 | refused in step 0 | unchanged (no lock generation) | — | — | refusal before the lock (E10) |
| I1 | step 1 (lock), or inside step 2 before its rename | `.lock/` (+ `layout.tmp`) | `LayoutFresh` → refuse, "use --init" | proceeds from step 1 | fresh = only `.lock`, `layout.tmp` |
| I2 | step 2 | `layout`=2, no accounts | D-f refusal naming `--init` | layout 2 with zero accounts → proceeds from step 3 | nothing hosted, nothing emitted |
| I3 | inside step 3 or 4 (any subset of `<st>` files, `*.tmp` residue) | `layout`, `accounts/.staging/D/…` | D-f refusal (staging is not hosted) | reuses `<st>`, overwrites each file (new TID, new salt), commits | nothing published; leftover blocks from attempt 1 are unreachable and harmless (blocks are never removed today either) |
| I4 | the rename in step 5, before its fsync, then power loss | I3 or I5 (the rename is atomic) | as I3 or I5 | as I3 or I5 | — |
| I5 | step 5 | `<a>` complete with `genesis` `unplanned`; no session secret; password still present | `planCredential` (True, True) → refuse "delete secrets/password" (**today's documented post-init step**); then serve: generates the secret, emits the quartet | refuse: "already hosts an account; start without --init" | the account is committed; the quartet is owed by the general rule |
| I6 | step 6 | I5 plus `session-secret` (whole, thanks to fs) | as I5 | as I5 | at the baseline a torn secret would refuse with a misleading message (E7) |
| I7 | inside step 7 | as G1–G8 at one account | §2.1 | refuse (already hosts) | §2.1 |
| I8 | `--init --did D2` after an I3 crash for D1 | `<st>` for D1 remains | — | builds `.staging/D2`; `.staging/D1` is left as residue (no recursive remove, E11) | residue is never listed as hosted. Documented, not swept |

At one account the events are byte-identical to the baseline (same four frames at seq 1–4). The extra
writes are the `genesis` file (6 writes) and `layout`.

## 4. Sequence (3): `pds upgrade-layout --did D --handle H` (operator-run, server stopped)

**Observation**, read-only and done again on every run:
- the names in `data/`, and `layout`;
- for each entry `e` in {`head`, `blocks`, `blobs`, `preferences`, `sessions`,
  `credential`}: whether it is at the top and whether it is in `<a>`;
- `accounts/` names other than `.staging`;
- the key at `secrets/key.hex` and at `secrets/accounts/<D>/key.hex`, and names in
  `secrets/accounts/`;
- `secrets/password`;
- `events/.staged`, `n`, and lost-pointer status;
- the content of `<a>/handle` and `<a>/genesis`.

**Refusals**, evaluated before the lock (byte-identical), then again under it:

| # | Predicate | Answer |
|---|---|---|
| X1 | `layout` = `2\n` | nothing to do: exit 0, "already layout 2". This is the second run. Other `layout` content → refuse |
| X2 | `LayoutFresh` | refuse: nothing to upgrade, use `serve --init` |
| X3 | `accounts/` or `secrets/accounts/` holds a DID ≠ D | refuse (an earlier interrupted run used another `--did`) |
| X4 | some entry is both at the top and in `<a>` | refuse (damage, or a layout-1 binary wrote mid-upgrade) |
| X5 | `head` in neither place, or `credential` in neither (D-o) | refuse |
| X6 | `secrets/password` present (D-o) | refuse |
| X7 | key at both paths, or at neither | refuse |
| X8 | `events/.staged` present (D-c) | refuse. Remedy: start the layout-1 binary once and stop it |
| X9 | lost pointer (G-D5's predicate) | refuse |
| X10 | **recommended:** the repository (wherever `head` and `blocks` are) does not load under D and the key | refuse. A typo in `--did` would otherwise produce a layout-2 directory that `serve` cannot load |

**Steps**, each skipped when the observation says it is done:

| U | Action | Helper |
|---|---|---|
| U1 | **key**: ensure `secrets/accounts/` and `secrets/accounts/<D>/`; `rename secrets/key.hex → secrets/accounts/<D>/key.hex`; fsync both directories. `rename` keeps mode 0600 and leaves no copy | rename + `fsync` |
| U2 | `ensureDirIn data/ data/accounts`; `ensureDirIn … <a>` | `ensureDirIn` |
| U3 | **`head`** → `<a>head`; fsync `<a>`, fsync `data/` | rename |
| U4–U8 | `blocks/`, `blobs/`, `preferences`, `sessions`, `credential` → `<a>`, each rename + 2 fsyncs; absent optional ones skipped | rename |
| U9 | remove top-level `{head,credential,preferences,sessions}.tmp` residue | `removeFile` |
| U10 | `<a>handle` ← `H\n` | fs |
| U11 | `<a>genesis` ← `genesisEncode (genesisFromLegacyLog n)` (D-e: `n ≤ 4` → `planned n n`, else `complete`). Rewritten on every resume; the bytes are identical because nothing can append while `layout` is absent | fs |
| U12 | **`data/layout` ← `2\n`, LAST** | fs |

**Why key first, then `head`.** A layout-1 binary's `configure` reads `secrets/key.hex` before
`requireDir` and the lock (`pds/serve.mdk:877`). After U1, any old-binary start, with or
without `--init`, refuses with zero writes. After U3, it refuses at `openRepo` even with a
restored key. Suppose instead `blobs`/`preferences`/`sessions` moved first while `head` and
`credential` stayed. An old binary would then SERVE with no blobs, preferences or sessions,
and write new top-level files beside the moved ones (X4 territory). Moving `head` last, as in
the "head moves last" intuition, is wrong here.

| Row | Crash after | `serve` (new) | Old binary | `upgrade-layout` re-run | Why correct |
|---|---|---|---|---|---|
| UP0 | refusal X1–X10 | — | — | — | nothing written; refusal before the lock |
| UP1 | U1 (or during: the rename is atomic) | D-l refuse (no `layout`, not fresh) | refuses at the key read, no writes | U1 done (new key, no old key) → U2… | — |
| UP2 | U2 | D-l refuse | refuses (key) | continues | an empty `<a>` is not fresh: D-l |
| UP3 | U3 (`head` moved) | D-l refuse | refuses (key, then head) | continues | — |
| UP4–8 | each of U4–U8 | D-l refuse | refuses | the moved entry is observed in `<a>` → skipped | rename is atomic; exactly one location (X4 otherwise) |
| UP9 | U9 | D-l refuse | refuses | continues | residue is never read |
| UP10 | U10, or during it (`handle.tmp`) | D-l refuse | refuses | rewrites `handle` (a different `--handle` on re-run simply wins) | nothing depends on `handle` before `layout` |
| UP11 | U11 | D-l refuse | refuses | rewrites the same bytes | `n` is fixed while `layout` is absent |
| UP12 | U12 before its rename (`layout.tmp`) | D-l refuse (`layout.tmp` + `accounts/` is not fresh) | refuses | redoes U12 | — |
| UP13 | U12 | serves: genesis `complete` (n>4) emits nothing; `planned n n` emits the remaining steps (§2.1 G2); sessions file in `<a>` → refresh tokens verify (session secret unmoved) | refuses | X1: exit 0 | D-e is the old semantics in the new representation |
| UP14 | run with a different `--did` after UP1 | — | — | X3/X7 refuse (`secrets/accounts/` holds D1) | — |

**The D-l predicate, exactly.** `readLayout dir` (call it before the lock to refuse, and
again under it to decide):
- `layout` is present: its bytes must be exactly `2\n` → `LayoutAccounts`. Anything else is
  `Err` (unknown or torn).
- `layout` is absent and `names(data/) ⊆ {".lock", "layout.tmp"}` → `LayoutFresh`.
- Otherwise → `LayoutLegacy`, which covers layout 1 and every partial upgrade.

`serve` refuses `LayoutLegacy` with or without `--init`. Note: a `data/` that is a mount root
holding `lost+found` reads `LayoutLegacy`, so the refusal should list the names it found.

## 5. The `genesis` file

**Bytes.** ASCII, exactly one line, terminated by one LF, with no CR, BOM or other space.

| Progress | Exact bytes |
|---|---|
| unplanned | `unplanned\n` |
| planned step `k` at sequence `S` | `planned <k> <S>\n`. `k` ∈ 1..4 and `S` ≥ `eventLogFirstSeq`, in canonical decimal (no sign, no leading zero), single spaces. Example: `planned 3 1042\n` = `70 6c 61 6e 6e 65 64 20 33 20 31 30 34 32 0a` |
| complete | `complete\n` |

**`genesisEncode`.**
- `GenesisUnplanned` → `"unplanned\n"`.
- `GenesisPlanned k s` → `"planned \{intToString k} \{intToString s}\n"`.
- `GenesisComplete` → `"complete\n"`.

**`genesisDecode text`.**
1. `body <- stripSuffix "\n" text`. `None` → `Err` "not newline-terminated".
2. `body` containing `"\n"` or `"\r"` → `Err`.
3. `match split " " body`:
   - `["unplanned"]` → `Ok GenesisUnplanned`;
   - `["complete"]` → `Ok GenesisComplete`;
   - `["planned", kt, st]` → `k <- canonical kt`, `s <- canonical st`, then
     `genesisPlanned k s`, which range-checks `k` to 1..4 and `s` to at least
     `eventLogFirstSeq`;
   - anything else → `Err` naming the bytes.
4. `canonical t`: `toInt t` must be `Some n` **and** `intToString n == t` (E8: `toInt`
   accepts `012`, `+12`, `-0`).

Properties for the test: `genesisDecode (genesisEncode p) == Ok p`. For every `t` with
`genesisDecode t == Ok p`, `genesisEncode p == t` (exactly one encoding per value).

**Torn or partial file.** The file is only ever written by `replaceDurablyIn(<a>,
<a>genesis.tmp, <a>genesis, …)`, so a reader sees all of the old or all of the new contents.
No crash produces a torn `genesis`. Damage (truncation, a partial `cp`) is still detected:
every valid encoding's only LF is its last byte, so **every proper prefix lacks the trailing
LF and fails step 1**. The empty file fails too. `genesis.tmp` residue is never read and is
overwritten by the next write. A bit flip that yields another valid encoding is not detected,
just as a `head` file has no checksum. Refuse (G-D7).

**`handle` and `layout` use the same convention:** `<handle>\n`, decoded by stripping exactly
one trailing LF and admitting the rest through `makeAccount`; `layout` is exactly `2\n`.

**Pure API changes (Notes rows):**
- `GenesisOwed = GenesisOwesFrom Int | GenesisOwesClose | GenesisOwesNothing`. `OwesClose` is
  row G7.
- `genesisOwed : GenesisProgress -> Int -> Result String GenesisOwed` takes the **predicted
  post-recovery** `n`:
  - `U` → `OwesFrom 1`;
  - `C` → `OwesNothing`;
  - `P k S`: `n = S` → `OwesFrom k`; `n = S+1` → `OwesFrom (k+1)` for k < 4, `OwesClose`
    for k = 4; otherwise `Err`.
- The `n = S` branch additionally requires "no entry with seq S", which the shell checks
  (G-D4).
- `genesisResumeOrder` as in the design (§5).

## 6. Recovery over many heads

**Predicate.** `eventLogEntryOwed : List String -> EventLogEntry -> Bool`:
- `anchorCommitCid = None` → `True`;
- `Some a` → `elem a heads`.

`heads` = `[cidToString (repoCommitCid (repoLatestCommit r))]` for every hosted account's
repository, loaded and verified before recovery is planned. The predicate is exact because a
commit CID hashes a signed commit carrying the DID. No two accounts share one, so "`a` is
some account's head" is the same as "`a` is the staging account's head".

**Prediction for genesis** (§1): `Owed` → `staged.seq + 1`; `Orphaned` and `Settled` → `n`.
New guard G-D8 (amended): an owed entry with `staged.seq < n−1` refuses; `staged.seq > n` keeps today's behavior (promote, restoring the pointer).

| Row | On disk | Next start | Why correct |
|---|---|---|---|
| R1 | staged entry anchored to **B's** new head; B's head on disk = anchor; A ≠ B, **with B second in DID order** | owed → promote | B's commit persisted, so its event is owed. Grades the "first head only" mutation |
| R2 | staged entry anchored to B's new head; B's head = previous (persist did not land) | orphaned → discard | the commit never landed |
| R3 | staged entry anchored to B's head; B's directory removed while stopped | orphaned → discard | no event for a non-hosted account; its commit is not hosted either |
| R4 | staged entry unanchored (B's `#identity` from `updateHandle`, or a genesis step) | owed → promote, whoever is hosted | E1: the entry file may already be visible, and discarding would leave a sequence number the pointer denies. If B was removed while stopped, this event was minted while B was hosted. MA4's delete must apply recovery before removing a directory |
| R5 | staged anchored to A's head (first account) | owed | — |
| R6 | crash inside recovery's own promote | same staged entry, same plan | idempotent (E2/E3) |
| R7 | staged undecodable | refuse before any write | existing (#2906) |
| R8 | staged `seq < .last` | refuse (G-D8) | E4 |
| R9 | crash in A's persist (blocks written, head not); B untouched | A: R2; B's directory byte-identical | `persistTransition` writes only under `<a>` and `events/` |

## 7. Obligations this matrix puts on later work

- **The account-directory work (`--init`, `hostedAccounts`):**
  - plan genesis and the lost-pointer checks before the first write (D-i);
  - `hostedAccounts` skips exactly `.staging` and `.deleted` and refuses a missing or
    undecodable `genesis` (G-D6, G-D7);
  - `--init` accepts `LayoutAccounts` with zero accounts (I2/I3; a deviation from D-a's
    "fresh only");
  - the session secret goes through fs (E7);
  - record victim E5 (the design's "The crash matrix" paragraph does).
- **The layout upgrade:** use the U1–U12 order (key first, `head` second, `layout` last) and
  refusals X1–X10 (X10 is recommended).
- **MA5 (creating an account at runtime, `createAccount` over the wire):**
  - genesis inside `applyRequest` must start with no staged entry;
  - a genesis step that fails with `Err` must stop the process. Otherwise later appends by
    other accounts leave an open plan with `n > S+1`, and every later start refuses (G-D2).
  - The `.staging` + rename commit of §3 is the account-creation unit to reuse.
  - These are not MA3's: the operator-run `account add` (§9) creates an account while the
    server is stopped, runs no step inside `applyRequest`, and neither reads nor writes
    `events/`.
- **MA4:** apply recovery before deleting an account directory (R4). Reset an imported
  directory's `genesis` to `unplanned\n` (D-m).

## 8. Notes rows (deviations from the design text)

1. D-d confirmed; `GenesisOwed` gains `GenesisOwesClose`; `genesisOwed` takes the predicted
   post-recovery `n`.
2. `--init` writes `layout` FIRST and commits the account by renaming
   `accounts/.staging/<did>`. `--init` also accepts layout 2 with zero accounts.
3. D-l's "fresh" admits `layout.tmp` beside `.lock`. Every refusal is evaluated before the
   lock as well as under it.
4. Upgrade order: key, `head`, the other five, residue, `handle`, `genesis`, `layout`. X10 is
   added.
5. New guards: G-D4 (no entry at S on the `n = S` branch), G-D8 (owed staged
   `seq >= n−1`).

## 9. Sequence (4): `account add`

`pdsd account add --did D --handle H --hostname X [--force-lock]`, operator-run with the server
stopped (`pds/shell/account_add.mdk`; the flags, the key and password reads, the credential and
the genesis repository are in `pds/serve.mdk`). Added with milestone MA3. File:line references
in this section are at `eed0b61f5`, the tree the probes below ran on; probes ran on a `pdsd`
built there, in scratch directories with test-only keys, and a probe that needed "an add"
composed the tree the verb leaves (an `--init` in a directory of its own, the account directory
copied in, `genesis` set to `unplanned`, the password removed), or used `--init`, which goes
through the same `createAccount`.

**Verdict.**
- No row is blocking: every crash point of the verb, every residue and lock row, and every
  staged-entry and open-plan row has a rule that converges.
- The verb neither reads nor writes `events/`, and refuses no event-log state. A start's
  directory-level refusals (G-D1 to G-D8, R7, R8, the lost pointer) are unchanged by an add:
  their inputs are `events/` and the other accounts' `genesis` files, and the added account
  contributes only a `genesis` of `unplanned` (never an open plan; `genesisOwed U _` owes from
  1 against any `n`) and a fresh head that no anchor can name. So an add over such a directory
  succeeds, and the next start refuses for the same reason it refused before (probe S3).
- **No-brick, as it holds:** after a successful add, the next start refuses for no reason that
  names or depends on the added account (§9.4). Two rows cannot be closed and carry reasons:
  NB7 (`--hostname` is checked against the value given to the verb, because `data/` does not
  record the server's) and NB19 (an add run as root writes files the service account cannot
  read, and the runtime has no owner or uid primitive).
- `serve` hosts the listing taken BEFORE its lock, so `requireSameAccounts` compares (DID,
  handle) pairs: a handle edited between the two listings would otherwise be hosted stale. The
  verb gates differently: it plans again under the lock, with the collision checks inside the
  plan, and refuses `AddLock ChangedUnderLock` when that plan differs from the one made before.

### 9.1 The verb's order

`<a>` = `data/accounts/<D>/`, `<st>` = `data/accounts/.staging/<D>/`, `<pw>` =
`secrets/accounts/<D>/password`, `<key>` = `secrets/accounts/<D>/key.hex`. "fs" =
`replaceDurablyIn` (tmp, fsync, rename, fsync dir).

**Before the lock (no write, so a refusal leaves data, secrets and `.lock` byte-identical):**
1. Parse `account add` (`main` dispatches `"account" :: "add" :: rest`; any other `account`
   sub-verb is refused). A missing `--did`/`--handle`/`--hostname` or a stray positional is
   `AddUsage`.
2. Admit the flags: `makeAccount D H` → `AddAccountInvalid`; `makeHost X` →
   `AddHostnameInvalid`; `requireDidHostnameCase D X` → `AddDidHostnameCase`.
3. `requireDir data/` → `AddDataDir`. Then `requireServedDid D` → `DidWebUnserved`: a
   `did:web` whose host has a percent-encoded character (a `%3A` port), a `:` path after it, a
   trailing dot, or an upper-case letter (`unservedDidWeb`, `pds/lib/addressing.mdk`).
   `addressHost` looks an account up by the lower-cased host without its port and without a
   trailing dot, and serves no path, so no request reaches that DID's document. A start hosts
   such an account and serves no document (design §7); the two ways of creating one refuse it
   instead: this verb, and `serve --init` (`admitInitAccount`, before it reads the data
   directory). Start-time admission does not make the check.
4. **Observe** (reads only): `readLayout`, plus `layoutNames` for a legacy refusal; on layout 2,
   `hostedAccounts`, which also admits every existing directory; whether `accounts/`,
   `accounts/.staging/` and `<st>` are directories where they exist; whether `<key>` and `<pw>`
   exist; and, when D is listed and `<pw>` exists, whether the password verifies against
   `<a>credential` (this is the observation's one `Kdf`).
5. **Plan** (pure), in this fixed order, first refusal wins:
   1. `UnreadableLayout` (`readLayout` Err);
   2. `LegacyLayout names`, naming `upgrade-layout`;
   3. `ListingRefused` (wraps `hostedAccounts`' Err);
   4. D listed, exactly: `<pw>` present and verifying → plan **Finish** = [RemovePassword], unless
      H differs ignoring case from the stored handle → `HostedHandleDiffers` (a finish writes no
      handle, so the given one would be reported and never applied); present and not verifying →
      `HostedPasswordDiffers`; credential or password unreadable →
      `HostedCredentialRefused` / `PasswordRefused`; `<pw>` absent → `AlreadyHosted`;
   5. `DidCaseCollision D D'` (lowercase equal, not equal);
   6. `HandleCollision H D'` (lowercase equal);
   7. `StagingNotDirectory`;
   8. `KeyMissing` (names `keygen --key`);
   9. `PasswordMissing`.

   Otherwise the plan is **Create** = [WriteLayout if fresh] ++ [StageAccount, CommitAccount,
   RemovePassword].

   The plan is made before the key and the password are read, so a run over a finished add (A8)
   answers `AlreadyHosted`, not `PasswordMissing`, and a refused run pays no PBKDF2.
6. Create only: read the key (`readAccountKey`: mode, hex, key) → `KeyRefused`; read the
   password (`readPassword`: mode, unreadable, empty) → `PasswordRefused`; build the genesis
   repository and derive the credential → `GenesisFailed` / `CredentialFailed`.

**The lock:** `acquireDataLock force data/` → `AddLock (LockNotTaken _)`. Taking it writes `.lock/` if
absent and `gen.<n+1>/owner`, and discards older generations.

**Under the lock:**
7. `requireDataLock`, then observe and plan again (steps 4 and 5). A refusal → that
   constructor. A plan different from the one made before the lock → `AddLock ChangedUnderLock`.
   Nothing else is written.
8. Apply, with `requireDataLock` before each step (→ `AddLock (LockLostBeforeStep _)`); an I/O failure →
   `AddLock (StepFailed step message)`:
   - **WriteLayout**: `writeLayout` (`layout.tmp`, fs into `data/`).
   - **StageAccount** (`stageAccount`): `ensureDirIn` for `accounts/`, `accounts/.staging/` and
     `<st>`, each a mkdir plus an fsync of the parent; then into `<st>`: `handle` (fs), `genesis`
     = `unplanned\n` (fs), `blocks/` and `head` (`persistSave`), `credential` (fs, mode 0600).
   - **CommitAccount** (`commitAccount`): `rename <st> → <a>`, `fsync data/accounts`,
     `fsync data/accounts/.staging`. `createAccount`, which `--init` uses, is the two halves.
   - **RemovePassword**: `removeFile <pw>` (a file already absent counts as done), then
     `fsync secrets/accounts/<D>/`. Both are under `secrets/accounts/*`.
9. Print the success lines (§9.3).

### 9.2 Rows

| Row | Crash after | On disk | Next `serve` | Next `account add` D | Next `account add` D2 | Next `serve --init` | Why it converges |
|---|---|---|---|---|---|---|---|
| A0 | a refusal in steps 1–6 | unchanged: data, secrets and `.lock` byte-identical | as before the add | same refusal, until fixed | independent | as before | nothing was written; the lock is taken only after step 6 (E10) |
| A1 | the lock (step 7), or a refusal under it | before-state plus `.lock/gen.<n+1>` | as before, the lock reclaimed after 3 s | starts over | independent | as before | a lock generation is never read as data (E10); byte-identical except `.lock` |
| A2 | inside WriteLayout, before its rename (fresh only) | `.lock`, `layout.tmp` | `LayoutFresh` → refuses "hosts no account yet" | reads `LayoutFresh` → Create from WriteLayout | the same, for D2 | proceeds (I1) | fresh admits `layout.tmp`, and the redo truncates it |
| A3 | WriteLayout | `layout` = 2, nothing under `accounts/` | D-f: "hosts no account; create one with --init" | layout 2 with zero accounts → Create without WriteLayout | the same for D2 | proceeds (I2) | nothing is hosted and nothing is emitted |
| A4 | inside StageAccount (any subset of `<st>` files, `*.tmp`, block residue) | `<st>` partial; `<pw>` present | `hostedAccounts` skips `.staging`: zero hosted → D-f; otherwise the others serve (probe P1) | reuses `<st>` (`ensureDirIn` is a no-op on an existing directory), overwrites `handle`, `genesis`, `head` and `credential` (new TID, new salt), commits (probe P1b: head and credential rewritten, the old blocks left unreachable) | builds `.staging/D2` and commits it; `.staging/D` stays as residue (I8) | zero hosted → proceeds with its own DID; otherwise "already hosts" | nothing is published before the rename; leftover blocks are unreachable and harmless (I3) |
| A5 | the rename, before `fsync data/accounts`, then power loss | A4 or A6 (the rename is atomic) | as A4 or A6 | as A4 or A6 | as A4 or A6 | as A4 or A6 | E9 |
| A6 | CommitAccount | `<a>` complete with `genesis` `unplanned`; **`<pw>` still present** | refuses: `planCredential` (True, True), "delete secrets/accounts/D/password now that the credential holds it"; it names its own remedy | **Finish**: D is listed and `<pw>` verifies against `<a>credential` → RemovePassword only, then the success lines. A password that does not verify → `HostedPasswordDiffers` (never delete a password the operator wrote since); an H other than the stored handle → `HostedHandleDiffers`, the password kept | D2 proceeds; the start still refuses on D's password until D is finished | refuses: "already hosts" | the account is committed and its quartet is owed by the general rule (F5); Finish or a hand `rm` both reach A8 |
| A7 | the unlink, before the fsync of `secrets/accounts/<D>/` | A6 or A8 (a power cut may undo the unlink) | as A6 or A8 | as A6 or A8 | as A6 or A8 | refuses | only an unbarriered unlink can be undone, which is why the fsync follows it |
| A8 | RemovePassword | `<a>` complete, no `<pw>` | hosts D and emits its quartet after any open plan (probes P1, P2) | `AlreadyHosted` | proceeds | refuses | finished |

**Interrupted add of another DID (cf. I8).**

| Row | State | Next | Why |
|---|---|---|---|
| A9 | `.staging/D1` residue (an add or `--init` of D1 cut at A4), then `account add D2` | D2 is staged and committed beside it; `.staging/D1` stays; a start hosts only the committed accounts | the verb touches only `.staging/<its DID>`, and listings skip `.staging`. There is no recursive remove (E11), so residue is documented and not swept. A later add of D1 reuses and overwrites it (A4). The residue holds a `credential` (a PBKDF2 verifier, mode 0600, under `data/`) that nothing removes until then: low severity |
| A10 | `.staging/D` residue, where a DID differing from D only by case is hosted | the add of D → `DidCaseCollision`, before any write | residue is not hosted and is not consulted for collisions |

**Concurrency and the lock.**

| Row | State | Outcome | Why it converges |
|---|---|---|---|
| A11 | add against a running server, no `--force-lock` | `AddLock (LockNotTaken _)`; data, secrets and `.lock` generations unchanged (probe P3: refused in 408 ms, generations still `gen.3`) | the contender sees the beat move and refuses without claiming |
| A12 | add with `--force-lock` against a running server | the add claims `gen.<n+1>` and discards the server's generation; the server's next beat reads the generations first, reports `LockLost`, and `lockBeatLoop` exits 1 (probe P3: about 311 ms after the forced claim) | the server aborts between whole writes, and the add writes paths the server does not (below) |
| A13 | add after the server died (stale lock), no `--force-lock` | waits up to 3 s, then "reclaimed after 3s with no heartbeat" | E10 |
| A14 | two adds at once, or any change to `data/` while a stale lock is waited out | the second refuses at the lock while the first beats; a run that reclaims re-observes: D listed → `AlreadyHosted` (or Finish at A6); a colliding handle → `HandleCollision`; any other change to the plan → `AddLock ChangedUnderLock` | the plan made under the lock; probe I shows a listing change inside the window is seen |

**`--force-lock` against a live server loses no durable state.** A request's persist and its
event append are one synchronous unit reached through a single `liftIO`, and the beat is
another task, so the abort runs only between whole writes. Until it does (one beat interval,
500 ms, plus scheduling) the two processes write disjoint paths: the server writes
`accounts/<hosted>/`, `events/` and its own lock generation; the add writes `<st>`, `<a>` (a DID
the server does not host), `<pw>`, and `layout` only on a fresh directory, which a live
server's never is. The server never writes a `handle` file (`updateHandle` re-announces the
current one), so the add's collision verdict cannot go stale. What is lost is connections:
in-flight requests are dropped, a durable but unanswered write looks failed to its client, and
firehose subscribers resume by cursor. The unit restarts the server; a restart that contends
while the add holds the lock waits or reclaims after 3 s (the add's next beat then stops it at
A1–A6), and one between A6 and A8 refuses on (True, True) until the password is removed.
`--force-lock` is for a dead holder: stop `pds` first.

### 9.3 Refusals and success output

`AccountAddRefusal`, one constructor each, rendered once by the verb as
`account add: <message>` on stderr, exit 1:

| Constructor | Raised | Before the lock | Under it | Writes |
|---|---|---|---|---|
| `AddUsage` | a missing flag, a stray positional | ✓ | — | none |
| `AddAccountInvalid` | `makeAccount` | ✓ | — | none |
| `AddHostnameInvalid` | `makeHost` | ✓ | — | none |
| `AddDidHostnameCase` | `requireDidHostnameCase` | ✓ | — | none |
| `AddDataDir` | `requireDir` | ✓ | — | none |
| `DidWebUnserved` | `requireServedDid`: a `did:web` no `Host` reaches (`%3A` port, path, trailing dot, upper case) | ✓ | — | none |
| `UnreadableLayout` | `readLayout` Err | ✓ | ✓ | none / lock gen |
| `LegacyLayout` | a legacy directory, naming `upgrade-layout` | ✓ | ✓ | none / lock gen |
| `ListingRefused` | `hostedAccounts` Err | ✓ | ✓ | none / lock gen |
| `AlreadyHosted` | D listed, with no password file | ✓ | ✓ | none / lock gen |
| `HostedPasswordDiffers` | D listed, and `<pw>` does not verify against its credential | ✓ | ✓ | none / lock gen |
| `HostedHandleDiffers` | D listed, `<pw>` verifies, and H is not the stored handle ignoring case | ✓ | ✓ | none / lock gen |
| `HostedCredentialRefused` | D listed with `<pw>` present, and `<a>credential` cannot be read | ✓ | ✓ | none / lock gen |
| `DidCaseCollision` | a listed DID equal to D ignoring case | ✓ | ✓ | none / lock gen |
| `HandleCollision` | a listed handle equal to H ignoring case | ✓ | ✓ | none / lock gen |
| `StagingNotDirectory` | `accounts/`, `.staging/` or `<st>` is not a directory | ✓ | ✓ | none / lock gen |
| `KeyMissing` | no `<key>` | ✓ | ✓ | none / lock gen |
| `KeyRefused` | `readAccountKey` Err | ✓ | — | none |
| `PasswordMissing` | no `<pw>` | ✓ | ✓ | none / lock gen |
| `PasswordRefused` | `readPassword` Err | ✓ | ✓ (Finish) | none / lock gen |
| `GenesisFailed` / `CredentialFailed` | the genesis repository / the credential derivation | ✓ | — | none |
| `AddLock (LockNotTaken _)` | `acquireDataLock` Err | at the lock | — | none |
| `AddLock ChangedUnderLock` | the plan under the lock ≠ the plan before it | — | ✓ | lock gen |
| `AddLock (LockLostBeforeStep _)` | `requireDataLock` Err before a step | — | ✓ | the prefix: A1–A7 |
| `AddLock (StepFailed _ _)` | an apply step's I/O error | — | ✓ | the prefix: A1–A7 |

An unknown `account` sub-verb and an unparsable flag are refused by `main` and `args` before
the verb runs. The key is not re-read under the lock: `secrets/` is not covered by the data
lock, and the plan needs only its presence, which is re-observed.

Success (stdout; no line carries the key, the password, the salt or the derived key):
```
account add: data directory lock: <acquired | taken with --force-lock | reclaimed after 3s with no heartbeat from the previous holder>
account add: added <D> with handle <H>; secrets/accounts/<D>/password was removed, and the next start emits its genesis events
account add: <D> is a did:web identity, so <host> must route to this server (docs/ops/PDS-DEPLOY.md § "Adding an account")
```
Finish (A6 → A8): the second line reads `account add: <D> with handle <H> was already added by
an interrupted run; secrets/accounts/<D>/password was removed`. The third line appears only for
`did:web`; `<host>` is the method-specific id, which `DidWebUnserved` has already confined to a
lower-case host with no port, no path and no trailing dot.

### 9.4 The no-brick table

Each row is a refusal `configure`, `startHosted`, `admitLayout`, `hostedAccounts` or `hostAll`
can raise for one hosted account.

| # | Refusal | For the added account | How |
|---|---|---|---|
| NB1 | not an account directory: no `handle` (`pds/shell/layout.mdk:239-241`) | pre-applied by construction | StageAccount writes `handle` before the commit |
| NB2 | `handle` unreadable (`:243-245`) | by construction, except as root (NB19) | written 0600 by this process |
| NB3 | `handle` not one LF-terminated line (`:246`) | by construction | `makeAccount` admits no CR or LF in H; written `H\n` |
| NB4 | name not a DID, or handle refused, by `makeAccount` (`:247-249`) | pre-applied: `AddAccountInvalid` | the same `makeAccount D H` |
| NB5 | `genesis` missing or undecodable (`:250`) | by construction | `unplanned\n` through fs |
| NB6 | two DIDs equal ignoring case (`accountCollision`, `CaseCollision`, which `refuseCollision` applies to a start's listing) | pre-applied: `DidCaseCollision`, before the lock and under it | `accountCollision` over the listing plus D |
| NB7 | `requireDidHostnameCase` (`pds/serve.mdk:403-412`, at `:1226-1228`) | pre-applied ONLY against the verb's `--hostname` | `data/` does not record serve's `--hostname`. Probe P4: one directory accepted under `pds.test` and refused under `alice.example`. It fires only for a `did:web` whose host equals serve's hostname ignoring case and not exactly; the refusal is before the lock and names its remedy, so it converges without a write |
| NB8 | key missing, wider than 0600, not hex, not a key (`readAccountKey`) | pre-applied: `KeyMissing`, `KeyRefused` | the verb reads the key through the same `readAccountKey`, because it signs the genesis commit with it. A key changed after the add is the operator's action |
| NB9 | `makeServiceSigners` "DID listed twice" | unreachable | directory names are distinct, and an exact D is `AlreadyHosted` |
| NB10 | `loadRepo`: head unreadable or not a CID, blocks unreadable, `repoFromBlocks` fails under (D, key) | by construction | the head and blocks are `repoInit D key`, exported and persisted by `persistSave` |
| NB11 | the sweeps `persistSweepStagedBlocks`, `blobFileSweepStaging` | I/O only, not an admission | a new account has an empty `blocks/.staging` and no `blobs/` |
| NB12 | `planAccountsGenesis` for the account | unreachable | `U` is not open, and `genesisOwed U _ = OwesFrom 1` |
| NB13 | `eventLogPlanRecovery`, G-D8, R7 over heads | directory-level, unchanged by the add | a fresh genesis commit's CID cannot be an existing anchor (probe S2) |
| NB14 | `refuseEntriesFrom`, the lost pointer | directory-level, unchanged | probe S3: the same message before and after the add |
| NB15 | `planCredential` (True, True): credential and password both present | pre-applied by ordering | RemovePassword is the LAST step; only A6 shows it, and Finish clears it |
| NB16 | `planCredential` (False, False) | by construction | the credential is staged before the commit |
| NB17 | `loadCredential`: mode, unreadable, not three lines, bad hex, `credentialFromParts` | by construction | `persistCredential` writes a `makeCredential` record at 0600 |
| NB18 | `accountStore`: blob rows, preferences, sessions | by construction | none of the three exists for a new account |
| NB19 | any "unreadable" refusal (NB2, NB8, NB10, NB17) when the add ran as root | **cannot be pre-applied** | the runtime exposes no owner or uid (`statFile` returns size, isDir, isFile and mtime). The refusal names the path, every account stops (design §5), and `chown` converges it. The deploy procedure runs the verb as the service account and says why |
| NB20 | `hostingAdmit` `DidAlreadyHosted`/`HandleAlreadyHosted` (via `hostAll`) | subsumed by NB6, NB9 and `HandleCollision` | the same exact-DID check and the same lowercase handle comparison (`accountCollision`, `SharedHandle`) |
| NB21 | `admitLayout`: legacy, fresh without `--init`, zero accounts | removed by the add for fresh and zero; legacy pre-applied: `LegacyLayout` | — |
| NB22 | `requireSameAccounts` | not about an account | a start-time race |
| NB23 | the password file: empty, a trailing newline, mode | not a start refusal after the add (the file is gone); for the add itself: `PasswordRefused` / `PasswordMissing` | `passwordOf` strips exactly one trailing LF and refuses empty, so `printf 'pw\n'` and `printf 'pw'` derive the same credential |

### 9.5 Staged entries and open plans

| Row | State before the add | The next start | Why it converges | Evidence |
|---|---|---|---|---|
| AS1 | B holds an open plan (`planned k S`); A complete | B's remaining steps first, then the added C's quartet, even when C < B in DID order | `genesisResumeOrder` puts the one open plan first; C is `U` and owes from 1 against any `n` (M3) | probe P2: B at 5–8, C at 9–12, all `complete`; a second start adds nothing |
| AS2 | a staged entry anchored to another account's head (G3/R1) | recovery decides over every head, C's included; C's fresh head matches no anchor; then the open plan, then C | the heads grow only by a CID that cannot be an anchor | probe S2: recovery "promoted", A's 3–4, C at 5–8 |
| AS3 | a lost or rolled-back pointer (G-D5) | refuses with the same message before and after the add, nothing written but the lock; restoring the pointer serves both | `refuseEntriesFrom` reads only `events/`, which the add does not touch | probe S3 |
| AS4 | two open plans, or G-D2/G-D3/G-D8 damage | refuses as before the add | the inputs are the other accounts' `genesis` files and `events/` | the NB12/NB13 argument |
| AS5 | two adds with no start between | both quartets, in DID order | two `U` rows, no open plan | M2/M3 |

This differs from `upgrade-layout`'s X8 (D-c), which must refuse a staged entry because it
translates `n` into `genesis`. The add writes `unplanned`, which owes the same against any `n`.

**Probes** (outputs trimmed). P1: an interrupted `--init` of D1 (I3 residue), then a create of
D2 over it — the start hosts D2 alone, its quartet at 1–4, `.staging/D1` left; with D2's
password still present the start refuses with the (True, True) message. P1b: a create of D1 over
`.staging/D1` holding an earlier attempt's head, blocks and credential — head and credential
rewritten, one more block file, `.staging` empty after. P2: A complete (n=5), B at G2 with
`planned 1 5`, C added `unplanned` with C < B — entries 1–4 A, 5–8 B, 9–12 C, all `complete`;
a second start adds nothing. P3: a second process against a live holder refused in 408 ms with
the generations unchanged; with `--force-lock` the live server exited 1 about 311 ms after the
forced claim. P4: `did:web:Alice.Example` refused under `--hostname alice.example`, accepted
under `pds.test`, and refused again over the same directory under `alice.example`. S2: A at G3
(`planned 3 3`, `#commit` staged at 3, `.last=2`), C added — recovery promoted, A's 3–4, C at
5–8. S3: a lost pointer refused identically before and after an add. I: a stale lock (the
holder's beat frozen, the process gone), a colliding account planted 1 s into the start's 3 s
wait — the plan under the lock refused it, after 3018 ms, holding `gen.1`.

### 9.6 Where each row is graded

`pds/test/account_add_test.mdk` unless named.

| Row | Test |
|---|---|
| A0 | the flag cases ("a missing flag, a stray argument, …"); each "A0:"/"NB…:" refusal on disk, both trees byte-identical with `.lock` included |
| A1 | "A1/A14: a plan made under the lock …" (pure); "A1: a layout written while a stale lock is waited out …" |
| A2 | the fresh plan; "A2: an add over the residue of an interrupted layout write …" |
| A3 | the zero-account plan; "A3: an add to layout 2 hosting nobody …" |
| A4, A6, A8 | "an interruption after each durable step, then a re-run …" (k = 0 to 4); "A6: finishing an interrupted add …"; the A6 and A8 refusals on disk |
| A9 | "A9: an add beside another DID's staged residue …" |
| A11 | "A11: an add against a holder that is beating …" |
| A5, A7 | argued from the code, power-loss rows: no test. A5 is the rename then `fsync data/accounts/`, A7 the unlink then `fsync secrets/accounts/<D>/`; a test cannot cut the power between them |
| A10 | "A10: staged residue of the DID beside a hosted DID that differs only by case is refused, and the residue is left" |
| A12 | `pds/test/serve_e2e.sh`, the case "force-lock over a live server": the forced add succeeds and says `taken with --force-lock`, the server exits non-zero naming `gen.1` and `gen.2`, and a restart emits the added account's quartet once |
| A13 | `pds/test/serve_e2e.sh`, the third account's add after the server stopped: its output must say `reclaimed after 3s with no heartbeat from the previous holder` |
| A14 | "A14: a colliding account planted while a stale lock is waited out …" (probe I) |
| NB6, NB7, NB8, NB20, NB21, NB23 | the plan, flag and on-disk refusal cases named for them |
| `DidWebUnserved` | "a did:web DID with a port, a path, a trailing dot or an upper-case host is refused, …" (pure); "a did:web DID this server can never serve is refused before its key or password is read, …" (on disk, with no key or password present) |
| NB10, NB16, NB17 | "an add to a fresh directory writes layout 2 and an account the next start loads …" |
| AS1 | `pds/test/store_persistence_test.mdk`, "multi: accounts added by account add follow the complete ones and wait for an open plan (AS1)" |

**Mutation controls.** (1) The handle collision checked case-sensitively: the plan case with
`ALICE.test` beside `alice.test` and its on-disk twin go red. (2) The password removed before
the commit: "the password file is removed last …" and the interruption test go red. (3) The collision checked only before the lock: the A14 test goes red, the add commits. (4)
`sandbox_agreement_test`'s `accountAdd` control goes red (accepted) when `serve`'s policy is
given `FileWrite=secrets/accounts/*`.

## 10. Sequence (5)–(7): `account deactivate`, `activate`, `delete`

`pdsd account deactivate|activate|delete --did D [--force-lock]`, operator-run with the server
stopped, in `account add`'s shape (§9.1: observe, plan purely, refuse with nothing written, take
the lock, observe and plan again, apply with a lock beat before each step). No verb writes
`events/`: every event comes from the next start. Added with milestone MA4. File:line references
are at `55e519b7b`. The probes (PB1–PB5) ran on a `pdsd` built there, over scratch directories
with test-only keys; a tree a verb would leave was composed by hand. The model counts come from
a throwaway script, not kept, in the manner of MA2's.

Row prefixes: SB (served behaviour), SF (the `status` file), DV (`deactivate`), AV (`activate`),
T (`delete` and the tombstone), ST (the start after a verb), NX (no-brick, extended), PB
(probes).

**Verdict.**
- **No row is blocking.** Every crash point of the three verbs and of the start after each has
  a rule that converges, in the model at 1, 2 and 3 accounts (§10.4) and in the rows below.
- **Open-plan-first across kinds is the only guard for a one-step event.** A genesis step that
  loses its turn is caught by "S or S+1", because the foreign quartet moves `n` by four. A
  status or tombstone event is one step: if another account's one-step event takes `S`, the
  open plan reads `n = S+1` as "emitted" and the event is **lost silently** (model:
  2999 histories at 3 accounts, ST13). Its mutation control must use a one-step foreign event.
- **Deleting the last hosted account bricks the next start** (D-f, `pds/serve.mdk:996-998`).
  The verb refuses it (`LastAccount`, NX6).
- **`deactivate`/`activate` must refuse over the account's own open status plan.** Overwriting
  it with a new plan loses or duplicates events (model mutation 7). This narrows the "not
  refused" half of the open-plan hypothesis (§10.7, D-r).
- **The seam has a second call site.** Proxying and `getServiceAuth` address an account through
  `proxyCaller` (`pds/lib/server_core.mdk:1101-1113`), not `address`. The status decision must
  be made there as well (SB5, SB6).
- **The route class alone cannot carry the decision.** `getSession` and `createRecord` are both
  `AuthenticatedRoute`/`BySubject`, and `getRepoStatus` and `getRepo` are both `ByDidParam`. The
  endpoint declaration needs one more attribute, "answers for an inactive account" (§10.1).

### 10.1 Served behaviour: a deactivated account and a deleted DID

Sources were fetched 2026-11-17: the lexicons under `bluesky-social/atproto` `lexicons/com/atproto/`,
the account lifecycle guide (`atproto.com/guides/account-lifecycle`), the account spec
(`atproto.com/specs/account`), and the reference PDS under `packages/pds/src/`. The reference
is cited where a lexicon or the guide is silent. "Today's" answer is the one a hosted, active
account gets at `55e519b7b`. The registry is `pds/lib/handlers.mdk:1157-1180`
(writes), `:2067-2074` (identity), `:2524-2531` (sessions), `:2538-2546` (preferences) and
`:2776-2810` (reads). The well-knowns and `_health` are routed by path. Every class goes through
`address` (`pds/lib/addressing.mdk:79-94`, called at `pds/lib/server_core.mdk:687-694`), except
two routes that go through `proxyCaller`.

`AccountDeactivated` below is `401`, `{"error":"AccountDeactivated","message":"Account is
deactivated"}`; the reference raises it in `auth-verifier.ts` (`AuthRequiredError`, under
`checkDeactivated`). `RepoDeactivated` is `400`, `InvalidRequest` class, as `RepoNotFound` is
(`pds/lib/xrpc.mdk:332-333`).

| Row | Route (policy, class) | Deactivated D | Deleted D | Source |
|---|---|---|---|---|
| SB1 | `repo.createRecord`, `putRecord`, `deleteRecord`, `applyWrites` (Authenticated, BySubject) | `AccountDeactivated`; no handler runs, nothing persisted, no event | `401 InvalidToken`: the token's `sub` is not hosted (`server_core.mdk:367-368`) | reference `repo/{createRecord,putRecord,deleteRecord,applyWrites}.ts`: `findAccount(…, {checkDeactivated: true, checkTakedown: true})`; guide: "`#commit` events should not be emitted" |
| SB2 | `repo.uploadBlob` (AccessOrService, BySubject) | `AccountDeactivated` | `401 InvalidToken`, by session or service token (`:399-400`) | hypothesis; reference `uploadBlob.ts` sets `checkTakedown` only (**unforeseen**) |
| SB3 | `identity.updateHandle` (Authenticated, BySubject) | `AccountDeactivated`; no `#identity` | `401 InvalidToken` | hypothesis; reference `updateHandle.ts` sets `checkTakedown` only (**unforeseen**) |
| SB4 | `app.bsky.actor.getPreferences`, `putPreferences` (Authenticated, BySubject) | `AccountDeactivated` | `401 InvalidToken` | hypothesis; reference `getPreferences.ts` no check, `putPreferences.ts` `checkTakedown` only (**unforeseen**) |
| SB5 | `server.getServiceAuth`, through `classifyServiceAuth` → `proxyCaller` (`server_core.mdk:1528-1550`) | `AccountDeactivated`, decided in `proxyCaller` | `401 InvalidToken` (`:1110-1112`) | hypothesis; reference `getServiceAuth.ts` has no deactivation check (**unforeseen**: the call site, and the divergence) |
| SB6 | any proxied NSID, through `classifyProxy` → `proxyCaller` (`:1176-1203`) | `AccountDeactivated`, decided in `proxyCaller` | `401 InvalidToken` | hypothesis; reference `pipethrough.ts` authorizes without `checkDeactivated` (**unforeseen**) |
| SB7 | `server.createSession` (Public, ByLogin) | `200`, today's body plus `active: false, status: "deactivated"`; the derivation is unchanged (`classifyLogin`/`loginCheckFor`, `:1583-1611`) | `401 AuthenticationRequired "Invalid identifier or password"` after the decoy derivation (`addressing.mdk:169-171`, `server_core.mdk:1606-1611`): byte-identical to an unknown identifier (I5) | `createSession.json` status knownValues `takendown, suspended, deactivated`; reference `createSession.ts` returns `formatAccountStatus` |
| SB8 | `server.refreshSession` (Refresh, BySubject) | `200` with `active: false, status: "deactivated"` | `401 InvalidToken` | `refreshSession.json`: status "Hosting status of the account. If not specified, then assume 'active'."; reference `refreshSession.ts` has no deactivation check |
| SB9 | `server.getSession` (Authenticated, BySubject) | `200 {did, handle, active: false, status: "deactivated"}` | `401 InvalidToken` | `getSession.json` status knownValues `takendown, suspended, deactivated`; reference `getSession.ts` (`includeDeactivated: true`) |
| SB10 | `server.deleteSession` (Refresh, BySubject) | `200`: the logout is let through | `401 InvalidToken` | reference `deleteSession.ts`: `refresh({allowExpired: true})`, no status check (**unforeseen**: the hypothesis refused it) |
| SB11 | `sync.getRepo`, `getLatestCommit`, `getBlob`, `listBlobs`, `sync.getRecord`, `getBlocks` (Public, ByDidParam) | `RepoDeactivated` | `400 RepoNotFound "This server does not host the repository '<did>'"` (`request_fields.mdk:56-58`; probe PB3) | each lexicon lists `RepoDeactivated`; reference `sync/util.ts` `assertRepoAvailability` |
| SB12 | `repo.getRecord`, `listRecords`, `describeRepo` (Public, ByRepoParam) | `RepoDeactivated` | `400 RepoNotFound` | hypothesis. `repo/getRecord.json` lists only `RecordNotFound`; `listRecords.json` and `describeRepo.json` list no errors. Reference: `describeRepo.ts` → `RepoDeactivated`; `getRecord.ts` falls back to the appview; `listRecords.ts` → `InvalidRequest "Could not find repo"` (**unforeseen**) |
| SB13 | `sync.getRepoStatus` (Public, ByDidParam) | `200 {did, active: false, status: "deactivated"}`, no `rev` | `400 RepoNotFound` | `getRepoStatus.json` (`rev` "when `active` is true"; errors `RepoNotFound` only); reference `getRepoStatus.ts`: `assertRepoAvailability(…, true)`, `rev` only if active |
| SB14 | `sync.listRepos` (Public, ServerWide) | the row stays: `{did, head, rev, active: false, status: "deactivated"}` | no row | `listRepos.json` `#repo` requires `did, head, rev`; reference `listRepos.ts` (no filter on `deactivatedAt`); `account-manager/helpers/account.ts` `deleteAccount` removes the rows |
| SB15 | `identity.resolveHandle` (Public, ServerWide) | `200 {did}`: identity is not hosting | `400 HandleNotFound` (`handlers.mdk:1920-1922`) | hypothesis; reference `resolveHandle.ts` `getAccount(handle)` defaults exclude a deactivated account (**unforeseen**) |
| SB16 | `/.well-known/did.json` (ByHost) | `200`, the document, unchanged | `404` (`addressing.mdk:203-209`) | design §7; the reference serves no `did:web` document |
| SB17 | `/.well-known/atproto-did` (ByHost) | `200`, the DID, unchanged | `404` (`addressing.mdk:210-212`) | hypothesis; reference `well-known.ts` `getAccount(handle)` defaults → `404 "User not found"` (**unforeseen**) |
| SB18 | `server.describeServer`, `/xrpc/_health` (ServerWide) | unchanged | unchanged | no account is named |
| SB19 | `sync.subscribeRepos` (ServerWide) | unchanged; carries D's `#account active=false status=deactivated` once | carries D's `#account active=false status=deleted` once; D's past events stay until retention sweeps them (3 days, `pds/lib/event_log_record.mdk:132-133`) | `subscribeRepos.json` `#account` status knownValues include `deactivated` and `deleted`; guide: "The firehose backfill window does not need to be immediately purged of commit events for the repo"; `pds/shell/subscribe.mdk:198`, `:399` read the log and never `Hosting` (probe PB3) |
| SB20 | another account's credential on a Public route to D (`outcomeFor`, `server_core.mdk:653-664`) | as SB11–SB17 | as SB11–SB17 | unchanged |

**Cells the hypothesis did not foresee** (the hypothesis is kept for each unless the row says
otherwise):
1. **SB10:** `deleteSession` is let through. Refusing a logout leaves a session the account
   cannot close. This replaces the hypothesis.
2. **SB5, SB6:** the decision has a second call site, `proxyCaller`.
3. **SB2–SB6, SB15, SB17:** the reference lets a deactivated account upload blobs, read and
   write preferences, mint service auth, proxy and update its handle, and it hides the account
   from handle resolution. It does the first five so that the official client can call
   `activateAccount`, which is MA5 here. With no reactivation over XRPC, none of these serves a
   deactivated client. Refusing is the louder answer, and one rule per declared attribute stays
   one rule. MA5 reconsiders the list when `activateAccount` lands.
4. **SB12:** `RepoDeactivated` is not a declared error of the three `repo.*` lexicons.
   XRPC error names are open, and one answer for every content route is kept.
5. **SB11:** the reference lets the account itself, or an admin, read its own deactivated
   repository (`isAdminOrSelf`). Public routes here do not distinguish callers, so it is refused
   for everyone.
6. **SB14:** `head` and `rev` stay in an inactive row, because the lexicon requires them.
7. **The decision's input.** Policy × addressing does not separate SB9 from SB1 or SB13 from
   SB11. The endpoint declaration gains one attribute: whether the route answers for an
   inactive account. These routes do: `createSession`, `refreshSession`, `deleteSession`,
   `getSession`, `getRepoStatus`, every ServerWide route and both well-knowns.
8. **Stats.** A deactivated account is hosted, so it keeps its `serve: stats account` line
   (`pds/shell/server.mdk:1868-1880`). A tombstone has none.

### 10.2 The `status` file

**Where.** `data/accounts/<D>/status` in a hosted directory, and
`data/accounts/.deleted/<D>/status` in a tombstone.

**Bytes.** These follow the `genesis` convention of §5: ASCII, one line, one LF, canonical
decimal (E8).

| Progress | Exact bytes |
|---|---|
| status `T` owed, not planned | `<T> unplanned\n` |
| step `k` of `T`'s event planned at `S` | `<T> planned <k> <S>\n` |
| `T` announced | `<T> complete\n` |

- `T` is `active` or `deactivated` in a hosted directory, and only `deleted` in a tombstone.
- Steps: `deactivated` 1 (`#account active=false status=deactivated`), `deleted` 1
  (`#account active=false status=deleted`), `active` 2 (`#account active=true`, then the `#sync`
  of the head: the guide calls re-stating the head after reactivation "best practice").
- `k` ranges over those steps, and `S` is at least `eventLogFirstSeq`.

**Decode.**
1. Strip exactly one trailing LF, then refuse a CR or LF in what remains.
2. Split on a single space: `[T, "unplanned"]`, `[T, "complete"]` or `[T, "planned", k, S]`,
   with `canonical k` and `canonical S`.
3. Range-check `T` against the directory kind, `k` against `T`'s steps, and `S`.
4. Anything else is an `Err` that names the file and the bytes.

The properties are §5's: a round trip, one encoding per value, every proper prefix refused.

**Absent means `active complete`.** A hosted directory without the file is active and owes no
status event. No directory at base contradicts this:
- no writer of a `status` file exists in `pds/shell/` or `pds/serve.mdk` (grep `"status`,
  `}status`, `/status` → nothing);
- `hostedAccount` reads only `handle` and `genesis` (`pds/shell/layout.mdk:293-309`);
- probe PB2 shows a base start ignoring a planted `status`.

A tombstone without a `deleted` value (absent, or the hosted value the commit rename carried) has
its progress derived from its `genesis` (T4).

**Owed** (`statusOwed`, the analogue of `genesisOwed`), against the predicted post-recovery `n`:
- `unplanned` → from step 1;
- `complete` → nothing;
- `planned k S`:
  - `n = S` → from `k`;
  - `n = S+1` → `k+1`, or **close** (write `complete`, emit nothing) at the last step;
  - anything else → refuse.

The `n = S` branch also requires no entry numbered `S` (G-D4).

**The verbs' transition** (`T` is the current status and `prog` its progress; absent counts as
`active complete`):

| Current | `deactivate` | `activate` |
|---|---|---|
| `active complete` / absent | `deactivated unplanned` | exit 0, "already active", nothing written |
| `active unplanned` (reactivation not yet announced) | `deactivated complete`: cancels, emits nothing | exit 0, nothing written |
| `deactivated complete` | exit 0, "already deactivated", nothing written | `active unplanned` |
| `deactivated unplanned` | exit 0, nothing written | `active complete`: cancels, emits nothing |
| `T planned k S` | refused: `OpenPlan`, "start the server once and stop it" | refused: `OpenPlan` |

The cancelling rows rest on one fact: `unplanned` means the log's last word for D is the other
status. They never produce an announced state that differs from the one on disk. An open plan
cannot be cancelled that way, because nothing on disk says whether its step was emitted
(mutation 7, §10.4).

**Damage rows** (not crash-reachable). Each is refused before any write, naming the file and the
bytes.

| Row | On disk | Why |
|---|---|---|
| SF-D1 | `status` undecodable (truncated, CRLF, `012`, step 3 of `deactivated`, an extra field) | §5's argument: no crash tears a file written by `replaceDurablyIn` |
| SF-D2 | `deleted …` in a hosted directory | only a tombstone holds `deleted`; the hosted directory was edited by hand |
| SF-D3 | an open plan in two places, in any two of the `genesis`, `status` and tombstone files | G-D1, across kinds |
| SF-D4 | an open status or tombstone plan with predicted `n ≥ S+2`, or `n < S` | G-D2/G-D3. **The "past S" control for status plans uses this row**: crash-only histories never reach it (model mutation 3: 0 failures) |
| SF-D5 | a tombstone with no `deleted` value and no decodable `genesis` | T4 cannot derive it, and only a hand edit removes `genesis` before the verb's T-3 |
| SF-D6 | D both hosted and tombstoned, or a name under `.deleted/` that is not a DID | a hand restore or a hand edit; the rename never leaves two copies |

### 10.3 Write orders and rows

`<a>` = `data/accounts/<D>/`, `<t>` = `data/accounts/.deleted/<D>/`, `<sec>` =
`secrets/accounts/<D>/`, and "fs" = `replaceDurablyIn`. "Next start" means a start that follows
this section: it skips `.deleted` in the hosted listing and reads tombstones (§10.5). The **observation**
of every verb is read-only. It covers:
- `readLayout`;
- `hostedAccounts`, plus the tombstone listing;
- D's `genesis` and `status`;
- whether `<t>` exists, and any tombstone whose DID equals D ignoring case;
- for a hosted D, whether `<a>` is a symbolic link (`accountEntryLinked`: the canonical path of
  `data/accounts/<D>` is not that of `data/accounts/` followed by `<D>`), and for D's own
  tombstone, the same of `<t>` (`tombstoneEntryLinked`);
- whether `events/.staged` exists;
- the number of hosted accounts.

The plan is pure, and its refusals are checked in a fixed order:
1. `UnreadableLayout`, `LegacyLayout`, `ListingRefused`;
2. D not hosted: `Deleted <t>` if tombstoned, else `NotHosted`. The exception is `delete` over
   its own tombstone, which is a resume, and refuses first a `<t>` that is a symbolic link
   (`LinkedTombstone`);
3. `StatusRefused` (SF-D1/SF-D2);
4. `OpenPlan` (D's own open `status` plan; for `delete`, also D's open `genesis` plan);
5. for `delete` only: `LinkedAccount` (`<a>` is a symbolic link, which T-2 would move as a
   link: a relative one then resolves elsewhere or nowhere, and T-4 empties an absolute
   one's target), `StagedEntry` (recovery must run before a directory is removed, R4),
   `LastAccount`, and `TombstoneCollision` (a tombstone that equals D ignoring case but is
   not D's own spelling).

A hosted D whose own `<t>` also exists is not step 5's refusal. The observation lists the
tombstones and checks them against the hosted accounts (SF-D6), so step 1's `ListingRefused`
raises it first, for all three verbs (rendered as the start's own refusal, "one DID cannot be
both hosted and deleted … The next start would refuse this directory too"). Probed on a
built `pdsd` over a hand-composed tree: a hosted `did:web:b.x.test` beside
`.deleted/did:web:b.x.test/` refuses `deactivate` and `delete` this way, and beside
`.deleted/did:web:B.x.test/` refuses `delete` as `TombstoneCollision` while `deactivate`,
which writes no tombstone, succeeds.

The lock, re-observation and `ChangedWhileLocking` are as in §9.1 steps 7–8.

**`deactivate` / `activate`** each make one durable write, DV-W/AV-W: `<a>status` ← the
transition's value (fs: `<a>status.tmp`, fsync, rename, fsync `<a>`).

| Row | Crash after | On disk | Next start | Same verb | The other two verbs | `account add` D |
|---|---|---|---|---|---|---|
| DV0 / AV0 | a refusal, or "already …" (exit 0) before the lock | unchanged, `.lock` included | as before | the same answer | independent | `AlreadyHosted` |
| DV1 / AV1 | the lock, or a refusal under it | plus `.lock/gen.<n+1>` | as before | starts over | independent | `AlreadyHosted` |
| DV2 / AV2 | inside the write, before its rename | plus `<a>status.tmp` | as before (`.tmp` is never read) | redoes the write | as before | `AlreadyHosted` |
| DV3 / AV3 | the rename, before the fsync of `<a>`, then power loss | DV2 or DV4 | as DV2 or DV4 | as DV2 or DV4 | as DV2 or DV4 | `AlreadyHosted` |
| DV4 | the write: `deactivated unplanned` | `<a>` whole, status written | hosts D as an active account is hosted (key read, repository verified, sessions admitted), serves SB, and emits `#account active=false status=deactivated` once, after every genesis quartet (ST rows) | exit 0, "already deactivated" | `activate` → `active complete` (cancel); `delete` → T rows (tombstone `deleted unplanned`; the unannounced deactivation is superseded) | `AlreadyHosted` |
| DV4c | the write: `deactivated complete` (cancelling an unannounced activation) | as DV4 | hosts D deactivated; emits nothing | exit 0 | `activate` → `active unplanned` | `AlreadyHosted` |
| AV4 | the write: `active unplanned` | as DV4 | emits `#account active=true`, then `#sync` of D's head (two steps, ST rows); D serves as active from this start | exit 0, "already active" | `deactivate` → `deactivated complete` (cancel); `delete` → T rows | `AlreadyHosted` |
| AV4c | the write: `active complete` (cancelling an unannounced deactivation) | as DV4 | emits nothing for D's status | exit 0 | `deactivate` → `deactivated unplanned` | `AlreadyHosted` |

**`delete`** (D-r, D-s). The steps are T-1 to T-5.
1. **T-1:** `ensureDirIn accounts accounts/.deleted` (a mkdir and an fsync of `accounts/`).
2. **T-2, the commit:** `rename <a> → <t>`, then `fsync accounts/`, then
   `fsync accounts/.deleted/`. This is §3 step 5's shape.
3. **T-3:** `<t>status` ← `deleted complete\n` if D's `genesis` was `unplanned` (nothing was
   announced, so there is nothing to retract), else `deleted unplanned\n` (fs into `<t>`). It is skipped when `<t>status`
   already decodes as a `deleted` value, because a start may have advanced it.
4. **T-4, content removal:** every entry of `<t>` except `status`, one at a time, in sorted
   order, then `fsync <t>`. Each entry is **unlinked first**. Only an entry that `removeFile`
   refuses (a directory: `EISDIR` on Linux, `EPERM` on macOS) is listed, emptied the same way,
   then `removeDir`ed and its parent fsynced. A symlink is always unlinked and never followed
   (probe PB5). An entry that neither `removeFile` nor `listDir` accepts refuses the step,
   naming it. The depth is bounded by the account layout: `blocks/<2 hex>/<file>`,
   `blocks/.staging/`, and `blobs/` likewise (probe PB4). The removal stays inside D's own
   tree because `<t>` itself is the directory T-2 moved, never a link: step 5's
   `LinkedAccount` refuses a linked `<a>` before T-2, and a resumed delete refuses a `<t>`
   that is a link (`LinkedTombstone`, by `tombstoneEntryLinked`, the same canonical-path
   comparison over `data/accounts/.deleted/`): a `<t>` made into a link by hand after T-2
   would otherwise be emptied, with its target, by T-4. One state is not checked. A link
   whose target leaves the verb's authority (`data/*`) is never reached: the hosted listing's
   read of `<a>handle` through it is refused first, as a panic, by every verb and the start
   alike.
5. **T-5:** `removeFile <sec>key.hex`, then `<sec>password`; a file already absent counts as
   done, and one `removeFile` refuses stops the step naming its path. Then `removeDir <sec>`
   and `fsync secrets/accounts/`. A leftover name refuses, naming it. This is LAST: the key
   signs nothing once the content is gone.

A partial T-4 leaves a subset of `<t>`'s entries. No reader opens any of them; only `status`
and, until T-3, `genesis` are read.

| Row | Crash after | On disk | Next start | `delete` D again | `deactivate`/`activate` D | `account add` D |
|---|---|---|---|---|---|---|
| T0 | a refusal before the lock (including "already deleted", exit 0) | unchanged, `.lock` included | as before | the same answer | independent | as before |
| T1 | the lock, or a refusal under it | plus `.lock/gen.<n+1>` | as before | starts over | independent | as before |
| T2 | T-1 | `accounts/.deleted/` exists (empty, or other tombstones) | as before: `.deleted` is skipped. **At base it refuses: probe PB1, the deletion victim** | redoes T-1 (a no-op) and continues | as before | as before |
| T3 | T-2's rename, before `fsync accounts/`, then power loss | T2 or T4 (E9) | as T2 or T4 | as T2 or T4 | as T2 or T4 | as T2 or T4 |
| T4 | T-2 | `<t>` holds the whole account, with no `deleted` value in its `status`; `<sec>` intact | D is not hosted: no key read (`configure` reads keys only for listed accounts, `pds/serve.mdk:1288-1291`), and tokens and login are refused as in SB. Its progress is **derived** from `<t>genesis`: `complete` → `deleted unplanned` (emits `#account active=false status=deleted` once, writing `<t>status` around the step); `unplanned` → `deleted complete` (emits nothing) | resumes: T-3 (skipped if a start already wrote it), T-4, T-5 | `Deleted <t>` | refused, the new `AccountAddRefusal` constructor naming `<t>` |
| T5 | T-3 | as T4, with `<t>status` explicit | as T4, read off `status` | T-4, T-5 | `Deleted` | refused (tombstone) |
| T6 | inside T-4 | `<t>` holds `status` and some subset of the rest | as T5; nothing else in `<t>` is read | finishes T-4, then T-5 | `Deleted` | refused |
| T7 | T-4 | `<t>` holds `status` only | as T5 | T-5 | `Deleted` | refused |
| T8 | inside T-5 | a subset of `<sec>`'s two files, mode 0600 as before | as T5 (`secrets/` is not read for a tombstone) | finishes T-5 | `Deleted` | refused |
| T9 | T-5 | `<t>status` only; `<sec>` gone | as T5 | exit 0, "already deleted", nothing written | `Deleted` | refused, naming `<t>`; after the operator removes `<t>` by hand, `keygen` and the add start from a new key (`pds/shell/keygen.mdk:126-145`) and the next start emits a new quartet |

No row converges by refusing the start. The secrets window (T4–T8) widens no access: the key,
`credential` and `sessions` keep mode 0600 and move only within the trees whose labels already
admitted them.

**The start after each verb.** These are the ST rows: one status or tombstone event's emission,
at each crash point. Each step is `[p]` (write `planned k S` into `<a>status` or `<t>status`),
`[s]`, `[e]`, `[l]`, `[u]`, and `[c]` after the last step, as in §1.

| Row | Crash after | Next start | Why |
|---|---|---|---|
| ST1 | before `[p]` of step 1 (`T unplanned`) | owes from 1, after the open plan and every genesis quartet, in DID order | nothing was announced |
| ST2 | `[p]` | `n = S`: emit `k` at `S`, first (open plan) | G2 |
| ST3–ST5 | `[s]`, `[e]`, `[l]` | recovery: unanchored, so owed; predicted `n = S+1`; then `k+1` or close | G3–G5 |
| ST6 | `[u]` | `n = S+1`: `k+1`, or close | G6 |
| ST6p | `[u]`, then power loss | the resurrected `.staged` (`seq = S`) is re-promoted idempotently | G6p |
| ST7 | `[u]` of the last step, before `[c]` | **close**: write `complete`, emit nothing | G7; model mutation 5 shows the wedge without it |
| ST8 | `[c]` | nothing | — |
| ST9 | A holds an open genesis plan; B owes a status event | A's remaining steps, then quartets, then B's event | open plan first |
| ST10 | B holds an open status plan; A (< B) owes a quartet | B's step, then A's quartet | M3 across kinds |
| ST11 | a tombstone holds an open plan; others owe anything | the tombstone's step first | the plan lives in `<t>status`, and the open-plan count includes tombstones |
| ST12 | D added and deactivated before any start (`genesis unplanned`, `status deactivated unplanned`) | D's quartet, then `#account active=false status=deactivated` | genesis before status: the final announced state is the one on disk (mutation 6 announces `active` last) |
| ST13 | B open at `deactivated planned 1 S`, `n = S`; A owes a one-step status event | B first | without it A takes `S`, B reads `n = S+1` as emitted, and B's event is **lost** with no refusal (mutation 2) |
| ST14 | a runtime write's `#commit` for D staged, then a verb on D | `deactivate`/`activate`: recovery promotes it before D's status event. `delete`: refused (`StagedEntry`) | R3/R4: removing the directory would orphan an entry whose file may already be beside the pointer (mutation 9) |

### 10.4 The extended model

The model has these atomic writes: genesis, status and tombstone plan writes, `[s]`, `[e]`,
`[l]`, `[u]`, close, a runtime write (stage, head, `[e]`, `[l]`, `[u]`), and `delete`'s commit
rename and T-3 as two writes.
- It crashes between any two writes, with the power-loss variant for the last unbarriered
  unlink.
- Between starts it runs the verbs: `add` (any DID of the pool, in any order), `deactivate`,
  `activate` and `delete`, each refusing as §10.3 says. At most 3 status verbs, 4 starts,
  2 crashes and 1 runtime write are allowed.
- At each completed start it checks:
  - the sequence is contiguous, and no number is written twice;
  - each hosted or tombstoned account has genesis steps 1–4 exactly once, or none when it was
    deleted unannounced;
  - the last `#account` per DID equals the status on disk;
  - no `#account` value repeats back to back;
  - a reactivation is followed by a `#sync`;
  - a persisted write is announced exactly once;
  - a crash-only history never refuses.

"Starts" counts every start executed, crashed ones included. The "Grades" column names the row
that grades each mutation.

| Rule or mutation | 1 account | 2 accounts | 3 accounts | Grades |
|---|---|---|---|---|
| **rule**: open plan first across kinds, `S`/`S+1`, close, genesis before status | 775 starts, **0 failures** | 52251, **0** | 1336883, **0** | — |
| 2. open-first only for genesis plans | 775, 0 | 55505, 3030 (391 n∉{S,S+1}, 2526 two open plans, **107 lost status events**, 6 missing `#sync`) | 1479020, 138062 (**2999 lost**) | ST13, ST10 |
| 3. "past S" for status/tombstone plans | 775, 0 | 52251, 0 | 1336883, 0 (invisible) | **SF-D4** (damage row) |
| 2+3 together | 775, 0 | 55505, 2778 (**234 lost**) | 1479020, 128284 (**9340 lost**) | ST13 |
| 5. last step resolved without close | 781, 5 refused | 55342, 2993 refused | 1463915, 125061 refused | ST7 |
| 6. status events before genesis quartets | 926, 274 | 66055, 21447 | 1625914, 549818 (414890 announce the wrong final state) | ST12 |
| 7. `deactivate`/`activate` overwrite their own open plan | 998, 164 | 57525, 3982 (368 lost, 3078 duplicated) | 1407410, 53295 | DV/AV refusal `OpenPlan` |
| 8. `delete` over its own open plan | 775, 0 | 57598, 5347 (5114 partial quartets) | 1484990, 148095 | T0 `OpenPlan` |
| 9. `delete` with `events/.staged` present | 775, 0 | 60842, 468 refused (`refuseEntriesFrom`, a wedge) | 1623438, 11340 refused | ST14 |
| 10. `delete` of the last hosted account allowed | 967, 192 refused (D-f) | 55391, 3140 | 1355549, 18666 | NX6 |
| 11. a never-announced tombstone owes the event | 775, 0 | 53687, 4112 | 1394402, 171351 | T4 (derivation), T-3 |

At 2 accounts, crash depth 3 explores 74478 starts with 0 failures (depth 2: 52251). The model
does not cover content removal, keys, handles or a re-add after a tombstone is removed. Those
are T rows argued from the code and graded on disk (§10.8).

### 10.5 No-brick, extended

The table lists each refusal a start can raise (`configure`, `admitLayout`, `hostedAccounts`,
`startHosted`, `startInit`, `hostAll`, genesis and status planning) against each verb's
successful result. The start's new reads (the `status` decode, the tombstone listing and
derivation) are included.

| # | Refusal | After `deactivate`/`activate` | After `delete` |
|---|---|---|---|
| NX1 | NB1–NB5, NB10, NB16–NB18: D's directory admission and load | by construction: only `<a>status` changes, and D is loaded as before | by construction: D is no longer listed |
| NX2 | `.deleted` read as an account directory (`layout.mdk:277-299`, "not an account directory") | n/a | **by construction once the skip set gains `.deleted`**; at base it refuses: PB1, the victim |
| NX3 | the `status` decode (SF-D1, SF-D2) | by construction: written by fs from an encoded value | by construction: T-3 writes by fs; the rename carries a hosted value, which T4 reads as "derive" |
| NX4 | two open plans (SF-D3, G-D1) | pre-applied: a verb never writes an open plan, and refuses over its own (`OpenPlan`), so the count cannot rise | the same; T-3 writes `unplanned` or `complete` |
| NX5 | an open plan's `n` (G-D2, G-D3, G-D4, SF-D4) | directory-level, unchanged: the verbs do not touch `events/` | the same |
| NX6 | D-f: a layout-2 directory hosting nobody (`pds/serve.mdk:996-998`) | n/a: a deactivated account is hosted | **pre-applied**: `LastAccount` (mutation 10). `--init` over a directory whose only residue is tombstones is admitted as zero hosted (I2), and `startInit` (`pds/serve.mdk:1198-1237`) must plan the tombstones' owed events too |
| NX7 | NB6, NB20: case and handle collisions | unchanged: the handle is not touched | removes D's handle; its handle becomes free. A tombstone equal to a new DID ignoring case is refused by `add` (`AddTombstoned`, in any spelling) and by `serve --init` (`refuseInitTombstone`), both through `shell.layout`'s `sameDidIn`, and, when it differs from D only by case, by `delete` (`TombstoneCollision`) |
| NX8 | NB7: `requireDidHostnameCase` (`pds/serve.mdk:1282-1287`) | unchanged | not evaluated for a tombstone |
| NX9 | NB8: the key read | unchanged: a deactivated account's key is still read | by construction: tombstones are not listed, so no key is read (`pds/serve.mdk:1288-1291`) |
| NX10 | NB9, NB20: `hostAll` `DidAlreadyHosted` | unchanged | unreachable |
| NX11 | the recovery plan (R7, G-D8) and `refuseEntriesFrom` | directory-level, unchanged | pre-applied: `StagedEntry` means the plan has no staged input that names D (R3/R4, mutation 9) |
| NX12 | the tombstone derivation (SF-D5, SF-D6) | n/a | by construction: T-3 precedes T-4, so `genesis` outlives every state without a `deleted` value, and T-2 is one rename of a directory. **Pre-applied** for a linked `<a>`: `LinkedAccount` refuses it before T-2, since a moved relative link would leave a `<t>` no reader can open |
| NX13 | `requireSameAccounts` | not about an account | not about an account |
| NX14 | the session secret, `token.hex`, the lock | unchanged | unchanged |
| NX15 | NB19, root-owned files | as NB19: run the verb as the service account | the same; a root-owned `<t>` stops T-4 with a refusal that names the entry, and `chown` converges it |

### 10.6 Probes at base

Outputs are trimmed. Each tree is A = `did:web:a.spike.test` and B = `did:web:b.spike.test`, both
added by `account add`, followed by one start that emitted A at 1–4 and B at 5–8.

- **PB1 (the deletion victim).** `accounts/B` was moved to `accounts/.deleted/B`. The start
  exits 1 with
  `serve: data/accounts/.deleted/ is not an account directory: it has no `handle` file. …`.
  `data/` is byte-identical with the lock aside, and the lock generations are unchanged (`gen.2`).
  An empty `accounts/.deleted/` gets the same refusal and exit code.
- **PB2.** `accounts/B/status` = `deactivated unplanned\n`. The start serves `accounts=2`.
  `getRepoStatus?did=B` answers `200 {"did":"did:web:b.spike.test","active":true,"rev":…}` and
  `getLatestCommit` answers `200`. The firehose from 0 holds 8 events, and the file is left
  byte-identical. The base start ignores the file.
- **PB3 (an event for a DID that is not hosted, through a composed log).**
  - Composed: `accounts/B` removed, entries 5–8 removed, `.last` = 4, and B's seq-5
    `#identity` entry copied into `events/.staged`.
  - The start reports `event log recovery: promoted`.
  - The firehose from 0 holds `event 1–4 … a.spike.test`, then
    `event 5 #identity did:web:b.spike.test`.
  - `getRepoStatus?did=B` answers `400 {"error":"RepoNotFound",…}`.
  - A second start adds nothing (5 events).

  Nothing on the start or the stream path reads the log by hosted DID. A tombstone's event
  passes through as any other does.
- **PB4.** The account directory after a start holds `blocks/`, `blocks/.staging/`,
  `blocks/<2 hex>/<file>`, `credential`, `genesis`, `handle` and `head`. `blobs/`,
  `preferences` and `sessions` appear once they are written. This bounds T-4's depth at 3.
- **PB5 (removal and symlinks).** A program built at base, under a `t/*` grant, with
  `t/link → outside/` and `t/realdir/f`:
  - `isDir t/link` → `Err t/link is outside the granted authority ["t/*"]`;
  - `removeFile t/realdir` → `Err Is a directory`;
  - `removeFile t/link` → `Ok ()`;
  - `outside/precious` is still present.

  `statFile` follows symlinks (`runtime/medaka_rt.c:4161-4172`), and `removeFile` is `unlink(2)`
  confined in entry mode (`:3797-3803`, `:3306-3344`). So unlink-first never follows a link, and
  a stat through a link that leaves the grant is refused.

### 10.7 Verdict on the hypotheses

The five hypotheses this section was written to test, each confirmed or replaced:

- **One served answer per route for a non-active account, decided at the seam (D-t): confirmed,
  with one replacement and three precisions.** The replacement: `deleteSession` is let through
  (SB10). The precisions:
  - the decision has a second call site, `proxyCaller` (SB5, SB6);
  - its input is the endpoint declaration plus one attribute, not the class alone (§10.1, cell 7);
  - the error names are `AccountDeactivated` (`401`) for gated routes and `RepoDeactivated`
    (`400`) for content.
- **A deleted account leaves a tombstone and is not hosted (D-s): confirmed, with precisions.**
  - The commit is `rename <a> → <t>` (T-2).
  - The tombstone's `status` holds the delete event's progress. Until T-3, that progress is
    derived from the tombstone's `genesis` (T4).
  - Content removal keeps `status`, unlinks first and never follows a link (PB5).
  - The skip set gains `.deleted` (PB1, the victim).
  - `delete` and `add` also refuse a tombstone equal to D ignoring case.
- **Status progress follows the genesis pattern and joins the one-open-plan rule (D-p, D-q):
  confirmed.**
  - The file is in §10.2, and absent means `active complete`.
  - The owed order is the one open plan of any kind (genesis, status or tombstone), then genesis
    quartets in DID order, then status and tombstone events in DID order.
  - The model: 0 failures at 1, 2 and 3 accounts. Status-before-genesis announces the wrong final
    state (mutation 6). Without open-first, events are lost (mutation 2).
- **`delete` is refused over an open plan, and `deactivate`/`activate` are not (D-r): replaced
  in its second half.**
  - `delete` is refused over D's own open genesis or status plan (mutation 8).
  - `deactivate` and `activate` are refused over D's **own open status plan** too (mutation 7).
    They are not refused over a genesis plan or over another account's plan.
  - `delete` of B while A holds an open plan is not refused. A's plan is resolved first, and B's
    tombstone owes `unplanned`, which owes the same against any `n` (ST9, ST11).
- **Deleting an account that was never started emits nothing (D-s): confirmed.** T-3 writes
  `deleted complete` for `genesis unplanned`. Without that, 4112 histories at 2 accounts
  announce a DID that was never announced (mutation 11).

### 10.8 Where each row is graded

The test modules named here are the ones the rest of this milestone adds or extends.

| Rows | Test |
|---|---|
| SB1–SB20 | `pds/test/account_isolation_test.mdk` / `pds/test/hosting_test.mdk`: one `test` per row against a `Hosting` with A active and B deactivated, plus the unknown-DID twin for each "Deleted" cell; `pds/test/serve_e2e.sh` "an account stops being hosted" scenarios 1 and 3 through the binary |
| SF (encoding, decode, `statusOwed`, SF-D1–SF-D6) | the new `status_progress_test` (pure); SF-D1, SF-D3, SF-D4, SF-D6 also as on-disk refusals in `pds/test/store_persistence_test.mdk`, byte-identical |
| DV0–DV4c, AV0–AV4c | the new `account_status_test`: the transition table (pure, by constructor), every refusal on disk byte-identical, and an interruption after the write. DV3/AV3 are argued power-loss rows |
| T0–T9 | the new `account_status_test`: an interruption after each of T-1 to T-5, then each row's next action; a planted symlink in `<a>` whose target survives; the `account add` refusal in `pds/test/account_add_test.mdk`. T3 is an argued power-loss row |
| ST1–ST14 | `pds/test/store_persistence_test.mdk` routes built like `windBack`; `statusOwed` and the order in the new `status_progress_test`; ST13 is the open-first control with a one-step foreign event |
| NX1–NX15 | the new `account_status_test` for the pre-applied refusals (`OpenPlan`, `StagedEntry`, `LastAccount`, `TombstoneCollision`); the store_persistence routes for the by-construction rows; NX2 is the deletion-victim check (PB1 refuses at `55e519b7b`; the same tree is hosted once the skip set gains `.deleted`) |
| PB3 | `pds/test/serve_e2e.sh` scenario 3: the deleted event, through the firehose, for a DID no longer hosted |

**Mutation controls.** Each control's red output is recorded with the test that grades it.
1. Open-first dropped for status plans: ST13, which loses the event. ST10 refuses it.
2. "Past S" for status plans: SF-D4.
3. A status plan resolved without its close: ST7.
4. `delete` without the staged-entry refusal: ST14.
5. `deactivate` overwriting its own open plan: the DV `OpenPlan` case.
6. `delete` of the last account: NX6.
7. A never-announced tombstone owing its event: T4 with `genesis unplanned`.

## Tests this matrix demands

**Pure, in `pds/test/genesis_progress_test.mdk`:**
- `genesisOwed`: G1, G1u, G2, G3/G4/G5 (after prediction), G6, G7 (`OwesClose`), G8; the
  damage rows G-D2 (`n = S+2`, `n = S+4`) and G-D3 (`n = S−1`).
- `genesisResumeOrder`: M2/M3 (the open plan first whatever the input order), G-D1 (two open
  → `Err`), all `U`/`C` (order unchanged).
- `genesisFromLegacyLog`: n = 1..5 and 1000 (D-e).
- Encode/decode: every row of §5's table as exact bytes; `prop` round trip; `prop`
  one-encoding-per-value; each proper prefix of each valid encoding is `Err`; `012`, `+3`,
  `-0`, `planned 5 1`, `planned 0 1`, `planned 1 0`, CRLF, two spaces, trailing space → `Err`.
- `eventLogEntryOwed` (in `event_log_test`): R1, R2, R4, R5 over string heads.
- Recovery prediction: `staged.seq + 1`, and the G-D8 guard as a pure function.

**On disk, as `store_persistence` routes over scratch directories:** two or three accounts
under `accounts/`, one `events/`, separate processes. Each crash point is built the way the
existing `windBack` builds it: truncate or plant the files that row lists, then run the
"start" route.
- **G-route**: one account at each of G1–G8 and G6p (a planted `.staged` equal to the last
  entry) must reach the reference log byte for byte; a second start adds nothing.
- **M3-route** (D-d's case): B alone at G2 with `P 2 S`, then A added with `U` → B's steps 2–4
  precede A's quartet, each exactly once, sequence contiguous.
- **M4-route**: three accounts plus an added fourth; B staged at step 3 anchored to its head.
- **G-D-routes**: G-D1, G-D2, G-D4, G-D6, G-D7, G-D8 each refuse **and** leave the directory
  byte-identical, including no credential and no session secret written (the D-i coupling).
- **R-routes**: R1 (anchor = the second account's head), R2, R3, R9 (B's directory
  byte-compared).
- **I-routes** (`--init`): I1, I2, I3, I5, I6, each followed by the next
  `serve`/`--init` outcome in the row. I0 is byte-identical.
- **UP-routes** (`upgrade-layout`): an interruption after each of U1–U12 then a re-run, all
  reaching one tree; X1–X10, each byte-identical; and an old-binary start after U1 (the layout-1
  `pdsd`, in the rehearsal) refusing with no write.

**The three mutation controls** (record the red output of each):
1. **"past S" instead of "S or S+1"**: graded by **G-D2** (pure, `n = S+2` must be `Err`; the
   mutation answers `OwesFrom (k+1)`) and its route. It is *not* graded by any crash row: the
   model shows the mutation is invisible there (0 failures).
2. **Dropping open-plan-first**: graded by **M3** (pure `genesisResumeOrder` with
   `[(A, U), (B, P 2 S)]` must put B first; the route shows B's `#account` at S, not A's
   `#identity`). With S/S+1 kept, the mutation turns M3 into a refusal; with "past S" too, it
   turns into a lost step.
3. **Recovery that owes only the first head**: graded by **R1**. The anchor is the head of the
   account that is SECOND in DID order; the mutation discards it, and the `EVENTAFTER` count
   is 0, not 1. R5 alone would stay green under the mutation.

Recommended fourth control: **"planned 4 S" without writing `complete`** (G7). Pure: the
mutation answers `OwesNothing` where `OwesClose` is required. Route: a third start after
another account's quartet refuses.

## Decisions

The letters cited by source comments and test labels. Each is a rule the implementation holds.

| # | Rule |
|---|---|
| D-a | A fresh install stays possible: `serve --init --did D --handle H` on a fresh data directory creates layout 2 with that one account. Without `--init`, `--did`/`--handle` are refused, naming the account directory and the PDS-DEPLOY upgrade section. |
| D-b | `keygen --key` writes `secrets/accounts/<did>/key.hex` and takes `--did` and `--handle`. |
| D-c | The upgrade is an operator-run offline verb, `pds upgrade-layout --did D --handle H`: it takes the data lock, refuses a staged event-log entry, is resumable after a crash at any step, and writes `layout` last. |
| D-d | Genesis resume: at most one account holds an open plan; a start resolves that account before any other account's step; the log's next sequence must then be `S` or `S+1`, and anything else refuses the start (§2.2 M3, confirmed by the model). |
| D-e | The upgrade translates a layout-1 log exactly: next sequence `n <= 4` becomes step `n` planned at `n`; `n > 4` becomes complete. |
| D-f | `serve` refuses a layout-2 directory with no hosted account, naming `--init`. |
| D-g | `maxServerBlobBytes` is 268435456 (256 MiB, half of `MemoryMax=512M`), graded in `admitBlob` beside the per-account cap; a server already over budget at startup serves, logs one line, and refuses every upload. |
| D-h | The in-tree rehearsal runs on a copy of a directory built by the layout-1 binary; a live-copy rehearsal and the live upgrade are the operator's. |
| D-i | Startup over N accounts reads and admits every supplied secret and plans every account's recovery and genesis before any generated secret, credential or log write for any account. |
| D-j | Accounts load in ascending DID order, with a lock beat between accounts. |
| D-k | An account directory holds six entries: `head`, `blocks/`, `blobs/`, `credential`, `preferences`, `sessions` (plus `*.tmp` residue of an interrupted replace). |
| D-l | `serve` refuses any non-fresh directory without a `layout` file, not only one with a top-level `head`. Fresh holds nothing but `.lock` (and `layout.tmp`). |
| D-m | A `genesis` file is meaningful only against the log it was planned on; importing a directory resets it to `unplanned` (a rule for the later delete/import work). |
| D-n | The stats server line keeps `active= unframed= subscriptions=` and gains `accounts=N`; `rev= blocks= blobs=` move to one `serve: stats account did=<did> ...` line per account. |
| D-o | `upgrade-layout` refuses a directory with no `credential` or with `secrets/password` present. |
| D-p | A hosted account's `status` file is one line: `<status> unplanned`, `planned <k> <S>` or `complete`, with `<status>` `active` or `deactivated`; an absent file is `active complete`. A tombstone's holds `deleted …` (§10.2). |
| D-q | One order for every owed event. The start emits the one open plan first, of any kind (genesis, status or tombstone). Then it emits the genesis quartets in DID order, then the status and tombstone events in DID order. At most one open plan exists across all three kinds (§10.3, §10.4). |
| D-r | No offline verb writes `events/` or an open plan. `deactivate`, `activate` and `delete` refuse over D's own open status plan. `delete` also refuses over D's open genesis plan, over a staged event-log entry, and over the last hosted account (§10.3, §10.5). |
| D-s | `delete` follows a fixed order. It commits with one `rename` into `accounts/.deleted/<did>`, then writes the tombstone's `status`. It then removes the content, unlinking each entry first and never following a link. The key and password files go last. An account whose `genesis` was `unplanned` gets a tombstone already `deleted complete`, and no event. Until the tombstone holds a `deleted` value, its progress is derived from its `genesis`. Nothing but the operator removes a tombstone (§10.3 T rows). |
| D-t | A non-active account's answer is decided once, from the endpoint's declaration, in both places a request is addressed to an account: `address` and `proxyCaller` (§10.1). |
