# Multi-account PDS: the crash matrix (MA2)

**Status:** Landed with MA2.

The row IDs below (G*, M*, R*, E*, UP*, X*, §9's A*, NB*, AS*, §10's SB*, SF*, DV*, AV*, T*, ST*, NX*, §11's BK*, RS*, RA*, NR*, and §12's UG*, VN*, PL*, LT*, CC*) are cited by source comments and test labels. The decision letters (D-a to D-z) are defined in "Decisions" at the end.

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
| G-D1 | two accounts with `P` (e.g. one copied in with its progress, which an import never does, D-w) | refuse, naming both files | `genesisResumeOrder` → `Err`. No order is safe: whichever runs first appends at the other's `S` |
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
   `ensureDirIn … <st>`. An existing `<st>` from an interrupted run is removed first and built
   again.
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
| I3 | inside step 3 or 4 (any subset of `<st>` files, `*.tmp` residue) | `layout`, `accounts/.staging/D/…` | D-f refusal (staging is not hosted) | removes `<st>`, builds it again (new TID, new salt), commits | nothing published; nothing from attempt 1 is carried |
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
| UP1 | U1 (or during: the rename is atomic) | D-l refuse (no `layout`, not fresh) | refuses at the key read, no writes, until the operator restores `secrets/key.hex` from the backup: the layout-1 binary then serves (§12.5, P6 F1), and the verb's re-run refuses `KeyAtBothPaths` until one copy is removed | U1 done (new key, no old key) → U2… | — |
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
- **MA4:** apply recovery before deleting an account directory (R4). An imported directory's
  `genesis` is written `complete\n` and its `status` `<T> unplanned\n`, where `T` is the bundle's
  status value, so the next start announces it as an activation does and never emits a creation
  `#commit` for it (D-w, §11.3; this replaces D-m's reset to `unplanned`).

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
     `<st>`, each a mkdir plus an fsync of the parent, an existing `<st>` removed before its
     `ensureDirIn`; then into `<st>`: `handle` (fs), `genesis`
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
| A4 | inside StageAccount (any subset of `<st>` files, `*.tmp`, block residue) | `<st>` partial; `<pw>` present | `hostedAccounts` skips `.staging`: zero hosted → D-f; otherwise the others serve (probe P1) | removes `<st>`, whoever left it (an add, `--init` or an import), and builds it again: `handle`, `genesis`, `head` and `credential` (new TID, new salt), commits (probe P1b, at the time a reuse: head and credential rewritten, the old blocks left unreachable) | builds `.staging/D2` and commits it; `.staging/D` stays as residue (I8) | zero hosted → proceeds with its own DID; otherwise "already hosts" | nothing is published before the rename, and nothing an earlier attempt staged is published after it (I3) |
| A5 | the rename, before `fsync data/accounts`, then power loss | A4 or A6 (the rename is atomic) | as A4 or A6 | as A4 or A6 | as A4 or A6 | as A4 or A6 | E9 |
| A6 | CommitAccount | `<a>` complete with `genesis` `unplanned`; **`<pw>` still present** | refuses: `planCredential` (True, True), "delete secrets/accounts/D/password now that the credential holds it"; it names its own remedy | **Finish**: D is listed and `<pw>` verifies against `<a>credential` → RemovePassword only, then the success lines. A password that does not verify → `HostedPasswordDiffers` (never delete a password the operator wrote since); an H other than the stored handle → `HostedHandleDiffers`, the password kept | D2 proceeds; the start still refuses on D's password until D is finished | refuses: "already hosts" | the account is committed and its quartet is owed by the general rule (F5); Finish or a hand `rm` both reach A8 |
| A7 | the unlink, before the fsync of `secrets/accounts/<D>/` | A6 or A8 (a power cut may undo the unlink) | as A6 or A8 | as A6 or A8 | as A6 or A8 | refuses | only an unbarriered unlink can be undone, which is why the fsync follows it |
| A8 | RemovePassword | `<a>` complete, no `<pw>` | hosts D and emits its quartet after any open plan (probes P1, P2) | `AlreadyHosted` | proceeds | refuses | finished |

**Interrupted add of another DID (cf. I8).**

| Row | State | Next | Why |
|---|---|---|---|
| A9 | `.staging/D1` residue (an add or `--init` of D1 cut at A4), then `account add D2` | D2 is staged and committed beside it; `.staging/D1` stays; a start hosts only the committed accounts | the verb touches only `.staging/<its DID>`, and listings skip `.staging`. There is no recursive remove in the runtime (E11), and the verb sweeps no other DID's residue, so residue is documented and not swept. A later add of D1 removes it and builds anew (A4). The residue holds a `credential` (a PBKDF2 verifier, mode 0600, under `data/`) that nothing removes until then: low severity |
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
  (`#account active=false status=deleted`), `active` 3 (`#account active=true`, then
  `#identity`, then the `#sync` of the head: the guide calls re-stating the head after
  reactivation "best practice", and the reference's `sequenceAccountActivation` emits the three;
  amended by D-y, §11.5).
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
| `active unplanned` (reactivation or import not yet announced) | refused: `Unannounced`, "start the server once and stop it" (D-z) | exit 0, nothing written |
| `deactivated complete` | exit 0, "already deactivated", nothing written | `active unplanned` |
| `deactivated unplanned` | exit 0, nothing written | refused: `Unannounced` (D-z) |
| `T planned k S` | refused: `OpenPlan`, "start the server once and stop it" | refused: `OpenPlan` |

An open plan cannot be overwritten, because nothing on disk says whether its step was emitted
(mutation 7, §10.4). As landed with MA4, the two `unplanned` rows cancelled the announcement
(`deactivated complete`, `active complete`) on the premise that `unplanned` means the log's last
word for D is the other status. An import writes `<T> unplanned` for an account this log may
never have announced, so the premise fails, and the verb cannot tell the two cases apart. D-z
replaces the cancels with a refusal (§11.5, §11.6 mutation 7).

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
| DV4 | the write: `deactivated unplanned` | `<a>` whole, status written | hosts D as an active account is hosted (key read, repository verified, sessions admitted), serves SB, and emits `#account active=false status=deactivated` once, after every genesis quartet (ST rows) | exit 0, "already deactivated" | `activate` → refused, `Unannounced` (D-z); `delete` → T rows (tombstone `deleted unplanned`; the unannounced deactivation is superseded) | `AlreadyHosted` |
| DV4c | removed by D-z: `deactivate` over an unannounced activation is refused | — | — | — | — | — |
| AV4 | the write: `active unplanned` | as DV4 | emits `#account active=true`, then `#identity`, then `#sync` of D's head (three steps, D-y; ST and RA rows); D serves as active from this start | exit 0, "already active" | `deactivate` → refused, `Unannounced` (D-z); `delete` → T rows | `AlreadyHosted` |
| AV4c | removed by D-z: `activate` over an unannounced deactivation is refused | — | — | — | — | — |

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

## 11. Sequence (8)–(9): `account export`, `account import`

`pdsd account export --did D [--force-lock]` and `pdsd account import --did D --hostname X
[--force-lock]`, operator-run with the server stopped, in `account add`'s shape (§9.1: observe,
plan purely, refuse with nothing written, take the lock, observe and plan again, apply with a lock
beat before each step). Neither verb writes `events/`; every event comes from the next start.
Added with milestone MA4b. The rows are the spec; a file:line reference below is a pointer that
drifts, and the function it names is what to read. The probes (PR-1 to PR-7) ran on a `pdsd`
that had neither verb, over scratch directories with test-only keys, and every tree a verb
would leave was composed by hand. The model counts come from a throwaway script, not kept, in the
manner of §10.4's.

`<a>` = `data/accounts/<D>/`, `<st>` = `data/accounts/.staging/<D>/`, `<sec>` =
`secrets/accounts/<D>/`, `<b>` = `exports/<D>/`, `<sb>` = `exports/.staging/<D>/`, and "fs" =
`replaceDurablyIn` (tmp at mode 0600, fsync, rename, fsync of the parent;
`pds/shell/datadir.mdk:69-78`).

Row prefixes: BK (`export`), RS (`import`), RA (the start after an import), NR (no-brick for
import), PR (probes).

**Verdict.**
- **No row is blocking.** Every crash point of both verbs, and of the start that announces an
  import, has a rule that converges: in the model at 1, 2 and 3 accounts (§11.6) and in the rows
  below.
- **D-m is replaced (D-w).** An import writes `genesis` `complete` and `status` `<T> unplanned`,
  where `T` is the bundle's status value. The bundle's genesis and status *progress* are
  discarded. D-m's literal reset turns the next start's quartet into a creation `#commit` for a
  repository with history: `since` null, every record an op, and past 200 ops `tooBig` with every
  block still in the CAR (PR-2: 20 records → 20 ops in 2999 bytes; 250 records → `tooBig`, 0 ops,
  51817 bytes).
- **Activation is three steps (D-y):** `#account active=true`, `#identity`, then the `#sync` of
  the head. Without the `#identity`, an imported account's first `#sync` names a DID this log never
  identified (PR-6: `#account` at 5 and `#sync` at 6, no `#identity`; model mutation 5).
- **MA4's cancel transitions do not survive an import (D-z).** `activate` over `deactivated
  unplanned` writes `active complete` and emits nothing, on the premise that the log's last word
  for D is `active`. After an import that premise is false: the log's last word is nothing (or
  another host's, or `deleted`). An imported deactivated bundle activated before any start would
  then serve as active with nothing announced. `deactivate` and `activate` therefore refuse over
  an unannounced status, as they already refuse over an open plan (model mutation 7).
- **The key goes first, and by fs (D-x).** A key written after the commit leaves a hosted account
  without a key, which refuses every start until the operator acts (model mutation 2). A key
  written by a bare `writeFileMode` can be torn by a crash, and a resumed import would then read
  it as a different key and refuse to overwrite it.
- **The staged-entry refusal is invisible to crash-only histories.** With `delete`'s own refusal
  (D-r), no crash-only history leaves a staged entry anchored to a head an import can bring back
  (model mutation 4: 0 failures). The refusal stays, because a directory removed by hand while
  an entry was staged (R3) is a state an operator reaches. Its mutation control must start from
  that damage row (model mutations 8 and 9).
- **The import admits the bundle with the start's loaders and `account add`'s predicates (D-v),
  and pre-applies three refusals the next start does not make:** a blob over the per-blob cap
  (`blobFileWrite` refuses to persist one, so the stager would fail half-way), and the per-account
  and server blob budgets (a start over budget serves and refuses uploads, D-g; an operator verb
  that would arrive there is refused loudly instead).

### 11.1 The bundle

The bundle is the deployment's own layout, restricted to one account (D-u):

| Path under `<b>` | Written by `export` with | Mode | Notes |
|---|---|---|---|
| `data/accounts/D/handle` | `writeHandle` (fs) | 0600 | `pds/shell/layout.mdk:725-732` |
| `data/accounts/D/genesis` | `writeGenesisProgress` (fs), the value `readGenesisProgress` admitted | 0600 | re-encoded, so a bundle never holds bytes the source would refuse; the import discards it (D-w) |
| `data/accounts/D/status` | `writeStatusProgress` (fs), only when the source has one | 0600 | the import reads only its status value `T` |
| `data/accounts/D/head`, `blocks/` | `persistSave` (`pds/shell/persist.mdk:118-124`) | `head` 0600; block bytes follow the umask | blocks first, then `head`; `blocks/.staging/` is created empty |
| `data/accounts/D/blobs/` | `blobFileWrite` (`pds/shell/blobfile.mdk:186`) | `.mime` 0600 (`:157`); bytes follow the umask (`:163`) | only the rows `loadBlobs` admitted |
| `data/accounts/D/credential` | `persistCredential` (`persist.mdk:80`) | 0600 | |
| `data/accounts/D/preferences` | `persistPreferences` (`persist.mdk:149`), only when the source has rows | 0600 | |
| `secrets/accounts/D/key.hex` | fs into `<sb>secrets/accounts/D/` | 0600 | the hex the source's file holds, re-encoded as `keygen` writes it (`pds/shell/keygen.mdk:190`): one line |

**Never in a bundle:** `sessions` (D-w; a token is signed by the server's own secret, MA-D6),
`secrets/accounts/D/password`, any `*.tmp`, and anything inside `blocks/.staging/` or
`blobs/.staging/`. The export writes from the values the loaders returned, never by copying
files, so residue cannot reach a bundle.

**Directories.** Every directory the verb creates is a `makeDir` plus an fsync of its parent
(`ensureDirIn`, `pds/shell/datadir.mdk:53-62`), at the runtime's default mode before the umask: no
primitive sets a directory's mode (`stdlib/runtime.mdk:145`; PDS-DEPLOY "Procedure" step 5 says
the same of `data/`). So **the verb never creates `exports/` itself.** The operator creates it once,
`install -d -m 0700 -o pds -g pds /opt/pds/exports`, and both verbs refuse an `exports/` that is
absent, not a directory, or wider than 0700 (`isPrivateMode` over `fileMode`, the test
`requirePrivateMode` makes, `pds/shell/layout.mdk:351-363`). Inside it, the verb's directories
inherit the umask of a run made as the deployment's other verbs are (`runuser -u pds -- sh -c
'umask 077 && …'`). A bundle holds a signing key, so `exports/` is never under `data/`:
the running server's authority is `data/*` and `secrets/accounts/*` read-only, and `exports/*`
is granted to `main` alone.

**Publication.** The export builds `<sb>` and publishes it with one `rename <sb> → <b>`, then
`fsync exports/`, then `fsync exports/.staging/`: §3 step 5's shape. Both are under `exports/`,
so the rename never crosses a filesystem (E9). The import never renames between `exports/` and
`data/`: those may be different filesystems, so the account enters `data/` by being written.

**A bundle cut from a whole-directory backup** is the same tree (PR-6):

```sh
mkdir -p /opt/pds/exports/<did>
tar -xpf /backup/pds-<stamp>.tar -C /opt/pds/exports/<did> \
  data/accounts/<did> secrets/accounts/<did>/key.hex
```

The cut also carries `sessions`, `genesis` progress from the backup's log, and any residue. The
import reads none of it beyond what §11.2 admits: residue and `sessions` are not carried, and the
progress is replaced (§11.3).

**What `exports/<D>/` may hold, for an import.** Exactly `data/accounts/D/` and
`secrets/accounts/D/key.hex`. Any other name in `<b>`, `<b>data/`, `<b>data/accounts/`,
`<b>secrets/` or `<b>secrets/accounts/` is refused, naming it. An entry inside the account
directory that no loader reads is ignored, as the start ignores it, and is not carried.

### 11.2 The import's admission (NR rows)

Every refusal a start can raise (`configure`, `admitLayout`, `hostedAccounts`, `tombstonesIn`,
`startHosted`, `hostAll`, genesis and status planning), against an imported account, mapped to the
import's refusal that pre-applies it. "Bundle loaders" means `loadRepo`, `loadBlobs` and
`loadCredential` (at base in `pds/serve.mdk:775`, `:946`, `:967`; they move to one shell module that the start and both verbs call) plus
`persistLoadPreferences`, run over `DataDir "exports/D/data/accounts/D/"` with the bundle's key.

| # | Start refusal | For the imported account | How |
|---|---|---|---|
| NR1 | `admitLayout`: legacy (`pds/serve.mdk:1035-1038`) | pre-applied: `LegacyLayout`, naming `upgrade-layout` | `readLayout`, as `account add` |
| NR2 | `admitLayout`: fresh, or layout 2 hosting nobody (D-f, `:1040-1049`) | removed by the import: `WriteLayout` on a fresh directory first, as `add`'s A2/A3 | the start after RS3 still refuses D-f, whose message names only `--init` (`:1049`); it could name `account import` too |
| NR3 | `hostedAccounts`/`tombstonesIn` over the other entries | pre-applied: `ListingRefused` wraps either listing's `Err` | the same functions; a directory the next start refuses is refused before the import writes |
| NR4 | D's own directory: no `handle`, a `handle` not one line, `makeAccount`, a `genesis` or `status` missing or undecodable (`pds/shell/layout.mdk:421-439`) | by construction | the stager writes `handle` (fs) from the `Account` admitted, `genesis complete` and `status <T> unplanned` (fs) |
| NR5 | a hosted DID equal to D ignoring case, a hosted handle equal to the bundle's ignoring case (`accountCollision`, `:484-488`) | pre-applied: `ImportDidCaseCollision`, `ImportHandleCollision` | `accountCollision (account :: hosted)`, the one function `add` uses (`pds/shell/account_add.mdk:255-267`) |
| NR6 | D both hosted and tombstoned (SF-D6), and the tombstone answer itself | pre-applied: `ImportTombstoned` for a tombstone equal to D ignoring case, through `sameDidIn` (`layout.mdk:461-463`), the predicate `add` (`account_add.mdk:273-278`) and `--init` (`pds/serve.mdk:1064-1074`) use. The refusal names the remedy (D-v) | a tombstone in any spelling: an exact one is "deleted", a case-different one would be the same directory on a case-insensitive filesystem |
| NR7 | `requireDidHostnameCase` (`pds/serve.mdk:489-498`, at `:1344-1349`) | pre-applied ONLY against the import's `--hostname` | NB7: `data/` does not record serve's `--hostname` |
| NR8 | (not a start refusal) a `did:web` no `Host` reaches (`unservedDidWeb`) | refused: `ImportDidWebUnserved`, as `add`'s `DidWebUnserved` (`account_add.mdk:297-300`) | a start hosts such an account and serves no document; the two creating verbs refuse it, and so does the third |
| NR9 | the key: missing, wider than 0600, not hex, not a key (`readAccountKey`, `:1350-1352`) | by construction | the import reads the bundle's key through `readSigningKeyAt` (mode, hex, key; `layout.mdk:381-385`) and writes the same bytes by fs at 0600 (D-x) |
| NR10 | `loadRepo`: head unreadable, blocks unreadable, commit DID ≠ the directory name, signature not under the key (`pds/serve.mdk:967-970`; `pds/lib/repo.mdk:337-340`, `:350-354`) | pre-applied: `ImportRepoRefused` from the bundle loaders under the bundle's key | PR-4: the start refuses `repo: persisted commit does not verify under the configured signing key`, exit 1, `data/` byte-identical |
| NR11 | `planCredential` (True, True): a credential and `<sec>password` both present (`pds/serve.mdk:817-819`) | pre-applied: `ImportPasswordPresent`, naming `<sec>password` | the import never writes a password; one left by an earlier `keygen`/add attempt would refuse the start |
| NR12 | `planCredential` (False, False), `loadCredential` (mode, three lines, hex, `credentialFromParts`, `:775-793`) | pre-applied: `ImportCredentialRefused` (bundle without one, or one the loader refuses) | the stager writes the loaded record by `persistCredential` |
| NR13 | `accountStore`: a blob row whose bytes do not match its CID, preferences undecodable, `sessions` (`:1129-1141`) | pre-applied for blobs and preferences (bundle loaders); `sessions` by construction | the import writes no `sessions` file (D-w). A blob whose `.mime` sidecar fails `validMimeShape` is skipped by the loader (`:961-962`), so it is not carried: a round trip is byte-identical only for blobs a start would serve |
| NR14 | (not a start refusal) a blob over `maxBlobBytes` (5242880, `pds/lib/resource_limits.mdk:27-28`) | refused: `ImportBlobTooLarge` | `blobFileWrite` refuses to persist one (`pds/shell/blobfile.mdk:134-138`, `:153`), so the stager would fail at `<st>`. A start loads such a blob without a size check |
| NR15 | (not a start refusal) the account's blob bytes over `maxAccountBlobBytes` (104857600), or the server's after the import over `maxServerBlobBytes` (268435456) (`resource_limits.mdk:31-40`) | refused: `ImportAccountBlobsOverCap`, `ImportServerBlobsOverCap`, each naming the numbers | a start over either budget serves, logs `serve: blob usage …` and refuses uploads (D-g; caps are checked only at upload, `pds/lib/blob.mdk:120-130`). An import would carry the server past them with no upload ever refused, and every blob is held in memory under `MemoryMax=512M` (`pds/pds.service`) |
| NR16 | the recovery plan (R7, G-D8) and `refuseEntriesFrom` | directory-level, unchanged: the import does not touch `events/` | — |
| NR17 | a staged entry whose anchor becomes a hosted head (R1 vs R3) | pre-applied: `ImportStagedEntry` while `events/.staged` exists, naming "start the server once and stop it" | D-r's mirror; invisible to crash-only histories, kept for the damage row (§11.6 mutation 9) |
| NR18 | two open plans, an open plan's `n` (G-D1 to G-D4, SF-D3, SF-D4) | by construction | the import writes no open plan; a bundle's open plan is discarded (PR-5 shows a carried one refused) |
| NR19 | `hostAll` `DidAlreadyHosted`/`HandleAlreadyHosted` | subsumed by NR5 and `ImportAlreadyHosted` | the same comparisons |
| NR20 | a hosted entry that is a link leaving `data/*` | inherited from the listing: refused by name once the listing decides presence by a `Result` read; at base it panics (PR-3) | the import observes through `hostedAccounts` |
| NR21 | NB19, root-owned files | as NB19 | run the verb as the service account |
| NR22 | a bundle entry that is a link | out of grant (`exports/*`): refused by the first `Result` read, naming the entry; in grant: followed, since the import writes the values the loaders return and no link reaches `data/` | `listDir`, `statFile`, `readFile` and `readFileBytes` return `Err` outside the grant, while `fileExists` and `canonicalizePath` panic (`runtime/medaka_rt.c:3254-3256`). `ensureDirIn` tests with `fileExists` (`pds/shell/datadir.mdk:57`), so each verb decides `exports/`, `<sb>`, `<b>` and `<st>` by a `Result` read before it calls `ensureDirIn` on them |
| NR23 | (not a start refusal) a bundle whose names disagree: `exports/D/` for `--did D`, the one directory `exports/D/data/accounts/<name>`, the key `exports/D/secrets/accounts/D/key.hex` | refused: `ImportBundleRefused`, naming the name | the import lists `<b>data/` with `hostedAccounts` (`DataDir "exports/D/data/"`), which must answer exactly `[D]`; the repository's commit DID is then checked by `loadRepo` (NR10). `makeAccount` ties no DID to a handle (`pds/lib/hosting.mdk:35-41`), so the handle is admitted, not matched |
| NR24 | a bundle `status` naming `deleted` (SF-D2) or undecodable (SF-D1) | refused, through the bundle listing's `readHostedStatus` | the import reads `T` from that decode |

**The tombstone answer (D-v).** An import refuses a DID that is hosted (`ImportAlreadyHosted`), or
tombstoned in any spelling (`ImportTombstoned`). The refusal names the remedy from the
tombstone's own progress (`readTombstoneStatus`): `deleted complete`, remove
`data/accounts/.deleted/<name>/` by hand and import again; anything else, start the server once
and stop it, so that the `deleted` announcement is made, then remove the tombstone. Restoring a
hosted account from an older bundle takes the same route: `delete`, start, stop, remove the
tombstone, `import`, start. A relay then sees `deleted`, followed by the activation announcement,
rather than a `#sync` whose head is older than one it already holds.

**Fresh directory.** On `LayoutFresh` the import writes `layout` first (`WriteLayout`, fs), as
`add` does (§9 A2/A3), so a crash anywhere after leaves a directory every start reads as layout 2.

### 11.3 The progress rule (D-w, replacing D-m)

The import discards the bundle's progress and writes:

| Bundle `genesis` | Bundle `status` | Import writes `genesis` | Import writes `status` | The next start emits for D |
|---|---|---|---|---|
| `complete`, `unplanned`, or `planned k S` (any `S`: another log's) | absent | `complete` | `active unplanned` | `#account active=true`, `#identity`, `#sync` of the head |
| any | `active complete`, `active unplanned` or `active planned k S` | `complete` | `active unplanned` | the same |
| any | `deactivated complete`, `deactivated unplanned` or `deactivated planned 1 S` | `complete` | `deactivated unplanned` | `#account active=false status=deactivated` |
| any | `deleted …` | refused (NR24, SF-D2) | — | — |
| missing or undecodable | any | refused (the bundle listing, G-D6/G-D7) | — | — |
| any | undecodable | refused (NR24, SF-D1) | — | — |

Why each column:
- **`genesis complete`.** Genesis step 3 is the creation commit, `stageCommitEvent dir did
  nowSeconds None repo` (`pds/shell/genesis.mdk:164-166`; the header at `:135-138` says so). With
  no prior repository, `syncCommitEventFor` diffs the tree from `mstEmpty`, so every record is an
  op, and `since`/`prevData` come from `None` (`pds/lib/sync_event.mdk:523-548`). Past 200 ops the
  body goes `tooBig` with no ops, and the CAR still carries every added block (`:238-241`). The
  lexicon caps `blocks` at 2000000 bytes and calls `tooBig` "DEPRECATED -- replaced by #sync event
  and data limits" (`subscribeRepos.json`, fetched 2026-11-18). For a repository with history that
  event is false: it claims the latest commit created every record. **PR-2 is D-m's victim.**
- **`status <T> unplanned`.** The announcement is the one an activation makes (D-y), which is what
  the reference emits for a migrated account: `sequenceAccountActivation` sequences
  `formatSeqAccountEvt(did, status)`, `formatSeqIdentityEvt(did, handle)`,
  `formatSeqSyncEvt(did, syncData)` atomically, in that order, with no `#commit`
  (`packages/pds/src/sequencer/sequencer.ts`, fetched 2026-11-18). A deactivated bundle announces
  its status once and nothing else: it is hosted, and not active.
- **Progress discarded.** A `planned k S` names a sequence of another log. Carried, it is G-D2/G-D3
  damage that refuses every start (PR-5), or a second open plan (SF-D3). An `unplanned` status is
  rewritten to `unplanned` anyway, and a `complete` one is not true of this log.

### 11.4 Write orders and rows

**`export`.** Observation (read-only): `readLayout`, `hostedAccounts`, the tombstones; whether D is
hosted (exact) or tombstoned (`sameDidIn`); `exports/` (present, a directory, mode at most 0700);
`<b>` (must be absent); `<sb>` and `exports/.staging/` (directories where they exist); `<sec>key.hex`
read by `readSigningKeyAt`; D's account loaded by the bundle loaders' twins over `<a>` with the key
(the start's own admission), `readGenesisProgress`, `readHostedStatus`. Refusals, first
wins: `ExportUsage`; `UnreadableLayout`/`LegacyLayout`/`ListingRefused`; `ExportDeleted <t>`
(tombstoned) or `ExportNotHosted`; `ExportsMissing`/`ExportsWide`; `BundleExists <b>`;
`StagingNotDirectory`; `KeyMissing`/`KeyRefused`; `AccountRefused` (a loader's `Err`). Then the
lock on `data/` (`acquireBeating`), observe and plan again (`ChangedUnderLock`), and apply:

1. **BK-W1:** `ensureDirIn exports/ exports/.staging/`, then `<sb>`, `<sb>data/`,
   `<sb>data/accounts/`, `<sb>data/accounts/D/`, `<sb>secrets/`, `<sb>secrets/accounts/`,
   `<sb>secrets/accounts/D/`. An existing `<sb>` from an interrupted run is removed first
   (`removeEntryIn`: each entry unlinked, a directory emptied the same way, its parent flushed), so
   `<sb>` holds only what this run writes.
2. **BK-W2:** into `<sb>data/accounts/D/`, each fs or barriered: `handle`, `genesis`, `status`
   (if any), `persistSave`, `blobFileWrite`, `persistCredential`, `persistPreferences` (if any).
   The order within `<sb>` is free: nothing reads it.
3. **BK-W3:** `<sb>secrets/accounts/D/key.hex`, fs (D-x).
4. **BK-W4, the commit:** `rename <sb> → <b>`, `fsync exports/`, `fsync exports/.staging/`.

The verb writes nothing under `data/` but the lock generation, and nothing under `secrets/`.
Success prints how the lock was taken (`account export: data directory lock: <how>`, as every
verb does), then `account export: exported <D> to exports/<D>/; it holds the account's signing key:
move it off this machine and delete it here`, and no secret.

| Row | Crash after | On disk | Next `serve` | `export` D again | `import` D | `add` D | `delete` D | `keygen` D |
|---|---|---|---|---|---|---|---|---|
| BK0 | a refusal before the lock | unchanged, `.lock` included | as before | the same answer | `ImportAlreadyHosted` | `AlreadyHosted` | T rows | refuses (key exists) |
| BK1 | the lock, or a refusal under it | plus `.lock/gen.<n+1>` | as before; `exports/` is never read (PR-1) | starts over | as BK0 | as BK0 | T rows | refuses |
| BK2 | inside BK-W1 to BK-W3 | `<sb>` partial (any subset, `*.tmp` residue, block residue) | as BK1 | removes `<sb>`, builds it again from the account as it is then, commits: a file the account has dropped since is not published | as BK0 | as BK0 | T rows; `<sb>` stays as residue | refuses |
| BK3 | BK-W4's rename, then power loss | BK2 or BK4 (E9) | as BK1 | as BK2 or BK4 | as BK0 | as BK0 | T rows | refuses |
| BK4 | BK-W4 | `<b>` complete; `data/` and `secrets/` as before but the lock generation | as BK1 | `BundleExists` (never overwrites) | as BK0 | as BK0 | T rows; the bundle predates the delete (the restore-over route) | refuses |

An export of a hosted D with an open plan or an unannounced status is admitted: the import
discards progress (§11.3), and the export changes nothing the start reads.

**`import`.** Observation (read-only), §11.2's inputs: `readLayout` (+ names), `hostedAccounts`
and the tombstones; collisions and `sameDidIn`; `eventLogStaged`; `<st>` and its parents
(directories where they exist); the destination key (absent, equal to the bundle's by decoded
bytes, different, or unreadable) and `<sec>password` (present?); the bundle: `exports/` mode,
the names under `<b>`, the bundle key (`readHexBytes`, `readSigningKeyAt`), the bundle listing,
the bundle loaders under the bundle key, the blob caps. Refusals, first wins: `ImportUsage`,
`ImportAccountInvalid`, `ImportHostnameInvalid`, `ImportDidHostnameCase`, `ImportDidWebUnserved`;
`UnreadableLayout`/`LegacyLayout`/`ListingRefused`; `ImportAlreadyHosted`; `ImportTombstoned`
(with its remedy); `ImportStagedEntry`; `StagingNotDirectory`; `ExportsMissing`/`ExportsWide`;
`ImportBundleRefused` (names, key, listing, links); `ImportRepoRefused`; `ImportCredentialRefused`;
`ImportDidCaseCollision`/`ImportHandleCollision`; `ImportBlobTooLarge`;
`ImportAccountBlobsOverCap`/`ImportServerBlobsOverCap`; `ImportKeyDiffers` (names the path and
says the key there is not the bundle's: move it aside if it is not wanted); `ImportPasswordPresent`.
The two collisions come after the bundle is admitted because the handle they test comes from the
bundle; a hosted DID that differs only by case therefore reports a missing bundle first when
there is none (`planAccountImport` and the header of `pds/shell/account_import.mdk` keep this order).
Then the lock, observe and plan again, and apply:

1. **RS-W0** (fresh only): `writeLayout` (fs).
2. **RS-W1, the key:** `ensureDirIn` for `secrets/accounts/` and `<sec>`, then
   `<sec>key.hex` by fs (`key.hex.tmp` at 0600, fsync, rename, fsync `<sec>`). Skipped when the
   key there equals the bundle's.
3. **RS-W2, the stager:** `stageAccount`, generalized to take the account's initial state:
   `ensureDirIn` for `accounts/` and `.staging/`, an existing `<st>` removed (as BK-W1 removes
   `<sb>`), `ensureDirIn` for `<st>`; then `handle`, `genesis complete`,
   `status <T> unplanned`, `persistSave`, `blobFileWrite`, `persistCredential`,
   `persistPreferences` (if any). No `sessions`.
4. **RS-W3, the commit:** `commitAccount` (`layout.mdk:713-722`): `rename <st> → <a>`,
   `fsync accounts/`, `fsync accounts/.staging/`.

The import writes nothing under `exports/`. Success prints how the lock was taken
(`account import: data directory lock: <how>`), then `account import: imported <D> with
handle <H>; the next start announces it <active: #account, #identity and #sync | deactivated:
#account status=deactivated>`, and for a `did:web` the route line `add` prints, and no secret.

| Row | Crash after | On disk | Next `serve` | `import` D again | `export` D | `add` D | `delete` D | `keygen` D |
|---|---|---|---|---|---|---|---|---|
| RS0 | a refusal before the lock | `data/`, `secrets/`, `exports/` and `.lock` byte-identical | as before | the same answer | `ExportNotHosted` | as before | `NotHosted` | as before |
| RS1 | the lock, or a refusal under it | plus `.lock/gen.<n+1>` | as before | starts over | `ExportNotHosted` | as before | `NotHosted` | as before |
| RS2 | inside RS-W0 (fresh only) | `.lock`, `layout.tmp` | `LayoutFresh`: "hosts no account yet" | Fresh → from RS-W0 | `ExportNotHosted` | A2 | `NotHosted` | writes a key, which RS-W1 then finds different: `ImportKeyDiffers` |
| RS3 | RS-W0 | `layout` = 2, nothing hosted | D-f, naming `--init` | layout 2 zero accounts → from RS-W1 | `ExportNotHosted` | A3 | `NotHosted` | writes a key, which RS-W1 then finds different: `ImportKeyDiffers` |
| RS4 | inside RS-W1 | `<sec>` may exist, `key.hex.tmp` residue, no `key.hex` | D not listed, so its key is not read (`pds/serve.mdk:1350-1352`); the others serve, or D-f | rewrites the key by fs | `ExportNotHosted` | `KeyMissing` | `NotHosted` | writes a key (`key.hex` absent; `keygenRefusePath`, `pds/shell/keygen.mdk:139-147`, tests that path only), and the import then refuses `ImportKeyDiffers` |
| RS5 | RS-W1: **the key-first window** | `<sec>key.hex` = the bundle's key; no account | as RS4 | the key equals the bundle's → skip RS-W1, continue | `ExportNotHosted` | `PasswordMissing`; with a password written by hand, `add` creates a fresh D under the bundle's key (its genesis quartet), and the import then answers `ImportAlreadyHosted` | `NotHosted` | refuses: the key exists |
| RS6 | inside RS-W2 | as RS5, plus `<st>` partial | `hostedAccounts` skips `.staging`: as RS4 | removes `<st>`, builds it again from the bundle as it is then, commits (A4): preferences or blobs a changed bundle no longer holds are not published | `ExportNotHosted` | as RS5; an add removes `<st>` and builds a created account, with none of the import's `status`, preferences or blobs (A4) | `NotHosted` | refuses |
| RS7 | RS-W3's rename, then power loss | RS6 or RS8 | as RS6 or RS8 | as RS6 or RS8 | as RS6 or RS8 | as RS6 or RS8 | as RS6 or RS8 | refuses |
| RS8 | RS-W3 | `<a>` with `genesis complete`, `status <T> unplanned`, no `sessions`; the key | hosts D: key read, repository verified, no sessions; emits D's announcement after the open plan and the quartets (§11.5) | `ImportAlreadyHosted` | proceeds (the bundle holds `status <T> unplanned`, which an import reads as `T`) | `AlreadyHosted` | T rows; T-3 writes `deleted unplanned` (`genesis` is `complete`), so the next start announces `deleted` for a DID this log may never have announced, which is harmless | refuses |

**RS9.** At RS8, before a start, `deactivate` and `activate` of D are refused (`Unannounced`,
D-z: "start the server once and stop it"), with nothing written.

No row converges by refusing the start, except the fresh and D-f refusals of RS2/RS3, which a
re-run of the import clears (A2/A3's shape). The key-first window (RS5) widens no access: the key is 0600 under
`secrets/accounts/*`, the label that already admits it, and no account is hosted under it. The
mirror order (key after the commit) leaves RS8 without a key, which refuses every start
(`readAccountKey` for every listed account), while the import, seeing D hosted, refuses to
resume (model mutation 2).

### 11.5 The start after an import (RA rows) and the activation (D-y)

Activation is three steps: 1 `#account active=true`, 2 `#identity` (D's DID and handle,
`syncIdentityFrame`, as genesis step 1), 3 the `#sync` of D's head. `statusSteps StatusActive`
becomes 3 (`pds/lib/status_progress.mdk:70-74`) and `announcementStep` (`pds/shell/genesis.mdk:435-453`)
gains the middle step. A reactivation and an imported active account emit the same three.

| Row | Crash after | Next start | Why |
|---|---|---|---|
| RA1 | RS8, before `[p]` of step 1 | owes from 1, after the open plan and every genesis quartet, in DID order among the announcements (D-q) | nothing was announced |
| RA2 | `[p]` of step `k` (`active planned k S`, k ∈ 1..3) | `n = S`: emit `k` at `S`, first (open plan) | G2 |
| RA3–RA5 | `[s]`, `[e]`, `[l]` | recovery: unanchored, so owed; predicted `n = S+1`; then `k+1` or close | G3–G5 |
| RA6 | `[u]` | `n = S+1`: `k+1`, or close after step 3 | G6 |
| RA6p | `[u]`, then power loss | the resurrected `.staged` (`seq = S`) is re-promoted idempotently | G6p |
| RA7 | `[u]` of step 3, before `[c]` | **close**: write `active complete`, emit nothing | G7 |
| RA8 | `[c]` | nothing; a second start emits nothing (PR-7: 7 entries before and after) | — |
| RA9 | an import while A holds an open genesis plan | A's remaining steps, then the quartets, then D's announcement | open plan first (D-q) |
| RA10 | an import while B holds an open status plan, of either status, at any of its steps | B's step first | the same |
| RA11 | ST13 at three steps: B open at `active planned 2 S`, `n = S`; another account owes a one-step event | B first | without open-first the one-step event takes `S`, B reads `n = S+1` as "step 2 emitted", and B's `#identity` is **lost** with no refusal (model mutation 6) |
| RA12 | a deactivated import | one step, as ST1–ST8 | — |
| RA13 | an import, then `delete` before any start | the tombstone's `deleted unplanned` (T-3 over `genesis complete`) emits `#account active=false status=deleted` only | the activation was never emitted; the `deleted` is harmless to a relay that never saw D |
| RA14 | the first runtime write after the announcement | a `#commit` with `since` = the imported head's `rev`, which is the `#sync`'s (PR-6: `since='3n2lbkpti2i22'`) | the write's diff is against the imported tree |
| RA15 | a staged entry anchored to the imported head | unreachable: the import refuses `events/.staged` (NR17) | §11.6 mutations 8 and 9 |

**The amended AV rows (§10.3).** AV4 emits `#account active=true`, then `#identity`, then the
`#sync` of D's head: three steps. The ST rows hold for it with `k` ∈ 1..3. **The amended
transition table (§10.2, D-z).** `deactivate` over `active unplanned` and `activate` over
`deactivated unplanned` are refused (`Unannounced`, "the next start announces <T>; start the
server once and stop it"), as `T planned k S` already is (`OpenPlan`). DV4c and AV4c (the cancels)
no longer exist. The cancel's premise, "`unplanned` means the log's last word for D is the other
status", is false of an imported account, and the verb cannot tell the two apart: both read
`<T> unplanned`.

### 11.6 The extended model run

§10.4's model, extended:
- activation at three steps (`#account`, `#identity`, `#sync`);
- `export` (a snapshot of a hosted account's head, progress and sessions), hand removal of a
  tombstone that reads `deleted complete` (the remedy), and `import` of an own bundle (the
  restore-over route) or of a foreign one (another log's progress: `complete` and no status;
  `complete` and `deactivated complete`; `planned 2 7` and `active planned 1 3`), refused over a
  hosted DID, a tombstone or a staged entry; its writes are the key, then the commit rename, a
  crash between them allowed. The stager is one atomic write here, so residue an interrupted run
  leaves in `<st>` or `<sb>`, and a re-run over a changed account or bundle, are a blind spot of the
  model; the BK2 and RS6 rows grade them (`account_export_test`, `account_import_test`);
- `deactivate`/`activate` refused over an unannounced status (D-z);
- runtime login and logout (a logout revokes the token);
- per-DID lives: a life starts when the DID enters the directory (add or import), so a DID
  deleted, forgotten and imported again is checked per life.

At each completed start it checks §10.4's invariants per life, plus:
- **no `#commit` and no genesis step for an imported account before its first runtime write**;
- no `#sync` or `#commit` before an `#identity` in the same life;
- a hosted account's sessions hold no revoked token;
- a hosted account has a key.

Three configurations, because one run over everything does not fit in memory: **foreign** (foreign
bundles, no export, one runtime write; 4 starts, 2 crashes, 3 status verbs), **restore** (own
bundles by export; 4 starts, 1 crash, 3 verbs, one runtime write) and **sessions** (own bundles,
login and logout, no writes; 4 starts, 1 crash). At 3 accounts the budgets shrink as the table
says. "Starts" counts every start executed, crashed ones included.

Each cell is starts, failures; "f" is the foreign configuration, "r" restore, "s" sessions. At 3
accounts, foreign runs with 1 crash, 2 status verbs and one foreign shape (`complete`, no status),
and sessions with no crash and 2 verbs: the full budgets exceed 7 GB.

| # | Rule or mutation | 1 account | 2 accounts | 3 accounts | Grades |
|---|---|---|---|---|---|
| 0 | **rule** (§11.2–§11.5, D-w to D-z) | f 1295, **0**; r 1736, **0** (no import: one account cannot be deleted); s 1747, **0** | f 376580, **0**; r 512987, **0**; s 612828, **0** | f 731415, **0**; s 617457, **0** | — |
| 1 | D-m's literal reset (`genesis unplanned`, the bundle's `status` kept) | f 982, 433 (430 genesis steps for an import, 3 refused n∉{S,S+1}) | f 255147, 89629 (84936 genesis steps for an import; 2043 refused n∉{S,S+1}; 707 two open plans); r 510159, 12887 (12323 genesis steps) | f 573122, 64578 (62571 genesis steps) | RA rows (§11.9 control 1) |
| 2 | the key written after the commit | f 1103, 2 refused (key missing) | f 376450, 4066 refused; r 513087, 755 refused | f 731469, 2400 refused | RS8 (§11.9 control 2) |
| 3 | `sessions` carried | s 1747, 0 (one account cannot be deleted, so nothing is restored) | s 612924, **48 revoked tokens re-admitted** | s 617505, **42** | `serve_e2e.sh` scenario 2 (control 3) |
| 4 | the staged-entry refusal dropped, crash-only | f 1295, 0 | f 391197, **0 (invisible)** | f 743148, 0 | NR17, through row 9 |
| 5 | activation at two steps | f 720, 175 (`#sync` before any `#identity`) | f 252339, 37583; r 492036, 6537 | f 565887, 42058 | RA route, D-y (control 6) |
| 6 | open-first only for genesis plans, three-step activation | f 1295, 0 | f 394635, 16347 (14072 two open plans, 1856 n∉{S,S+1}, 247 the wrong final `#account`, 80 nothing announced, 42 `#sync` before `#identity`, 50 a reactivation with no `#sync`) | f 737808, 0 (the reduced budget does not reach it) | RA11 / ST13 |
| 7 | MA4's cancel transitions kept | f 1659, 4 (an imported account hosted with nothing announced) | f 403089, 3956; r 598099, 450 | f 748917, 1854 | D-z (control 7) |
| 8 | rule, from the damage row (R3: B's directory removed by hand while its write's `#commit` is staged, B's own bundle at that head) | n/a | f 400143, **0** | f 745274, **0** | — |
| 9 | the staged-entry refusal dropped, from the damage row | n/a | f 415778, **704** (a `#commit` for the imported account before its first runtime write) | f 757253, **129** | NR17 (control 5) |

### 11.7 Probes at base

Each tree is A = `did:web:a.spike.test` (20 or 250 records), B = `did:web:b.spike.test`, both
added by `account add` and started once; the destination holds C = `did:web:c.spike.test`, added
and started once (C at 1–4).

- **PR-1 (`exports/` beside `data/`).** A bundle of A planted at `exports/A/`, then a start of the
  destination: `serve: config accounts=1`, empty stderr, 4 log entries, and `exports/`
  byte-identical after the start. The start never reads it.
- **PR-2 (D-m's victim).** A's directory and key copied in with `genesis` set to `unplanned`:
  - 20 records: `seq 5 #identity`, `seq 6 #account active=True`, `seq 7 #commit since=None ops=20
    tooBig=False blocks=2999 bytes rev=3n2lbkpti2i22`, `seq 8 #sync`. A second start adds nothing.
  - 250 records (two `applyWrites` of 125, so the source log held `#commit` 9 and 10 with
    `since` set and 125 ops each): `seq 7 #commit since=None ops=0 tooBig=True blocks=51817 bytes
    rev=3n2lbmwfrvv22`.
- **PR-3 (a link under `data/accounts/` leaving `data/*`).** An absolute and a relative link: both
  exit 1 with `runtime error [E-PANIC]: data/accounts/did:web:x.spike.test/handle is outside the
  granted authority ["data/*"]`, `data/` byte-identical (the lock aside).
- **PR-4 (blocks signed by another key).** A's directory with B's key at A's key path: exit 1,
  `serve: repo: persisted commit does not verify under the configured signing key`, `data/`
  byte-identical.
- **PR-5 (another log's open plan carried).** `genesis` = `planned 3 27` over a log at next 5:
  exit 1, `…genesis (planned 3 27): genesis: step 3 was planned at sequence 27, but the event
  log's next sequence is 5. …`.
- **PR-6 (a bundle cut from a whole-directory backup, and a round trip by hand).** `tar -cpf` of
  the stopped source's `data secrets`, then the documented `tar -xpf … data/accounts/<A>
  secrets/accounts/<A>/key.hex` into `exports/<A>/`: the tree is exactly §11.1's, plus the
  backup's `sessions`; `key.hex` and `credential` are 0600. Composed import: the account directory
  and key copied, `genesis complete`, `status active unplanned`, `sessions` removed. The start:
  `accounts=2`, recovery `settled`, empty stderr; `repo-digest` of A identical to the source's
  (`2999 9e2199a3…`); `getRepoStatus` `{"did":"did:web:a.spike.test","active":true,"rev":"3n2lbkpti2i22"}`;
  A's password logs in; a write answers 200. The log: `seq 5 #account active=True`, `seq 6 #sync
  rev=3n2lbkpti2i22`, `seq 7 #commit since='3n2lbkpti2i22' ops=1`. **No `#identity` for A
  anywhere in this log**: the base activation announces a DID it never identified (D-y). The
  `status` reads `active complete` after the start.
- **PR-7 (after the round trip).** `/.well-known/did.json` and `atproto-did` for `a.spike.test`
  answer 200 with A's document and DID; `getRepoStatus` reports the post-write `rev`; a further
  start leaves 7 entries; a refresh token minted by the source server is refused by the restored
  one: `401 {"error":"InvalidToken","message":"Token could not be verified"}` (a different
  session secret, MA-D6).

### 11.8 Verdict on the hypotheses

- **D-m replaced by "genesis complete, status `<T>` unplanned" (D-w): confirmed.** PR-2 is the
  victim; the model's D-m mutation fails (§11.6 mutation 1). Precisions: the bundle's `genesis`
  and `status` must still decode (the bundle listing admits them), and only `T` is read.
- **Activation at three steps (D-y): confirmed** against `sequenceAccountActivation` (fetched
  2026-11-18). Mutation 5 fails only through an import: a reactivation's DID was identified by its
  own quartet in the same life. Precision: the cancel transitions go (D-z).
- **The bundle is the deployment's layout restricted to one account (D-u): confirmed**, with three
  precisions: `exports/` is created by the operator at 0700 and the verbs refuse it absent or
  wider; the bundle's `genesis`/`status` are re-encoded from the admitted values; the key is
  written by fs. PR-6 cuts one from a backup.
- **The bundle carries the key, placed before the commit (D-x): confirmed**, with a precision: both
  verbs write the key by fs, never by a bare `writeFileMode`, so a crash leaves the old file or
  none and never a torn key that a resume would read as different. Equality is by decoded bytes.
- **An import refuses while `events/.staged` exists: confirmed as a rule, invisible to crash-only
  histories.** Its control starts from the damage row (R3: a directory removed by hand while its
  write's `#commit` is staged, then its own bundle imported).

### 11.9 Where each row is graded

The test modules named here are the ones the rest of this milestone adds or extends.

| Rows | Test |
|---|---|
| §11.1 (bundle layout, modes, no `sessions`) | the new `account_export_test`: an export of an account with records, blobs and preferences, read back through the loader module; the key and `credential` at 0600; no `sessions`; `ExportsMissing`/`ExportsWide` on disk |
| BK0–BK4 | `account_export_test`: every refusal byte-identical across `data/`, `secrets/` and `exports/`; an interruption after each of BK-W1 to BK-W4, then a re-run reaching the same bundle; BK2 again with the source's `status`, blobs and preferences dropped before the re-run; BK3 is an argued power-loss row |
| NR1–NR24 | the new `account_import_test`: one pure plan case per refusal, by constructor, and its on-disk twin byte-identical (`.lock` included before the lock); NR10 with another key's bundle; NR14/NR15 with a planted oversize blob; `pds/test/serve_e2e.sh` "one account is backed up and restored" scenario 5 through the binary |
| §11.3 (progress rule) | `status_progress_test`: the pure function from the bundle's status value to the `(GenesisProgress, StatusProgress)` pair, one case per row of the table |
| RS0–RS9 | `account_import_test`: an interruption after each of RS-W0 to RS-W3, then each row's next action; RS6 again with the bundle's preferences and blobs dropped before the re-run, and with an `add` in place of the re-run; the key-first window (RS5) with `keygen` and `add`; RS7 is an argued power-loss row; RS9 in `account_status_test` |
| RA1–RA15 | `pds/test/store_persistence_test.mdk` routes: import B and start (three events once, no `#commit`); an import while A holds an open genesis plan; a deactivated bundle; RA11 is the open-first control with a three-step plan and a one-step foreign event; `serve_e2e.sh` scenario 6 (SIGKILL at each step) |
| AV4, D-y | `status_progress_test` (`statusSteps`), `store_persistence_test` and `account_status_test` rows, each moved only by a `#identity` inserted after its `#account active=true` and later sequence numbers shifted by one; `serve_e2e.sh` activation expectations |
| D-z | `account_status_test`: `deactivate` over `active unplanned` and `activate` over `deactivated unplanned` refused, byte-identical |
| PR-1–PR-7 | `serve_e2e.sh` scenarios 2, 3 and 7 (round trip, migration, a bundle cut from the case 33 archive); PR-3 is the linked-entry refusal's case in `pds/test/layout_test.mdk` |
| sandbox | `pds/test/sandbox_agreement_test.mdk`: `accountExport` and `accountImport` rejected under `serve`'s unit list |

**Mutation controls.** Each control's red output is recorded with the test that grades it.
1. D-m's literal reset (`genesis unplanned`): RA rows, a `#commit` with `since` null appears.
2. The key written after the commit, with a crash between: RS rows, the next start refuses.
3. `sessions` carried: `serve_e2e.sh` scenario 2, a refresh token revoked after the export is
   admitted again.
4. The tombstone check made exact-case: NR6's case-different row.
5. The staged-entry refusal dropped: NR17 from the damage row (R3 plus an own bundle).
6. Activation at two steps: the RA route's `#identity` is missing.
7. The cancel transitions kept: D-z's on-disk case, then a start that announces nothing for an
   active imported account.

## 12. Sequence (10): `upgrade-layout`, readiness for the live directory

Written 2026-11-23 against `ddfb64d3d` (sprint `pds-f-the-live-directory-can-be-upgraded`,
spike `S-upgrade-spike`). Every `file:line` below is at that commit. The verb is §4's; this
section asks whether a directory the verb upgrades with exit 0 is one the next start serves,
and what the owner's rehearsal needs. It consumes the upgrade lines of the MA2 review's "not
covered" list (no mid-step interruption through the binary; a concurrent `serve` reasoned, not
run) and the MA4 review's (`.deleted` read, not probed).

**Verdict first.**
- **The headline question has a YES.** A layout-1 directory that the layout-1 server SERVES is
  upgraded with exit 0, and the next start then refuses it or panics (UG21, probe P7): any of
  the six account entries a relative symbolic link inside `data/`. The verb moves the link one
  directory deeper, so it dangles. `credential` and `blobs` panic the start; `head`,
  `sessions`, `preferences` and `blocks` refuse it. The only way back is the backup. Two more
  rows reach "verb exit 0, start refuses" from a directory the layout-1 server serves: a
  password at `secrets/accounts/<did>/password` (UG14), and a `did:web` DID whose case differs
  from the new unit's `--hostname` (UG5). Every other start refusal is either pre-applied by
  the verb or made identically by the layout-1 server at `61784331a` (probe P3), so a box
  that last served under that binary cannot be in that state. The mode admissions date from
  `ff10224ba` and `2e108eb9f`; older vintages are §12.2's to build.
- **No row lacks a converging rule.** Every finding below has one: refuse before the first
  write, naming the entry and the remedy. Hard links (CC9) are the one shape the verb cannot
  see. They do not affect convergence; they only mean that "no second readable copy of the key"
  holds for the copies the verb makes, not for ones the operator made.
- **The verb does not yet promise what the sprint asks.** The verb verifies the repository and
  nothing else of what the start reads (`runUpgradeLayout`, `pds/serve.mdk:1693-1708`;
  `checkRepository`, `pds/shell/layout_upgrade.mdk:309-323`). The law the sprint needs is
  `account add`'s (`pds/serve.mdk:1713-1714`): every refusal the next start would make for the
  account is made first, with nothing written. §12.6 lists what slice 1 must add.
- **Class closure.** The entry-shapes probe found nine failure shapes in the verb's own entries
  (CC1 to CC9). One is S1 and four are S2. The raw-probe sites are
  listed as one set (§12.5) so that a fix covers them together.

### 12.0 Probes

All probes ran the base binary `pdsd 0.1.0 (ddfb64d3d, built 2026-11-23)`, and the
layout-1 binary built from `61784331a` (the last layout-1 commit), over scratch copies of
`pds/fixtures/layout1/`. Each copy was given modes the way `layout_upgrade_test` gives them
(`chmod -R go-rwx`). The test key is the fixture's own. `start` means the base `pdsd
--hostname pds.rehearsal.test --port 0` on 127.0.0.1 with no relay, killed once it prints
`serve: listening on`. "Identical" is a digest of every path's type, mode, size and content,
with `data/.lock` excluded, taken before and after. The scripts are not kept in the tree.

| Probe | What it built and ran |
|---|---|
| P1 | the fixture, upgraded, then started; then 15 single damages (P2a to P2o) to a copy, each upgraded and started (UG rows) |
| P3 | the same damages under the layout-1 binary (`--did --handle --hostname`) with no upgrade |
| P5 | 13 entries × 8 shapes (relative/absolute link inside the grant, absolute/relative link out of it, a dangling link, a fifo, the wrong kind, a hard link): 104 cases, 99 applicable |
| P6 | extra shapes, and the changed-input re-runs (interrupt, change the input, run again) |
| P7 | six relative links inside `data/` under the layout-1 binary, then upgraded and started |
| P8 | `data/` and `data/events` as links (a mount elsewhere) |
| P9 | `data/accounts/.deleted` and `data/accounts/.staging/x` in a layout-1 directory |

### 12.1 The no-brick table for the upgrade

Each row is a refusal the start (`configure`, `admitLayout`, `hostedAccounts`, `startHosted`,
`hostAll`) can raise over a directory the verb has just produced. "Pre-applied" means that the
verb makes the same refusal before its first write. "By construction" means that the verb's
own writes cannot produce the state. "Served-by-L1" means that the layout-1 binary refuses the
same state at its own start (probe P3), so a box that last served cannot hold it. A
served-by-L1 row is still owed a pre-application, because the copy the owner upgrades may have
changed since the box last served it (a restored archive, a `chmod`, a hand edit).

| # | Start refusal | Verb, at base | Evidence |
|---|---|---|---|
| UG1 | `--did`/`--handle` without `--init` (`pds/serve.mdk:998-1001`) | not about the directory | the unit's flags; procedure step 4 |
| UG2 | `requireDir` (`pds/serve.mdk:941-949`, at `:1328`) | pre-applied: the same `requireDir` at `:1701` | — |
| UG3 | `admitLayout`: legacy, fresh, zero accounts (`pds/serve.mdk:1017-1045`) | by construction: `layout` is written last (U12), and an account directory before it | P1: `serve: config accounts=1` |
| UG4 | `hostedAccounts`: no `handle`, not one line, `makeAccount`, `genesis` or `status` undecodable, DID or handle collision (`pds/shell/layout.mdk:734-788`, `:859`) | `makeAccount` pre-applied (`pds/serve.mdk:1700`); the rest by construction (the verb writes `handle` and `genesis`; one account; no `status`) | P1 |
| UG5 | `requireDidHostnameCase` (`pds/serve.mdk:532-541`, at `:1334-1339`) | **NOT closed**: the verb takes no `--hostname`. Served-by-L1 only while the new unit's `--hostname` is the old unit's (the layout-1 start has applied this check since `1bb5ad82c`) | the refusal is before the lock and before any write, and it names its remedy. It fires only for a `did:web` DID whose host is the server's hostname in different case. NB7 is the same row for `add` |
| UG6 | `readAccountKey`: missing, mode, not hex, not a key (`pds/shell/layout.mdk:693-702`, at `pds/serve.mdk:1340-1343`) | pre-applied: the same `readSigningKeyAt` in `observeRepository` (`pds/shell/layout_upgrade.mdk:406-409`), and `rename` keeps the mode | P1 P2o: `signing key secrets/key.hex is mode 0644`, refused, rc=1 |
| UG7 | `makeServiceSigners`, `configureEgress`, `configureRelay` (`pds/serve.mdk:1347-1350`) | not about the directory | flags only; one account means no duplicate DID |
| UG8 | `secrets/token.hex` mode, constant value, length (`pds/serve.mdk:684-690`, `:735-749`) | **NOT closed**; served-by-L1 | P1 P2d/P2e exit 0, then the start refuses; P3 the layout-1 binary refuses the same |
| UG9 | the lock, and `requireSameAccounts` (`pds/serve.mdk:1360`, `:1381-1382`) | not about the directory | a start-time race |
| UG10 | `loadRepo` (`pds/shell/account_load.mdk:169-172`, at `pds/serve.mdk:1192-1198`) | pre-applied for content: `checkRepository` loads and verifies under (D, key). Its head read lacks `persistLoad`'s `requireRegularIn` (`pds/shell/persist.mdk:154`), so a fifo hangs the verb (CC4) | P5 `data/head` fifo: rc=124 |
| UG11 | the sweeps `persistSweepStagedBlocks`, `blobFileSweepStaging`, `eventLogSweepStaging` (`pds/serve.mdk:1205-1210`) | not an admission. They panic when `blobs/` is a link that dangles once moved (CC1) | P7 `blobs`: `[E-PANIC] …/blobs/.staging is outside the granted authority` |
| UG12 | recovery planning, G-D8, R7 (`pds/serve.mdk:1218-1219`) | pre-applied: X8 refuses a staged entry, so recovery is `settled` | P6 V7: refused, identical |
| UG13 | `planAccountsGenesis`, D-d's `S`/`S+1` and no entry at `S` (`pds/shell/genesis.mdk:237`, at `pds/serve.mdk:1220`) | pre-applied: X9 refuses an entry numbered `n` or later, which is D-d's predicate at `S = n`; D-e writes `planned n n` or `complete` | §4 UP13 |
| UG14 | `planCredential` (True, True): `secrets/accounts/<did>/password` beside the credential (`pds/serve.mdk:832-846`) | **NOT closed**: `refusePassword` (`pds/shell/layout_upgrade.mdk:229-231`) checks `secrets/password` only. Two paths that answer one question disagree | P1 P2a: exit 0, then `serve: refusing to start: data/accounts/<did>/credential already exists and secrets/accounts/<did>/password is still present` |
| UG15 | `loadCredential`: kind, mode, three lines (`pds/shell/account_load.mdk:113-132`) | **NOT closed**; served-by-L1 for mode and content. A link is CC1 | P1 P2b/P2k exit 0, then refused; P3 refused the same |
| UG16 | `accountStore`: `loadBlobs` (a blob's bytes against its CID), preferences JSON, sessions mode and rows (`pds/serve.mdk:1118-1131`) | **NOT closed**; served-by-L1 | P1 P2c/P2h/P2i/P2j exit 0, then refused; P3 refused the same |
| UG17 | `data/session-secret` mode and value, when there is no `token.hex` (`pds/serve.mdk:721-731`) | **NOT closed**; served-by-L1. The file stays at the top of `data/` and is read there | P1 P2f refused after exit 0; P2g (mode 0600) `serve: session-token secret: data/session-secret` |
| UG18 | `hostingAdmit` (`pds/lib/hosting.mdk:135-149`) | by construction | one account |
| UG19 | the server blob budget (D-g) | not a refusal: a start over budget serves | D-g |
| UG20 | any "unreadable" refusal after a run as root | cannot be pre-applied (NB19: the runtime exposes no owner) | procedure step 3 runs the verb as `pds` |
| UG21 | any start read through a **relative link** among the six entries | **NOT closed, and the headline row**: the layout-1 server serves the link (P7 `old=LISTENING` for all six). The verb moves the link into `accounts/<did>/` with `rename` (`pds/shell/layout_upgrade.mdk:443-448`), where it dangles | P7: exit 0, then the start panics for `credential` and `blobs` and refuses for `head`, `sessions`, `preferences` and `blocks` |

Unknown top-level entries do not refuse the start. P1 P2l had `data/foo`, `data/lost+found`
and `secrets/foo`: the verb leaves all three at the top, exit 0, and the start serves. A three-field
sessions row (the format from before families) is read by the head (P6 V3:
`pds/shell/persist.mdk:262-266`; exit 0, start LISTENING).

### 12.2 The directory vintages a rehearsal needs

From `git log 61784331a -- pds/shell/persist.mdk pds/shell/blobfile.mdk pds/shell/eventlog.mdk
pds/shell/blockfile.mdk pds/lib/credential.mdk`, and `git log -S` on the admissions. The live
box's own commit is not known here (the owner's fact sheet, C2.2). Cost was measured twice on
the loaded box (load average 7 to 9): `61784331a` exported with `git archive`, cold `make
medaka` 110 s and then 91 s, `pdsd` build 23 s and then 22 s; `c2070b940` 132 s and 21 s. That
is **about 2 to 2.5 box-minutes per old binary**. Writing data through one over its XRPC takes
seconds (the last column). A hand-composed tree costs seconds.

| # | Vintage | How it arises | How to build it | Cost | Worth it | Measured |
|---|---|---|---|---|---|---|
| VN1 | `61784331a`, the last layout-1 commit | a box upgraded to the tip before MA2 | in the tree: `pds/fixtures/layout1/` | 0 | yes (have) | built 113 s (91 + 22); 1000 records and 50 blobs written in 4 s over `applyWrites` and `uploadBlob`; the gate's `LAYOUT1_PDSD` arm starts it over 41 layout-1 copies |
| VN2 | `c2070b940`, the first fixed-path layout-1 commit (2026-09-30) | a box that ran fixed paths from the start | old binary + the MA2 `01_build_layout1.sh` script | ~3.5 min | yes: the oldest binary that writes the live tree's current shape | built 153 s (132 + 21); 500 records and 20 blobs in 3 s; upgraded and served, every read identical (below) |
| VN3 | sessions before families (`f23b48ad3`, before `53e688404`), and before `superseded` rows (`813b3a25e`) | every format change predates VN2. An older file survives only on a box carried over from the flag layout with no session written since | hand-composed: cut each row to three fields | seconds | yes (P6 V3 already: served) | 6 gate rows |
| VN4 | `data/session-secret` and no `secrets/token.hex` | a box whose unit never passed `--token-secret` | hand-composed (P1 P2g) | seconds | yes | 1 gate row |
| VN5 | both `data/session-secret` and `secrets/token.hex` | the flag-layout procedure's `keygen` step | hand-composed | seconds | yes: `token.hex` wins, and the source must not change across the upgrade | 1 gate row |
| VN6 | a few thousand records | the live box | VN1's binary, or the head with `--init` plus a `createRecord` loop, then moved back by hand to layout 1 | ~5 min | yes: it times the verb's two repository verifications (before the lock and under it) against the 3 s lock window, and the admission's `loadBlobs` against `MemoryMax` | 1k, 4k, 10k and 30k records written in 3, 11, 32 and 466 s; the table below |
| VN7 | blobs, ~50 | the live box | as VN6, with `uploadBlob` | ~2 min | yes, combined with VN6 | 50 blobs of 20 kB in 1 s; in the same table |
| VN8 | a staged event-log entry | a crash between staging and promotion | hand-composed: copy the last entry to `events/.staged` (P6 V7, refused) | seconds | yes: it rehearses the remedy, which needs the OLD binary | 1 gate row (the remedy is the layout-1 server when `LAYOUT1_PDSD` is set) |
| VN9 | the live box's own commit | the fact sheet: `pdsd --version` on the box, `readlink /opt/pds/current` | old binary at that commit | ~3.5 min | the most | not measured: the fact sheet does not name the commit |
| VN10 | a box carried over from the flag layout (a binary before `c2070b940`) | the fact sheet says so | old binary + the "Upgrading from the flag layout" steps | ~5 min | only if the fact sheet says so | not measured |
| VN11 | `next ≤ 4` (the D-e `planned` path) | a log that never grew past the genesis events | hand-composed | seconds | low: graded purely by `layout_upgrade_test`, and the live log is far past 4 | not measured |
| VN12 | entries written before event kinds (`650922dd6`) | — | — | — | no: `eventLogRetentionSeconds` is 259200 (3 days), so they were pruned long ago | — |
| VN13 | operator shapes: `data/` a mount link, `lost+found`, a symlinked key | the fact sheet | hand-composed (P5, P8) | seconds | yes: P8 shows `data/` as a link serves after the upgrade; a symlinked key is CC3 | 2 gate rows |

Every admission the start makes (key, credential, sessions and token modes; credential and
sessions content; blob CIDs) is also made by the layout-1 binary from `ff10224ba` and
`2e108eb9f` (2026-09-09 and 09-13) on. So a vintage changes the answer only through a format
that the head reads differently from the box's binary. The sessions file is the one such format
on record, and the head reads all three of its formats (VN3).

**Measured through the built binary (VN6, VN7).** Each store was written by the layout-1
binary `61784331a` over its XRPC on 127.0.0.1 (one `createRecord`, then `applyWrites` batches
of 100 creates, then 50 `uploadBlob` of 20 kB, one `putPreferences`; the server started with
`--trusted-proxy` and each request given its own `X-Forwarded-For`, because the server's
writes class allows 60 requests a minute per identity). The head `pdsd` (stamped build) then
ran `upgrade-layout --plan`, the verb, and served the result. Times are seconds, the box was
shared and loaded, each row ran twice (run 1 / run 2). "Lock wait" is the 3 s the verb waits
for the layout-1 server's abandoned lock to go stale (every run printed `reclaimed after 3s`);
"re-plan" is from the verb's lock being taken to its first write, which is the interval LT1
says has no beat; "RSS" is the verb's own peak resident set (`ru_maxrss`).

| Records | Blobs | Blocks | `--plan` wall | Verb wall | Lock wait | Re-plan under the lock | Under the lock in all | RSS (MB) | Load at start |
|---|---|---|---|---|---|---|---|---|---|
| 1,000 | 50 | 1,329 | 0.18 / 0.15 | 3.47 / 3.36 | 3.22 / 3.15 | 0.21 / 0.16 | 0.25 / 0.21 | 22.2 / 22.0 | 8.7 / 8.4 |
| 4,000 | 50 | 5,367 | 0.52 / 0.46 | 4.07 / 3.96 | 3.57 / 3.48 | 0.48 / 0.45 | 0.50 / 0.48 | 40.6 / 40.6 | 8.0 / 7.5 |
| 10,000 | 50 | 13,193 | 1.17 / 1.18 | 5.47 / 5.34 | 4.14 / 4.20 | 1.29 / 1.11 | 1.33 / 1.14 | 67.6 / 67.7 | 8.1 / 9.5 |
| 30,000 | 50 | 40,755 | 4.08 / 4.10 | 10.98 / 11.33 | 7.19 / 7.47 | 3.72 / 3.83 | 3.78 / 3.86 | 141.2 / 138.0 | 4.2 / 3.9 |

Verdict against the 3 s window (LT1): the re-plan grows by about 0.12 s per thousand records, so
the window is overrun from about 25,000 records on this box and load; at 10,000 records it is
1.1 to 1.3 s. The overrun costs the run, not the data. A `--force-lock` run started 2.5 s
after the holder, over the 30,000-record store, so that its claim landed inside the holder's
re-plan, took the lock before the holder's first beat, and the holder printed its lost-lock line (`this process held data/.lock/gen.0, and
data/.lock/gen.1 now holds the directory … stopped before the next write. Run again once the
other process is gone: every step is resumable`), exit 1, with nothing written; the forced run
then upgraded the directory (exit 0, 11 steps). With no second process at 30,000 records the
verb finished (exit 0) and printed no lost-lock line. Verdict against `MemoryMax=512M`: the
verb's peak RSS is about 4 kB a record (22 MB at 1,000, 141 MB at 30,000), so 512 MB would be
reached near 120,000 records by a straight line through those points. The start's own
`VmHWM`, sampled just after `listening`, was 22.8, 32.3, 66.7 (51.0 in run 2) and 134.3 MB at the
four sizes: the same order as the verb's. The unit's cap is enforced by systemd on the
service; this box has no cgroup, so the numbers are observed, not enforced. A `--plan` is the
same repository verification without the lock: its wall time is the re-plan figure plus the
process start (0.15 against 0.16 at 1,000 records, 4.1 against 3.8 at 30,000).

**Measured: the vintages through the verb (VN1, VN2).** Each directory was written by the
named binary, `--plan` was run, then the verb, then the head `pdsd` started over it
(`--hostname`, no `--did`), and the reads below were taken from the old binary before the
upgrade and from the head one after:

| Old binary | Data written through it | Upgrade exit | Head start | Compared with what the old binary served |
|---|---|---|---|---|
| `61784331a` (VN1) | 1,000 records, 50 blobs, a preference, a session | 0, 11 steps | LISTENS, `blocks=1329 blobs=50` | identical: the record listing (`uri cid` of every record, sorted), `getRecord`, every blob's bytes (sha256), `getLatestCommit`, `getPreferences`, `describeRepo`; the `session-token secret: secrets/token.hex` line; the old refresh token still refreshes (HTTP 200) |
| `c2070b940` (VN2) | 500 records, 20 blobs, a preference, a session | 0, 11 steps | LISTENS, `blocks=667 blobs=20` | identical for the same reads; this binary prints no `session-token secret` line, so the proof that the secret did not change is the old refresh token refreshing (HTTP 200) |

The same comparison at 4,000, 10,000 and 30,000 records (VN1) was identical on every run.

### 12.3 What `upgrade-layout --plan` promises

Today `pdsd upgrade-layout --plan …` fails with `medaka upgrade-layout: unrecognized flag
'--plan' (known: --did, --handle, --force-lock)`, exit 1. The program name in that prefix is
`medaka`, not `pdsd`: the shared argument parser names it that way for every `pdsd` verb. The
verb already plans before the lock (`planNow`, `pds/shell/layout_upgrade.mdk:501`), so
`--plan` is that plan with the slice-1 admission added, printed and not applied.

| # | Promise |
|---|---|
| PL1 | It takes no lock and writes nothing. The tree is byte-identical, `.lock` included. It looks at the lock without taking it: a `.lock` that is not a directory is refused as the run refuses it, and a holder whose heartbeat is fresh is added to its output as a last line. `--plan` with `--force-lock` is a usage error |
| PL2 | It takes the flags the run takes (`--did`, `--handle`, and the `--hostname` PL6 adds) and makes every refusal the run would make before its lock, including every pre-application §12.6 adds. A `--plan` that exits 0 means the run's own plan, made the same way, passes |
| PL3 | Exit 0 with the steps, or with "already layout 2". Exit 1 with the refusal on stderr, or for a usage error |
| PL4 | It prints no secret: paths, the DID, the handle, counts and `genesis` values only |
| PL5 | It names, and does not refuse, every top-level entry of `data/` and `secrets/` that it leaves in place. The start ignores them (P1 P2l), and refusing `lost+found` on a mount root would leave no remedy |
| PL6 | The run and `--plan` take a required `--hostname`, so that UG5 is pre-applied. `account add` and `account import` already take one |

The exact output for the fixture (`pds/fixtures/layout1/`), one step per line:

```text
upgrade-layout --plan: data/ is layout 1; upgrading it takes 11 steps:
upgrade-layout --plan:  1. move secrets/key.hex to secrets/accounts/did:plc:rehearsallayoutone0001/key.hex
upgrade-layout --plan:  2. create data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  3. move data/head into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  4. move data/blocks into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  5. move data/blobs into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  6. move data/preferences into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  7. move data/sessions into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  8. move data/credential into data/accounts/did:plc:rehearsallayoutone0001/
upgrade-layout --plan:  9. write data/accounts/did:plc:rehearsallayoutone0001/handle: rehearsal.test
upgrade-layout --plan: 10. write data/accounts/did:plc:rehearsallayoutone0001/genesis: complete
upgrade-layout --plan: 11. write data/layout: 2
upgrade-layout --plan: left in place: data/events, secrets/token.hex
upgrade-layout --plan: the next start hosts did:plc:rehearsallayoutone0001 as rehearsal.test; nothing was written
```

A refusal is one line, `upgrade-layout --plan: <the run's refusal text>`, with exit 1. A
finished directory gives `upgrade-layout --plan: data/ is already layout 2; nothing to do`,
with exit 0. A resumed directory lists only the steps that are left, numbered from 1.

### 12.4 The lock tail

ROADMAP A3.2's reading is CONFIRMED, with one addition. `runLayoutUpgrade`
(`pds/shell/layout_upgrade.mdk:493-516`) uses `acquireDataLock` (`:505`), re-plans under it
(`:506`), and applies with `applyBeating` (`:510-515`). It does not use `acquireBeating`,
`requireSamePlan` or `lockFaultMessage` (`pds/shell/dirlock.mdk:428-435`, `:455-458`,
`:470-477`), which every other verb uses (`appliedUnderLock`,
`pds/shell/account_add.mdk:408-421`; also `account_import`, `account_export` and
`account_status`). `applyBeating` beats before every step, the first one included, so no write
happens without a held lock.

| # | What the upgrade lacks | Evidence |
|---|---|---|
| LT1 | a beat between taking the lock and the re-plan. The re-plan reads only, but it verifies the whole repository again, so on a big store it can outlast the 3 s window. The first step's beat catches the loss. **Measured (§12.2): 1.1 to 1.3 s at 10,000 records, 3.7 to 3.9 s at 30,000; with a second `--force-lock` run the holder printed the lost-lock line, exit 1, nothing written** | `:505-506` |
| LT2 | the uniform "changed under the lock" refusal. A plan made under the lock that differs is applied as it is. That is correct (nothing is built before the lock), but the verb is the only one whose wording differs | `:506-509` |
| LT3 | a lost lock printed with its remedy: `lockFaultDetail` drops "stopped before the next write. Run again once the other process is gone: every step is resumable" | `:511` |
| LT4 | **(addition)** a failed step is printed with neither the step nor the path, and with no remedy. A `data/head.tmp` directory fails the residue step after the key and all six entries have moved. The output is `upgrade-layout: Is a directory`, exit 1, on every re-run | P6 X2 |

**Decision: ADOPT** `acquireBeating`, `requireSamePlan` and `lockFaultMessage` with a
`stepName` for `UpgradeStep`. `LayoutRefusal`'s `UpgradeLockRefused` and `UpgradeWriteFailed`
become one `UpgradeLock (LockFault UpgradeStep)`, the shape `AddLock` has. The reason is LT4:
the owner reads this message live, in the middle of a one-way move, and the current text names
nothing. Adopting costs a few lines in one file. Under `requireSamePlan`, a plan that went from
"steps" to "done" while the lock was awaited is refused ("run again"), where today it answers
"already layout 2". The re-run gives the same answer, so the louder form is the adopted one.

The race the MA2 review reasoned through and did not run is argued here, not run. A head-binary
`serve` over a layout-1 directory refuses at `admitLayout BeforeLock`
(`pds/serve.mdk:1332`), before it takes the lock (`:1360`), so it cannot hold the lock during
an upgrade. A `serve` that reads `layout` just after U12 then finds the verb's lock with a fresh
heartbeat and refuses. The verb's generation is not released at exit, so every later start
reclaims it after 3 s and prints `reclaimed after 3s with no heartbeat from the previous
holder`; P6 shows this on every re-run. The rehearsal script must expect that line.

### 12.5 Class closure: the verb's own entries

From P5 to P9, through the built binary. The input was a fixture copy with one entry given one
shape. A hard link to a directory is not applicable (5 of 104 cases). "Start" is the base start
after an exit 0.

The table states the verb as the upgrade stands once its admission is the start's (one `<entry>`
row stands for each entry named in its first column), and `pds/test/upgrade_layout_e2e.sh`
asserts every row through the built binary: the exit code, the first stderr line, the tree
byte-identical on a refusal, `--plan` refusing in the same words, and the next start listening
after an exit 0. What the spike measured at its base is in the findings below (CC1 to CC9).

| Entry | Shape | Exit | First stderr line | Tree | Start after exit 0 |
|---|---|---|---|---|---|
| `head`, `credential`, `sessions`, `preferences`, `blocks`, `blobs` | relative or absolute link inside `data/` | 1 | `upgrade-layout: data/<entry> is a symbolic link, and the upgrade moves the account's entries by rename …` | identical | — |
| the same six | link out of `data/`, or dangling | 1 | `upgrade-layout: data/<entry> is listed but cannot be examined: data/<entry> is outside the granted authority ["data/*"]` | identical | — |
| anything beneath `blocks/` and `blobs/`: a shard directory, a block or blob file, a `.mime` sidecar, `.staging` | a link, wherever it points (the rename carries it one directory deeper, where a relative one dangles) | 1 | `upgrade-layout: data/blocks/<shard>/<file> is a symbolic link, and the upgrade moves the account's entries by rename …` (a link out of `data/`, or dangling: `… is listed but cannot be examined: …`) | identical | the layout-1 binary serves a relative link; the remedy is the entry itself in its place, and the re-run converges and serves the same listing and bytes |
| `head`, `credential`, `sessions`, `preferences` | fifo (`head` too: it no longer hangs) | 1 | `upgrade-layout: data/<entry> is not a regular file (a fifo, a socket or a device), and reading it would block or fail; remove it` | identical | — |
| the same four | wrong kind (a directory) | 1 | `upgrade-layout: data/<entry> is a directory, and a regular file is read there; move it aside` | identical | — |
| `blocks`, `blobs` | fifo, wrong kind | 1 | `upgrade-layout: data/<entry> is not a directory, and a directory is read there; move it aside` | identical | — |
| `data/events` | fifo, file | 1 | `upgrade-layout: data/events is not a directory, and a directory is read there; move it aside` | identical | the layout-1 binary refuses it too |
| `data/events/.staging`, `data/blocks/.staging`, `data/blobs/.staging` | file, fifo | 1 | `upgrade-layout: data/<store>/.staging is not a directory, and a directory is read there; move it aside` | identical | the start's sweep refuses the same, with this text |
| the same three | dangling, or out of `data/` | 1 | `upgrade-layout: data/<store>/.staging is listed but cannot be examined: … is outside the granted authority …` | identical | the start's sweep refuses the same, with this text (it panicked) |
| `data/layout.tmp`; `handle`, `handle.tmp`, `genesis`, `genesis.tmp` in `data/accounts/<did>/` | directory, fifo, link | 1 | `upgrade-layout: data/accounts/<did>/handle is not a regular file, and the upgrade writes a file there: move it aside, then run again` | identical | — |
| `data/accounts/<did>/status` | a value the start refuses | 1 | `upgrade-layout: data/accounts/<did>/status: status: not a status progress value …` | identical | — |
| any file entry | hard link | 0 | (none) | upgraded | LISTENING |
| `secrets/key.hex` | any link that resolves | 1 | `upgrade-layout: the signing key cannot be read as the next start reads it: secrets/key.hex is a symbolic link: put the key file itself there …` | identical | the layout-1 binary still serves |
| `secrets/key.hex` | dangling link | 1 | `… secrets/key.hex cannot be examined: secrets/key.hex is outside the granted authority …` | identical | — |
| `secrets/key.hex` | fifo (0600 or 0644), directory | 1 | `… secrets/key.hex is not a regular file` | identical | — |
| `secrets/key.hex` | mode 0644, absent | 1 | `… signing key secrets/key.hex is mode 0644 …` / `no signing key at secrets/key.hex …` | identical | — |
| `secrets/key.hex` | not hex, not 32 bytes | 1 | `… the signing key cannot be read as the next start reads it: signing key secrets/key.hex is not hex …` / `signing key secrets/key.hex: sign.secretKeyFromBytes: expected a 32-byte scalar in 1..n-1` | identical | — |
| `secrets/accounts/<did>` | a file, or a link out of the grant | 1 | `… the signing key cannot be read as the next start reads it: secrets/accounts/<did> is not a directory` (or `cannot be examined`) | identical | — |
| `data/session-secret`, with no `secrets/token.hex` | dangling, or out of `data/` | 1 | `upgrade-layout: the next start would refuse the session-token secret: data/session-secret cannot be examined: …` | identical | the start refuses the same by name (it panicked) |
| `--did` | more than 255 bytes | 1 | `upgrade-layout: hosting: account DID is <n> bytes: layout 2 names the account's directories for its DID …` | identical | — |
| `data/.lock` | a file, a dangling link | 1, and `--plan` 1 | `upgrade-layout: data directory data/: data/.lock is not a directory, so it cannot hold this directory's lock …` | identical | — |
| a live holder of `data/.lock`, and the pre-lock plan refuses | — | 1 | `upgrade-layout: data directory data/ is already locked by another process (data/.lock/gen.<n>, last heartbeat <s>s ago) …`, in place of what a plan made beside the holder's writes found | identical | — |
| `secrets/key.hex` | hard link | 0 | (none) | upgraded | LISTENING |
| `data/head.tmp`, `credential.tmp`, `preferences.tmp`, `sessions.tmp` | directory | 1 | `upgrade-layout: data/head.tmp is a directory where an interrupted replace leaves a staged file, and the upgrade removes that file: move the directory aside, then run again` | identical | — |
| `data/head.tmp` | link (any), fifo, hard link, a torn file | 0 | (none) | upgraded | LISTENING (the residue is unlinked) |
| `data/accounts` | link out, dangling | 1 | `upgrade-layout: data/accounts cannot be examined: data/accounts is outside the granted authority ["data/*"]` | identical | — |
| `data/accounts` | link inside `data/` | 0 | (none) | upgraded | LISTENING; `accounts` is a link |
| `data/accounts` | fifo, file | 1 | `upgrade-layout: data/accounts is not a directory` | identical | — |
| `secrets/accounts` | link that resolves | 0 | (none) | upgraded | LISTENING |
| `secrets/accounts` | dangling, fifo, file | 1 | `upgrade-layout: secrets/accounts/ cannot be examined: …` (`outside the granted authority`, `Not a directory`) | identical | — |
| `secrets` | fifo, file | 1 | `upgrade-layout: secrets is not a directory` | identical | — |
| `secrets` | dangling | 1 | `runtime error [E-PANIC]: secrets/token.hex is outside the granted authority ["secrets/token.hex"]` (the session-secret read, before the verb's own grading: CC6 left over) | identical | — |
| `secrets`, `data` | link that resolves (P8 for `data`) | 0 | (none) | upgraded | LISTENING |
| `data` | dangling | 1 | `upgrade-layout: data directory data/: data/ is outside the granted authority ["data/*"]` | identical | — |
| `secrets/password`, `secrets/accounts/<did>/password` | every shape | 1 | `upgrade-layout: secrets/password is still present beside the credential …` / `secrets/accounts/<did>/password is present beside the credential, or cannot be examined …` | identical | — |
| `data/events/.last` | link out, dangling, fifo, directory, garbage, absent | 1 | `upgrade-layout: eventlog: data/events/.last is listed but cannot be examined …` / `is not a regular file …` / `is a directory, and the last-entry pointer …` / `last-entry pointer is not a sequence number` / `the event log holds an entry numbered 1 or later that events/.last does not count …` | identical | — |
| `data/events` | link out of `data/` | 1 | `upgrade-layout: eventlog: data/events is listed but cannot be examined …` | identical | the layout-1 binary panics on it too |
| `data/events` | link inside `data/` | 0 | (none) | upgraded | LISTENING |
| `data/accounts/.deleted` | an empty directory, a file | 1 | `upgrade-layout: data/accounts/.deleted holds tombstones, which only account delete on a layout-2 data directory writes …` | identical | — |
| `secrets/accounts/.deleted` | a directory | 1 | `upgrade-layout: accounts/ and secrets/accounts/ already hold .deleted, not <did>: an earlier upgrade-layout run named another DID …` | identical | — |

The changed-input re-runs (rule f) are below. Each interruption is the state left after step
`Uk`: built by hand for U1, U3, U5 and U10 (each step is one `rename`), or by the binary's own
mid-run failure (X2, X3). Each was then changed and run again through the binary.

| Interrupted after | Changed | Re-run | Then |
|---|---|---|---|
| U1 | `secrets/key.hex` restored from the backup | exit 1, `KeyAtBothPaths`, identical | the layout-1 binary SERVES this state (P6 F1), taking writes at the top while a key copy sits under `secrets/accounts/`. §4's UP1 ("old binary refuses at the key") holds only until the key is restored. Converges: the re-run refuses until one copy is removed, then exits 0 and the start serves |
| U3 | the key restored | exit 1, `KeyAtBothPaths`, identical | the layout-1 binary refuses at `head`, identical; the copy removed, the re-run finishes, the start serves |
| U7 (`sessions` moved) | `data/sessions` restored from the backup | exit 1, `DoubledEntries`, identical | the copy removed, the re-run finishes, the start serves |
| U10 | a different `--handle` | exit 0, 3 steps; `handle` is the new one | by design (§4 UP10; the MA2 review's F4) |
| X2: a directory at `data/head.tmp` | nothing: the run is refused first, before any move | exit 1, `data/head.tmp is a directory where an interrupted replace leaves a staged file`, identical | the directory removed, the re-run exits 0 and the start serves |
| X3: the key a link | nothing: the run is refused first | exit 1, `secrets/key.hex is a symbolic link`, identical | the link replaced by the file, the re-run exits 0 and the start serves |
| P7: `data/credential` a relative link | nothing: the run is refused first | exit 1, `data/credential is a symbolic link`, identical | the link replaced by the entry, the re-run exits 0 and the start serves |

The rows are built by hand for U1, U3, U7 and U10 (each step is one `rename`); the three refused
rows cost nothing to interrupt. In the spike's base, X2 and X3 were the interruptions themselves:
X2 failed after every move, and X3 refused after two directories were created.

The same rule is now run at every step of the plan, by `pds/test/upgrade_layout_e2e.sh`. Each
state after `U0` to `U11` is built by hand (the plan's numbering: 1 the key, 2 the directories,
3 to 8 the six entries, 9 `handle`, 10 `genesis`, 11 the layout file; the hand-built `U11` state
is the verb's own finished tree, name for name and byte for byte), and inside the steps that
make several things (`secrets/accounts` made and the key not moved; `data/accounts` made and
the account directory not; a torn `handle.tmp`, `genesis.tmp`, `layout.tmp`). The input is
changed before the re-run: a different `--handle` at every step (the new one wins until the
layout file is written, and is ignored after it); the key put back after each step from 2 on
(`KeyAtBothPaths`, nothing written, then the copy removed); each moved entry put back at the
top (`DoubledEntries`, then the copy removed); a directory at `data/head.tmp` after `U5`
(refused, then removed). Every row asserts exit code, first stderr line, that a refusal leaves
the tree byte-identical, that the next start listens with the layout-1 counts, and that a run
more says "already layout 2" and writes nothing. Against the verb as it stood before its
admission (`e3998a35f`) the only new row that fails for a reason other than `--plan` is the `data/head.tmp`
one (CC5: `upgrade-layout: Is a directory` mid-run). A real `SIGKILL` loop kills the verb on
the fixture after each of 24 delays from 10 to 102 ms, then runs it again with the same changes;
the states it dies in depend on the box (one run: nothing moved, the key moved, and 2, 4, 5 and
6 entries moved with the account directories made, and finished), which is why the hand-built
rows are what cover each step. Run on the 4,000-record store (VN6) with 36 delays (12 over the
run's wall time, 24 after the first write, 0 to 45 ms), every killed run converged: killed before
any write (the 3 s lock wait), with the key moved, with the directories made, with 2, 4 and 6
entries moved, with `handle` and `genesis` written, and with the layout file written; the key was
restored before the re-run in the 9 runs where it had moved and the layout file was not yet
written, and each refused as `KeyAtBothPaths`; every start listened with the tree's counts.

**Findings.** Severity is on the `W-SEVERITY` scale.

| # | Finding | Severity | Sites a fix must cover together |
|---|---|---|---|
| CC1 | a link among the six entries is moved as a link. A relative one dangles (UG21). An absolute one, or one inside `data/`, is carried silently, so the account's entry points outside its directory. Out-of-grant and dangling `credential`, `sessions`, `preferences` and `blobs` pass the verb and fail the start | **S1** | `MoveEntry` (`pds/shell/layout_upgrade.mdk:443-448`); the plan must grade each of the six entries for kind and for being a link, the way `accountEntryLinked` (`pds/shell/layout.mdk:233-236`) and `accountEntriesRefusal` (`pds/shell/account_load.mdk:184-189`) do for an account directory |
| CC2 | `secrets/key.hex` as a link: observed and read through the link, then `rename` refuses after two directories were created. A refusal after a write, with no remedy in it | S2 | `observeLegacy :359`, `observeRepository :406-409`, `moveKey :462-474` |
| CC3 | the head file read without `requireRegularIn`: a fifo hangs the verb, where the start refuses. `checkRepository` is a second copy of `persistLoad` | S2 | `checkRepository` (`pds/shell/layout_upgrade.mdk:309-323`) against `persistLoad` (`pds/shell/persist.mdk:152-162`); share it, or call `loadRepo` |
| CC4 | a fifo `secrets/key.hex` at 0600 hangs the verb, and would hang the start too. At 0644 it is refused as a mode | S2 | `readHexBytes` (`pds/shell/layout.mdk:680-688`) has no kind check. It is shared with `readSessionSecret` (`pds/serve.mdk:746-749`), so the token secret and `data/session-secret` have the same hang. `keyFileIn` (`pds/shell/layout.mdk:583-589`) is the existing grader |
| CC5 | a residue that is a directory fails mid-run after every move: `upgrade-layout: Is a directory`, on every re-run | S2 | `RemoveResidue` (`:449-451`); grade the four residue names in the plan, or remove them with `removeEntryIn` (`pds/shell/datadir.mdk:145-160`); LT4 |
| CC6 | raw `fileExists` panics on a dangling or out-of-grant link at `secrets/key.hex`, `data/accounts`, `secrets/accounts` or `secrets`. This happens before any write, so it is safe, but it is a panic and not a refusal | S3 | `namesIn` (`:299-304`); `observeLegacy :359-360`; `ensureDirIn` (`pds/shell/datadir.mdk:168-177`, which also inspects `contains "exists"`); `readLayout` (`pds/shell/layout.mdk:158`), which the start shares |
| CC7 | `accounts/.deleted` is read as a foreign DID, with a message about "an earlier upgrade-layout run". `hostedAccounts` skips `.staging` and `.deleted`; the verb skips `.staging` only | S3 | `observeLegacy :375` against `pds/shell/layout.mdk:744` |
| CC8 | the four directories the verb creates are mode 0755: `data/accounts/`, `data/accounts/<did>/`, `secrets/accounts/` and `secrets/accounts/<did>/` (P1 `stat`). Procedure step 3 runs the verb without `umask 077`, which the `keygen` step uses | S3 | procedure step 3 (slice 3); `makeDir` takes no mode |
| CC9 | a hard link to the key (or any entry) survives outside the tree: the runtime exposes no link count | S3, not closable by the verb | the procedure's "no second copy" sentence names it |

### 12.6 Verdicts and amendments for the sprint's slices

No row lacks a converging rule, so the sprint is not stopped. The slices of ROADMAP B3 should
contain the following.

**Slice 1, `S-upgrade-plan-and-lock`.** It grows, as B3 warned it would if the table found a
real refusal. It is best split into 1a (the admission) and 1b (`--plan` and the lock tail).
- **1a. The law, stated in the verb's header and in PDS-DEPLOY:** "every refusal the next start
  would make for the account is made first, with nothing written" (UG rows). It is
  pre-applied, per entry, wherever each entry is (at the top or in `accounts/<did>/`, as
  `observeRepository` already chooses for `head` and `blocks`):
  - the kind and link grading of the six entries and the four residue names (CC1, CC3, CC5);
  - `loadRepo`, `loadBlobs`, `loadCredential` and `persistLoadPreferences` from
    `pds/shell/account_load.mdk` and `pds/shell/persist.mdk`, in place of `checkRepository`
    (UG10, UG15, UG16);
  - the sessions mode and `persistLoadSessions` (UG16);
  - `token.hex` or `data/session-secret`, through the start's own readers, called in
    `runUpgradeLayout` (`pds/serve.mdk:1693-1708`), since `pds/shell` cannot import
    `serve.mdk` (UG8, UG17);
  - `passwordBeside` for `secrets/accounts/<did>/password` (UG14);
  - `requireDidHostnameCase` against a new required `--hostname` (UG5, PL6);
  - a link at `secrets/key.hex` refused, and the key graded with `keyFileIn` before it is read
    (CC2, CC4);
  - the raw probes of CC6 replaced by `entryKindIn` and `keyFileIn`, as one set;
  - `.deleted` filtered as `hostedAccounts` filters it, and refused with its own message (CC7).
- **1b.** `--plan` to PL1-PL6 and §12.3's text. The lock tail as §12.4 decides it. A literal
  pin for the legacy-layout refusal text. The four `contains` inspections
  (`pds/shell/dirlock.mdk:258,345`, `pds/shell/datadir.mdk:177`, `pds/serve.mdk:944`). The
  style debt only in the files it touches.
- **Mutation controls:** dropping the link grading turns P7's relative-link row into a start
  panic after exit 0. Dropping the per-account password check turns UG14 into exit 0
  followed by a refused start.

**Slice 2, `S-upgrade-vintages-and-shapes`.** It builds VN2, VN4, VN5, VN6+VN7 and VN8, plus
VN9 when the fact sheet names it; VN3 and VN13 are hand-composed rows. Each is upgraded, then
served, then compared. VN6 records the verb's wall time, the time under the lock, and the
admission's peak RSS against `MemoryMax=512M`. §12.5's two tables become test rows that run
through the binary (`pds/test/serve_e2e.sh`, or a gate with a `shell-because:` header). Each
row asserts exit code, first stderr line, and byte identity for a refusal. A SIGKILL at each
step through the binary is still owed: MA2 did not do it, and neither did this spike.

**Slice 3, `S-rehearsal-script-and-procedure`.** As B3 says, plus:
- `umask 077` on the verb's step (CC8);
- `--plan` as the first command, with `--hostname`;
- the expected "reclaimed after 3s" lock line (§12.4);
- a sentence that a symbolic link among the account's entries, or at the key, is refused and
  how to replace it;
- the hard-link caveat (CC9);
- the old-binary remedy for X8 needing the OLD release kept installed until the upgrade is
  done.

The script compares the `serve: session-token secret:` line before and after (VN5).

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
| D-m | A `genesis` file is meaningful only against the log it was planned on. Replaced for imports by D-w: an import does not reset it to `unplanned`, because the genesis `#commit` is a creation commit and an imported repository was not created here (§11.3). |
| D-n | The stats server line keeps `active= unframed= subscriptions=` and gains `accounts=N`; `rev= blocks= blobs=` move to one `serve: stats account did=<did> ...` line per account. |
| D-o | `upgrade-layout` refuses a directory with no `credential` or with `secrets/password` present. |
| D-p | A hosted account's `status` file is one line: `<status> unplanned`, `planned <k> <S>` or `complete`, with `<status>` `active` or `deactivated`; an absent file is `active complete`. A tombstone's holds `deleted …` (§10.2). |
| D-q | One order for every owed event. The start emits the one open plan first, of any kind (genesis, status or tombstone). Then it emits the genesis quartets in DID order, then the status and tombstone events in DID order. At most one open plan exists across all three kinds (§10.3, §10.4). |
| D-r | No offline verb writes `events/` or an open plan. `deactivate`, `activate` and `delete` refuse over D's own open status plan. `delete` also refuses over D's open genesis plan, over a staged event-log entry, and over the last hosted account (§10.3, §10.5). |
| D-s | `delete` follows a fixed order. It commits with one `rename` into `accounts/.deleted/<did>`, then writes the tombstone's `status`. It then removes the content, unlinking each entry first and never following a link. The key and password files go last. An account whose `genesis` was `unplanned` gets a tombstone already `deleted complete`, and no event. Until the tombstone holds a `deleted` value, its progress is derived from its `genesis`. Nothing but the operator removes a tombstone (§10.3 T rows). |
| D-t | A non-active account's answer is decided once, from the endpoint's declaration, in both places a request is addressed to an account: `address` and `proxyCaller` (§10.1). |
| D-u | A bundle is `exports/<did>/`, holding `data/accounts/<did>/` and `secrets/accounts/<did>/key.hex` at the deployment's own relative paths, and never `sessions`, a password or residue. `export` builds it under `exports/.staging/<did>/` and publishes it with one `rename`; it never overwrites a bundle. The operator creates `exports/` at 0700, and both verbs refuse it absent or wider (§11.1). |
| D-v | An import admits the bundle with the start's own loaders under the bundle's key, and with `account add`'s predicates (`makeAccount`, the hostname case, `unservedDidWeb`, `accountCollision`, `sameDidIn` against the tombstones, naming the remedy). It also refuses a password left at `secrets/accounts/<did>/password`, a staged event-log entry, a different key already in place, a blob over the per-blob cap, and the per-account and server blob budgets (§11.2). |
| D-w | An import writes `genesis complete` and `status <T> unplanned`, `T` the bundle's status value (absent reads `active`), and discards the bundle's progress. It never carries `sessions` (§11.3). |
| D-x | An import places the key before the commit rename, by fs; a key already there equal to the bundle's (by decoded bytes) counts as done, and a different one is refused. `export` writes the bundle's key by fs too (§11.4). |
| D-y | Activation is three steps: `#account active=true`, `#identity`, then the `#sync` of the head. An imported active account owes the same announcement (§11.5). |
| D-z | `deactivate` and `activate` refuse over D's own unannounced status (`<T> unplanned`), as they refuse over an open plan: an import writes `<T> unplanned` for an account the log may never have announced, so cancelling it could leave an active account never announced (§10.2, §11.5). |
