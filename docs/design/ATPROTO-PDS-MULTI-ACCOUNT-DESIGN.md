# atproto PDS: hosting more than one account

**Status:** PARTIAL (2026-11-17). MA1 (`pds-a-request-names-its-account`), MA2 (`pds-b-an-account-is-one-directory`), MA3 (`pds-c-an-operator-can-add-an-account`), MA4 (deactivate, activate and delete) and MA4b (`account export` and `account import`) are built on `pds-multi-account`; MA5 is not. Work lands on the long-running
branch `pds-multi-account` (cut from `1a46b2288`) until CI is available again. The
first sprint, `pds-a-request-names-its-account`, covers milestone MA1 below. After MA3 an
operator can add an account to a stopped server (§6, `docs/ops/PDS-DEPLOY.md`
§ "Adding an account"), and the server hosts every account `data/accounts/` lists.
After MA4 the operator can also deactivate, activate and delete one (§6, § "Deactivating or
deleting an account").
After MA4b the operator can export one account to a bundle and import it into this server or
another (§6, § "Backing up and restoring one account").

The crash matrix that grades the on-disk rules (row IDs G*, M*, R*, E*, UP*, X*; decisions
D-a to D-o) is [`ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md`](ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md).

This amends [`ATPROTO-PDS-DESIGN.md`](ATPROTO-PDS-DESIGN.md): its "Multi-repository
(P14)" paragraph says the server hosts exactly one account through 0.1.0. That stays
true of every binary released before `pds-multi-account` merges; a binary built from
that branch hosts the accounts `data/accounts/` lists and has `pdsd account add`.
Everything else in that document
(P1–P16) stands, and this design is written to keep P14 in particular: the pure core
still performs no I/O.

---

## 0. The design in one paragraph

Today the configured `Server` is one account and the `Store` is that account's state.
The redesign keeps the per-account `Store` and every per-account handler as they are,
and puts one new value above them: a `Hosting`, the set of hosted accounts with each
one's `Store`. **Every request names at most one hosted account, and which one is
decided once, at the seam, before any handler runs**, the same place and the same way
authentication is decided today. A handler is handed that one account's `Store` and
returns its successor, so it has no way to read or change another account. On disk,
each account gets its own directory, and that directory has the layout today's whole
data directory has, so the persistence code is reused per account rather than
rewritten.

## 1. Assumptions to check before reading further

These are adopted, not asked (§2), but they shape everything below, so they are
stated first where they are cheap to overturn.

- **Accounts are created by the operator.** There is no signup, no invite code and
  no email. `com.atproto.server.createAccount` is a later milestone (MA5) and is
  additive on this design.
- **A small number of accounts, all resident.** Every account is loaded at startup
  and held in memory, as the one account is today. The design targets a handful to
  a few dozen accounts on the current box. Loading accounts on demand is out of
  scope.
- **New accounts are `did:web`, one hostname each.** atproto supports only
  hostname-level `did:web` (`atproto.com/specs/did`, "did:web in AT Protocol":
  "only hostname-level `did:web` DIDs are supported: path-based DIDs are not
  supported"), so `did:web:pds.example.com:alice` is not available and each
  `did:web` account needs its own hostname routed to this server. `did:plc` stays
  Phase 6 of the parent design. The core treats a DID as opaque, so `did:plc`
  accounts are additive later.

If the intent is to host other people rather than a few accounts the operator
controls, the second and third assumptions are the ones that change: `did:plc`
moves ahead of MA4. MA1 and MA2 are the same either way.

## 2. Decisions

All adopted under decision-triage on 2026-11-16. Each names the question that
settled it and the alternative, so overturning one is a one-line reply.

| # | Decision | Settled by | Alternative not taken |
|---|---|---|---|
| **MA-D1** | Operator-provisioned accounts first; `createAccount` over XRPC later. | Q1: the parent design sequences every superset after its subset (P3), and a signup surface needs email, invites and takedown, none of which exist. | Invite-gated signup in the first milestones. |
| **MA-D2** | New accounts are `did:web`, one hostname per account; `did:plc` stays Phase 6. | Q1: standing ruling P2. The hostname-per-account cost is new information but a cost, not a blocker. | Pull `did:plc` genesis forward. |
| **MA-D3** | A request is addressed to one account at the seam; a handler receives one account's `Store`. | Q3: one mechanism, and cross-account access is unrepresentable in a handler rather than checked in each. Q2: the reference PDS's per-actor store has the same shape. | Hand every handler the whole account set and have each look its account up. |
| **MA-D4** | A gated route is addressed by its credential's subject and by nothing else. | Q1: follows from MA-D3. A gated route addressed by a request parameter is the confused-deputy shape §4.5 of the parent design already refuses for `atproto-proxy`. | Address writes by the body's `repo` and compare with the token afterwards. |
| **MA-D5** | One signing key per account. | Q1: each account's DID document names its own key, and rotating one is an identity change for that account alone. Q2: the reference PDS moved from one server-wide repo key to per-account keys. | One key signing every repo. |
| **MA-D6** | One session-token secret for the server; a token's verified `sub` names the account. | Q2: the reference PDS does this. Q3: the secret is the server's and `sub` is already a claim (parent §4.3). | A secret per account. |
| **MA-D7** | Per-account directories under `data/accounts/<did>/`, each laid out as today's `data/`. The event log, the lock and the session secret stay at the top. | Q3: one persistence mechanism, reused. An account is then one directory to back up, export or remove. | One shared content-addressed block store for every account. |
| **MA-D8** | The layout change is performed by the operator with the server stopped. `serve` refuses the old layout and names the procedure. Nothing migrates automatically. | Q1: the precedent in this tree (`docs/ops/PDS-DEPLOY.md` § "Upgrading from the flag layout": "Nothing is migrated automatically") and the rule that a refused run mutates nothing (#2659, #2906). | Migrate at startup. |
| **MA-D9** | Blobs stay in memory per account (Val, 2026-10-21), with a server-wide byte budget added so the sum cannot exceed the process's memory limit. | Q1: the standing ruling holds; the budget makes its cost explicit for N accounts instead of N times implicit. | Disk-backed blob reads now (#4372). |
| **MA-D10** | The firehose stays one log with one sequence for the whole server. | Q1: `subscribeRepos` is a per-PDS stream and every event already carries its DID. | A log per account. |

None survived triage as a question for Val. §1 lists the assumptions most likely to
be wrong.

## 3. What is single-account today

Checked at `1a46b2288`.

| Where | What it assumes |
|---|---|
| `pds/lib/server_core.mdk:172` | `Account = Account did handle hostname`: the hosted account and the server's own hostname are one value. |
| `pds/lib/server_core.mdk:238` | `Server e = Server Account Registry (Handler e)`: the server is configured with its one account. |
| `pds/lib/server_core.mdk:336` | `verifiedCredential` passes `accountDid account` to `verifyToken` as the expected subject. |
| `pds/lib/server_core.mdk:1468` | `classifyLogin` grades the password against the one stored credential, whatever the identifier. |
| `pds/lib/store.mdk:196`, `:127` | `Store = Store BlobHalf (Option Repo) Auth (List Json)`, and `Auth` holds the server's session-token secret beside the account's credential and sessions. |
| `pds/lib/handlers.mdk:514`, `:531` | `requireHostedIdentifier`/`requireHostedDid` compare a request's `repo`/`did` with the one account. They are the first parameter check in every read. |
| `pds/lib/handlers.mdk:1742`, `:1922`, `:2181` | `listRepos` answers at most one row, `resolveHandle` knows one handle, and the well-knowns answer for the one account whatever `Host` the request carries. |
| `pds/lib/handlers.mdk:1574` | `describeServer`'s `did` is the account's DID, which equals the server's only when the account is `did:web:<hostname>`. |
| `pds/shell/server.mdk:565` | `applyRequest` holds a `Ref Store` and persists `before`/`after` of that one `Store` into the one data directory. |
| `pds/shell/server.mdk:1951`, `pds/shell/egress.mdk:152` | One `ServiceSigner`, built from the one key, signs every service-auth token. |
| `pds/shell/server.mdk:833`, `:911` | `completeGenesisEvents` reads the event log's sequence number as the genesis step: events 1–4 are the one account's quartet. |
| `pds/lib/event_log_record.mdk:68` | `eventLogEntryOwed` compares a staged entry's anchor with the one repository head. |
| `pds/serve.mdk:848` | `configure` reads `--did`/`--handle`, one `secrets/key.hex`, one `data/head`, one `data/credential`. |

## 4. The pure core

### 4.1 Three values where there was one

`Account` splits, because it holds two things with different lifetimes.

- **`PdsHost`** (in `lib.server_core`): this server's own hostname, admitted as
  today. The server DID (`did:web:<hostname>`) and the two token audiences derive
  from it. One per process, fixed at startup.
- **`Account`** (moves to `lib.hosting`): one hosted account's DID and handle,
  admitted by the same `lib.atsyntax` validators. It no longer carries the hostname.
- **`Hosting`** (new, `lib.hosting`): the server's session-token secret and the
  hosted accounts, each with its `Store`. Its representation is private. It is
  indexed by DID (exact) and by handle (case-insensitive), and it refuses to admit
  a second account with a DID or a handle it already holds, so a lookup never has
  two answers.

`Store` keeps its meaning, one account's state, and loses one field: the session
secret moves up into `Hosting`, since it was always the server's (parent §4.3).

### 4.2 Addressing

Each route declares how a request to it names an account. The registry is the single
producer of that fact, as it already is for the auth policy.

| Class | The account is | Routes |
|---|---|---|
| by subject | the verified credential's subject | every gated route: the five writes, `uploadBlob`, `updateHandle`, `getSession`, `refreshSession`, `deleteSession`, `getServiceAuth`, the two preference routes, and a proxied forward |
| by `repo` | the `repo` query parameter, a handle or a DID | `com.atproto.repo.getRecord`, `listRecords`, `describeRepo` |
| by `did` | the `did` query parameter, a DID only | `com.atproto.sync.getRepo`, `getLatestCommit`, `getBlob`, `listBlobs`, `getRepoStatus`, `getRecord`, `getBlocks` |
| by login | the body's `identifier` | `createSession` |
| by host | the request's `Host` | `/.well-known/did.json`, `/.well-known/atproto-did` |
| server-wide | none | `describeServer`, `listRepos`, `resolveHandle`, `subscribeRepos`, `_health` |

Two rules make this safe rather than merely tidy.

**A gated route cannot declare an addressing class.** Its account is its credential's
subject by construction (MA-D4). The write routes still read the body's `repo`, but
only to refuse a request that names a repository other than the caller's own; it
never selects the `Store`.

**An address that names nobody is answered at the seam.** A missing or malformed
addressing parameter, an identifier no account holds, and a host no account answers
to are refused by the addressing function itself, with today's responses, and no
handler runs. This preserves today's order of checks, because the hosted-account
check is already the first parameter check in every read (§3), except on a hosted
account that holds no repository, where a refusal for the addressing parameter now
precedes `RepoNotFound` for the missing repository (only tests construct that state).

The by-host rule: `/.well-known/did.json` answers the document of the account whose
DID is `did:web:<host>`; failing that, the server's own document when `<host>` is
the PDS hostname; failing that, 404. `/.well-known/atproto-did` answers the DID of
the account whose handle is `<host>`, else 404. The host is compared without its
port and case-insensitively. Today both paths ignore `Host`, which is only correct
with one account.

### 4.3 The seam and the handlers

```
handle : Server e -> RequestContext -> Hosting -> Request -> <e> (Hosting, Response)
```

In order: route the request; resolve its credential; address it; dispatch. The
handler is now a pair.

- The **account handler** has today's `Handler` shape plus the addressed account:
  it receives one `Account` and one `Store` and returns a successor `Store`. All of
  `pds/lib/handlers.mdk`'s `apply*` functions keep their signatures, except the handlers
  that report a hosting status (MA4, below).
- The **server handler** receives the `Hosting` read-only and returns a `Response`.
  It has no successor to return, so a server-wide route cannot transition anything.

After an account handler returns, the seam writes the successor `Store` back under
the addressed account and reports which account that was, so the shell knows which
directory to persist.

**The hosting status (MA4).** A hosted account is `Active` or `Deactivated`
(`AccountStatus` in `lib.hosting`). It is kept in `Hosting` beside the account, and not
in `Store`, because it is a fact about the host, not about the repository. The seam
decides what a deactivated account is answered, once, before any handler runs. Each
endpoint declares, beside its auth policy and its addressing, whether it answers for an
inactive account (`AnswersWhenInactive`) or refuses (`RefusesWhenInactive`, the default for
a route that says nothing), because neither of the other two can tell `getSession` from
`createRecord` or `getRepoStatus` from `getRepo`. The proxy and service-auth path
addresses an account through `proxyCaller` and makes the same decision there. The
handlers that report a status (`getRepoStatus`, the `listRepos` row, `createSession`,
`refreshSession`, `getSession`) are handed it as `ServerView.accountStatus`, which is how
"all `apply*` keep their signatures" is amended: for exactly those handlers, and for no
other. The route-by-route answers are the crash matrix's § 10.1.

### 4.4 Resolving a credential across accounts

- **Session tokens.** Verify the MAC, the algorithm, the audience and the window
  under the server secret first. Only then read `sub`, require it to name a hosted
  account, and require the token's session to be open in **that account's**
  `Store`. `lib.jwt`'s verifier therefore stops taking the expected subject as an
  input and returns it as an output. Nothing acts on an unverified claim.
- **Inbound service tokens** (`uploadBlob`). The issuer has to be read before
  verification, because it selects the key, as it does for any verifier of an
  asymmetric token. The unverified `iss` selects a hosted account; the token is
  then verified against that account's repository key, with `iss` required to
  equal that account's DID.
- **Outbound service tokens** (proxying, `getServiceAuth`). The shell holds one
  signer per account and signs with the signer of the account the seam admitted,
  never one chosen by re-reading the request.

### 4.5 Login

`classifyLogin` runs before the seam so the password derivation is paid outside the
store transition. With many accounts it resolves the identifier first. A known
identifier is graded against that account's credential. **An unknown identifier is
graded against a fixed decoy credential at today's iteration count**, so naming
nobody costs the derivation a wrong password costs, and the verdict can match no
stored record. The refusal is byte-identical in both cases, as it is today.

### 4.6 The isolation law

This is the property the redesign must not lose, stated so a test can grade it. For
any `Hosting` with accounts A and B:

1. **I1, writes.** A request carrying A's credential leaves B's `Store` and the
   server secret identical, whatever its body, parameters, `Host` or
   `atproto-proxy` header say.
2. **I2, private reads.** A request carrying A's credential is never answered from
   B's sessions, preferences or credential.
3. **I3, credentials.** A token minted for A is refused where B's is required: an
   access or refresh token whose `sub` is A opens nothing in B, and a service
   token issued by A does not authenticate as B.
4. **I4, server-wide routes** return the `Hosting` they were given.
5. **I5, login.** An unknown identifier and a wrong password produce the same
   response bytes and the same derivation count.

I1, I2 and I4 hold by the handler types. I3 and I5 are what the two-account tests in
MA1 exist to grade.

## 5. The shell

- **State.** `Ref Hosting` in place of `Ref Store`. `applyRequest` stays one
  indivisible sequence. It persists the before and after `Store` of the account the
  seam reported, into that account's directory, through the existing
  `persistTransition`. A request that addressed no account persists nothing.
- **Signers.** A table of `ServiceSigner` by DID, built as each account is loaded.
- **Event log.** One log (MA-D10). Two things change. The crash matrix that
  fixes both is written out and graded: every crash point of per-account genesis,
  of `--init` and of the upgrade, with the on-disk state, what the next start
  does and why that converges (`ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md`; the
  finished facts are summarized under "The crash matrix" below).
  - *Recovery.* A staged entry is owed when it has no anchor or its anchor is
    the head of **any** hosted repository. A commit CID covers the DID and the
    signature, so no two accounts share one and set membership is exact. The
    on-disk entry format does not change. One guard is added: an owed entry
    whose sequence is below the log's next sequence minus one is refused, because
    promoting it would move the last-promoted pointer backwards and mint a second
    entry with an existing sequence. A lost pointer that leaves the entry's
    sequence past the next one is still recovered.
  - *Genesis events.* The quartet can no longer be located by sequence number,
    since a second account's quartet starts wherever the log happens to be. Each
    account records its own progress in its `genesis` file: before emitting step
    *k* it durably writes "*k*, planned at sequence *S*". The rule a start applies
    (the matrix confirmed it, with the three precisions below):
    - at most one account holds an open plan at any time, and a start resolves
      that account before any other account's step, whatever order the directory
      listing is in;
    - the log's next sequence, **predicted after recovery** (the staged entry's
      sequence plus one when recovery will promote it, the current next sequence
      otherwise), must then be *S* or *S*+1, and anything else refuses the start;
    - at *S*+1 the step was emitted, and an open plan for step 4 is then closed by
      writing `complete`, so a later append cannot leave it open for ever;
    - at *S* the step was not emitted, so the log must hold no entry numbered *S*
      (the lost-pointer check, generalized from sequence 1 to the plan's *S*),
      and it is emitted and the plan moves on.
    The plan is decided before any write of the start, so a refusal leaves the
    log and the secrets as they were (the ordering law, #2659). This replaces
    "one past *S* has emitted": that holds within one run but not across a crash
    and restart, because an account added while the server was stopped can put
    another account's quartet at *S*. The `genesis` file is one LF-terminated line:
    `unplanned`, `planned <k> <S>` (k in 1..4, canonical decimal integers) or
    `complete`, replaced durably (temp file, fsync, rename, fsync of the directory).
- **Startup.** Accounts load in ascending DID order with a lock heartbeat between
  accounts, since the unbeaten gap in `configure` otherwise grows with the account
  count. The listing is admitted before the lock: two DIDs equal ignoring case, or
  two handles equal ignoring case, refuse the start with the directory
  byte-identical. Under the lock, every read that can refuse runs for every account
  before the first write for any account: each account's supplied secrets, its
  repository, its blobs (each checked against its CID), its preferences and its
  sessions (refused wider than 0600), and every account's recovery and genesis
  plan. Only then are the session secret, any bootstrapped credential, recovery and
  the genesis events written. So a refusal for one account leaves every account's
  files as they were; what it changes is the lock generation it took and the
  `.staging` residue it swept, which no start reads. `--init` is a start of its
  own: it writes `layout` first, builds the account under
  `accounts/.staging/<did>/` and commits it by one directory rename, so a crash
  leaves either no account or a whole one.
- **The crash matrix**, summarized; the rows are in
  [`ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md`](ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md). Per-account genesis was model-checked
  over every durable write, allowing a crash between any two and a restart that hosts the
  same accounts in any order or one more added while stopped: 273 starts at one then two
  accounts and 3056 at two then three, none failing. The rule's mutations each fail a
  named test: "past *S*" instead of "*S* or *S*+1" is invisible to crash-only histories
  (after recovery the log is always at *S* or *S*+1), so it is graded on a damage row, a
  plan whose *S* is two or more behind the log; dropping the open-plan-first order
  refuses or loses steps; recovery that owes only the first head discards an owed entry
  anchored to another account's commit. The deleted sequence-located rule had a victim:
  with a second account's quartet starting past sequence 4, it emitted nothing for that
  account in layout 1, and the replacement emits all four.
- **Rate limits.** Unchanged in MA1–MA3: they key on the client identity, and the
  `updateHandle` limit is already per DID. A per-account login limit is a follow-up
  recorded in §9.

## 6. On disk

```
data/
  layout                      the layout version, "2"
  .lock/                      unchanged: one writer for the whole directory
  session-secret              the server's, when generated
  events/                     one log, one sequence
  accounts/<did>/
    handle                    the account's handle
    head  blocks/  blobs/     as data/ holds them today
    credential  preferences  sessions
    genesis                   genesis-event progress (§5)
    status                    the hosting status and its event's progress (absent: active)
  accounts/.deleted/<did>/    a deleted account's tombstone: its `status` file alone
secrets/
  token.hex                   the server's, optional, as today
  accounts/<did>/key.hex      the account's signing key
  accounts/<did>/password     bootstrap only: `account add` removes it as its last
                              step; with `serve --init` the operator deletes it
exports/                      made by the operator at 0700; only the account verbs read it
  <did>/data/accounts/<did>/  a bundle: the account's directory as above, without
                              `sessions`, `password` or residue
  <did>/secrets/accounts/<did>/key.hex
                              the account's signing key
```

- **The directory name is the DID.** A DID admits no `/` (`lib.atsyntax`), and it
  starts with `did:`, so it is never `.` or `..`. The function that forms the path
  takes an admitted `Account`, not a string. An operator can read the directory
  listing.
- **The set of hosted accounts is the listing of `data/accounts/`, minus `.staging`
  and `.deleted`.** There is no
  separate roster to disagree with it. `--did` and `--handle` leave the unit's
  command line and are accepted only with `--init`; `--hostname` stays. A
  directory whose name is not its account's DID, one without a `handle`, and two
  DIDs equal case-insensitively (their directories would collide on a
  case-insensitive filesystem) are each refused.
- **An account directory is a `DataDir`.** `shell.persist`, `shell.blockfile` and
  `shell.blobfile` take a `DataDir d` and work unchanged on an account's
  directory. See §10 for the probe of this claim.
- **Effects.** `serve`'s row changes from the literal `secrets/key.hex` and
  `secrets/password` to the pattern `secrets/accounts/*`. `data/*` is unchanged,
  and so is `pds.service`, which already grants `secrets/` read-only and `data/`
  read-write. `pds/capabilities/*.toml` and `sandbox_agreement_test` move with it.
- **An account has six entries**, not seven: `head`, `blocks/`, `blobs/`,
  `credential`, `preferences` and `sessions`, plus the `*.tmp` residue of an
  interrupted replace. `session-secret`, `events/` and `.lock` stay at the top.
- **Upgrade (MA-D8).** An operator-run verb with the server stopped and a backup
  taken: `pdsd upgrade-layout --did D --handle H --hostname X`, which `--plan`
  first prints without taking the lock or writing anything. It takes the data
  lock, refuses a staged event-log entry, moves `secrets/key.hex` first, `head` second, then the
  other five entries and the residue, writes `handle` and `genesis`, and writes
  `layout` last, so it is resumable after a crash at any step and a re-run reaches
  the tree an uninterrupted run reaches. `genesis` is `complete` when the log's
  next sequence is above 4 (a layout-1 log's next sequence IS its genesis step),
  and `planned <n> <n>` otherwise. The operator procedure is
  `docs/ops/PDS-DEPLOY.md` § "Upgrading to account directories". Every open
  session survives: tokens are signed by the server secret, which does not move.
  The procedure was rehearsed on a copy of a directory built by the layout-1
  binary with test-only secrets, and the original left byte-identical. It has not
  been run on the live directory; that rehearsal and the live upgrade are the
  operator's.
- **What `serve` refuses.** Any directory that is not fresh (holding nothing but
  `.lock`, or `.lock` and `layout.tmp`) and whose `layout` is not exactly `2` is
  refused, not only one with a top-level `head`: a partially upgraded directory
  whose `head` has already moved would otherwise look fresh. A layout-2 directory
  hosting no account is refused naming `--init`, and `--did` and `--handle` are
  taken only with `--init` (a fresh install creates its first account with `--init`
  or with `account add`). Each refusal is decided before the lock is taken and
  again under it, and leaves the directory byte-identical.
- **Adding an account (MA3).** `pdsd account add --did D --handle H --hostname X
  [--force-lock]`, with the server stopped. `keygen --key --did D --handle H` has
  already written the account's key, and `secrets/accounts/D/password` holds its
  password. The verb takes the data lock, so a running server refuses it with the
  directory untouched, and it refuses, before any write and again under the lock,
  every refusal the next start would make that names or depends on the added
  account: a DID already hosted, a DID that differs from a hosted one only by case,
  a handle that equals a hosted one ignoring case, `requireDidHostnameCase` (which
  is why `--hostname` is required), a key or password file wider than `0600`, a
  missing or empty one, and a layout-1 directory (which it sends to
  `upgrade-layout`). Two refusals are not made in full: the hostname-case check runs only
  against the verb's own `--hostname`, because `data/` does not record the
  server's (NB7), and files an add run as root writes cannot be told from the
  service account's (NB19). One refusal goes beyond the next start's: a `did:web`
  DID whose document this server can never serve, because a start would host it
  and serve no document for it (§7). It then builds the account under
  `accounts/.staging/D/` and publishes it with the one `rename` that creates every
  account (`createAccount`), leaves its `genesis` `unplanned`, and removes the
  password file last, after the credential that replaces it is durable. The next
  `serve` emits the account's genesis quartet through the per-account genesis
  machinery, after any open plan. It neither reads nor writes `events/`. On a fresh
  data directory it writes `layout` first, so `serve --init` and `account add` are
  two ways to make the first account, through one `createAccount`. A run
  interrupted after the commit and before the password's removal is finished by
  running it again. The row-by-row crash argument is
  [`ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md`](ATPROTO-PDS-MULTI-ACCOUNT-CRASH-MATRIX.md)
  § 9; `com.atproto.sync.listRepos` pages over the hosted accounts in DID order.
- **Deactivating, activating and deleting (MA4).** `pdsd account deactivate|activate|delete
  --did D [--force-lock]`, with the server stopped, in `account add`'s shape: observe, plan
  purely, refuse with nothing written, take the lock, observe and plan again, apply. No
  verb writes `events/`. Each writes the progress of the event the next start owes into
  `status`, one LF-terminated line (`<status> unplanned`, `<status> planned <k> <S>` or
  `<status> complete`, the shape of `genesis`), and the next start emits it through the one
  per-account plan that also orders the genesis quartets: the open plan of either kind
  first, then the quartets, then the status events, each in DID order. An absent `status`
  is `active complete`, which is what every directory written before this had. Announcing
  an account active takes three steps, in this order: `#account` with `active=true`, an
  `#identity` naming its DID and handle, and a `#sync` of its head; every other status event
  is one. `deactivate` and `activate` refuse an account whose `status` is `<status> unplanned`,
  as they refuse an open plan: no start has announced it, and a change over it would either
  lose that event or repeat it. A
  deactivated account is loaded exactly as an active one is (its key read, its repository
  verified, its sessions admitted), so `activate` is no second loading path, and only the
  seam's answers differ. `delete` takes the account out of the hosted set by one
  `rename` of its directory to `accounts/.deleted/D/`, writes `status` there, removes the
  content and then the account's key and password. It refuses while `events/.staged`
  exists (recovery runs before a directory is removed), and while it is the last hosted
  account (a start with none is refused). The tombstone is why a deleted DID is never
  hosted again by accident: `account add` refuses it, naming the tombstone, and to host
  the DID again the operator removes the tombstone by hand and adds it with a new key. A
  deleted DID answers as one never hosted (`RepoNotFound`, `404` on the well-knowns, the
  login decoy). Its past events stay in the log until the three-day retention sweeps them;
  nothing purges them. The row-by-row argument is the crash matrix's § 10;
  `docs/ops/PDS-DEPLOY.md` § "Deactivating or deleting an account" is the operator's
  procedure.
- **Exporting and importing an account (MA4b).** `pdsd account export --did D
  [--force-lock]` and `pdsd account import --did D --hostname X [--force-lock]`, with the
  server stopped, in the same shape. `exports/` is made by the operator at `0700`: no
  primitive gives a directory its mode, and a bundle holds a signing key, so the verbs
  refuse it if it is absent or wider, and never create it. Its authority is `FileRead` and
  `FileWrite "exports/*"` for `main` alone; `serve` and `pds.service` do not change, so the
  running server can never read a bundle. An export reads the account the way a start does
  (`shell.account_load`: the repository under its key, the blobs, the credential) and
  writes what those loaders return, never a file copy: the bundle is built under
  `exports/.staging/D/` and published by one `rename`, with `sessions`, `password` and
  residue absent by construction. It never overwrites a bundle. An import admits the
  bundle with the same loaders and refuses what the next start would refuse. It places the
  key first, builds the account under `accounts/.staging/D/` and publishes it by the one
  `rename` that creates every account, so a kill at any step is finished by running it
  again, and a re-run after the publish says the account is hosted. It writes `genesis`
  `complete` and `status` `<T> unplanned`, where `T` is the bundle's status (`active` when
  it has none), so the next start announces it as an activation does, and never emits a
  creation `#commit`: that event's `since` is null and its ops would claim that the latest
  commit created every record of a repository that was created elsewhere. The bundle's
  `genesis` and `status` progress, and any `sessions`, are discarded: a session token names
  the account but is signed by a server's own secret. An import refuses a DID that is
  hosted, and a DID that is tombstoned in any capitals, naming the remedy (remove the
  tombstone once its `status` is `deleted complete`, or start the server once if it is not
  yet); so restoring a hosted account from an older bundle is `delete`, a start, removing
  the tombstone, `import`, a start, and relays see `deleted` and then the activation. It
  refuses while `events/.staged` exists, because recovery decides a staged entry by the
  heads hosted when it runs. A bundle is the deployment's own layout restricted to one
  account, so one is cut out of a whole-directory backup with `tar -xpf`.
  `docs/ops/PDS-DEPLOY.md` § "Backing up and restoring one account" is the operator's
  procedure, and the crash matrix's § 11 the argument.

## 7. Identity and routing

One `did:web` account per hostname (MA-D2). For each one the operator points the
hostname at the box and adds it to the Caddy site, so that every hosted hostname
reverse-proxies to the same loopback port with `Host` passed through, which is
Caddy's default. The server then answers the two well-knowns by host (§4.2). An
account whose handle is a different domain resolves by DNS TXT, as today, or by
routing that domain here too.

The Caddy template shows the hostnames as one comma-separated address list on its one
site block, so every hostname gets the same hardening directives; a second block would
need each directive again, and `pds/test/deploy_config_lint_test.mdk` refuses a
Caddyfile with more than one. The operator's steps (DNS, the Caddy address list, the
certificate, then `keygen`, the password file and `account add`) are
`docs/ops/PDS-DEPLOY.md` § "Adding an account".

**What was checked.** Through the built `pdsd`, with a `Host` header standing in for
DNS and Caddy: each account's `did.json` and `atproto-did` answer by host, a `Host`
that differs from the account's by case (`BOB.example.com`), by a port
(`bob.example.com:443`) or by a trailing dot (`bob.example.com.`) answers the same
account, and a host no account holds is `404` on both well-knowns, while
`/xrpc/_health` answers `200` for it. `did.json`'s `serviceEndpoint` is the server's own
`--hostname`, not the account's. Caddy and DNS themselves are not exercised: those
steps are the operator's.

**Inferred, not run against a relay.** Because `serviceEndpoint` names the server's own
`--hostname`, a relay that crawls the server should need no request for the new
hostname. No relay was run to check it.

A hosted account whose DID is not a `did:web` on a routed hostname gets its
repository hosted and no document served, which is today's behavior for such a
`--did`.

## 8. Resources

- **Memory.** Resident size is the sum over accounts. Per-account blob bytes are
  capped at `maxAccountBlobBytes` (100 MiB) today against `MemoryMax=512M`, so
  three full accounts would exceed the unit's limit. A server-wide
  `maxServerBlobBytes` is graded at the same admission point, so an upload is
  refused rather than the process killed (MA-D9).
- **Startup time** grows with the sum of repository sizes, since every repository
  is verified on load. Measured in MA2: linear in the number of accounts at a fixed
  repository size, about 0.66 s of wall time and 0.8 s of CPU per 5000-record
  account (table below).
- **One reactor thread** (P6) is now shared across accounts: one account's
  `getRepo` stalls every account's requests for its duration. The parent design
  accepts the number for one account; MA2 re-measured it with two. A request for
  the second account waits for the first account's whole `getRepo` (about 180 ms at
  the size below), exactly as a request for the same account does, so a second
  account makes the stall reach more callers and not last longer.

**Measurements (MA2).** Taken 2026-11-17 at the `S-account-directory-mech` head on a
shared 12-core box (one-minute load average 5.0 to 5.8 throughout; timings are not
quiet-box figures), by `pdsd` built with `medaka build pds/serve.mdk -o pdsd`.

*Recipe.* Four accounts, `did:plc:measacct0000000000000001` to `…004`, each made in
its own scratch directory (never a production path; every secret generated for the
run):

```sh
mkdir -p acct$i/data acct$i/secrets && chmod 700 acct$i/data acct$i/secrets
(cd acct$i && pdsd keygen --key --did $DID --handle acct$i.test)
printf 'measurement password\n' > acct$i/secrets/accounts/$DID/password      # mode 0600
(cd acct$i && pdsd --hostname pds.test --port 0 --init --did $DID --handle acct$i.test)
                                # stopped once it prints "serve: listening on"; password deleted
zzsynth build-for one-collection acct$i/data/accounts/$DID 5000 50 $i $DID \
  acct$i/secrets/accounts/$DID/key.hex
```

`zzsynth` is a scratch copy of `pds/test/synth_repo_main.mdk` whose `build-for` takes the
account's DID and key file in place of the corpus's fixed ones, so each account's head
is signed by its own key; it is not part of the tree. Every account then holds 5000
records in one collection, 50 blobs and 6424 blocks, and `getRepo` is 1,103,682 bytes.
A directory of *n* accounts is composed by copying `acct1` whole and **moving** each
other account's `data/accounts/<did>/` into its `data/accounts/` and its
`secrets/accounts/<did>/key.hex` into its `secrets/accounts/<did>/`, then writing
`unplanned` into the moved account's `genesis`.

*Composed-directory check.* Serving the 2-account composition once (`pdsd --hostname
pds.test --port 0 --force-lock`) took the log from 4 entries (account 1's quartet) to 8,
and the new four are `#identity`, `#account`, `#commit`, `#sync` at sequences 5 to 8, each
naming account 2's DID; account 2's `genesis` went from `unplanned` to `complete`. A second
serve of the same directory left the log at 8 entries, so the second account's quartet is
emitted exactly once. stderr was empty on both runs, and the stats output showed
`serve: stats active=0 unframed=0 subscriptions=0 accounts=2` followed by one
`serve: stats account did=… rev=… blocks=6424 blobs=50` line per account.

*Startup, 1, 2 and 4 accounts.* Each directory is served once to emit its quartets, then
started three times, round-robin across the three sizes, with `--force-lock` (so the wait
for a stopped holder's heartbeat is not counted). Wall time is from process spawn to the
`serve: listening on` line; CPU time is user plus system from `/proc/<pid>/stat` read when
that line appears (10 ms resolution; it exceeds wall time, so more than one thread was
running, which this measurement does not break down).

| Accounts | Wall, three runs (s) | Wall min / median | CPU, three runs (s) | CPU min / median |
|---|---|---|---|---|
| 1 | 0.827, 0.728, 0.664 | 0.664 / 0.728 | 1.00, 0.84, 0.80 | 0.80 / 0.84 |
| 2 | 1.357, 1.375, 1.312 | 1.312 / 1.357 | 1.62, 1.63, 1.59 | 1.59 / 1.62 |
| 4 | 2.810, 2.629, 2.633 | 2.629 / 2.633 | 3.49, 3.34, 3.36 | 3.34 / 3.36 |

*Stall.* A server over the 1- and the 2-account directories (`--trusted-proxy`, a distinct
`X-Forwarded-For` per request so no rate limit is charged), three rounds each: fifteen
`com.atproto.sync.getLatestCommit` requests for the other account while idle, one
`getRepo` for account 1 alone, then seven rounds of a `getRepo` for account 1 started on a
thread with a `getLatestCommit` for the other account issued 3 ms later, timed to its
answer (the "other account" is account 1 itself in the 1-account run).

| Accounts | `getRepo` alone (ms), rounds 1-3 | Other request idle, median (ms) | Other request during `getRepo`, median / max per round (ms) |
|---|---|---|---|
| 1 | 173.7, 170.0, 200.9 | 0.3 | 178.5 / 185.7, 182.7 / 194.1, 192.6 / 203.7 |
| 2 | 232.3, 209.5, 200.4 | 0.4 | 178.7 / 196.8, 177.6 / 195.8, 186.2 / 206.5 |

The other account's request answers within a few milliseconds of the `getRepo` finishing
(the `getRepo` itself took 182, 181 and 190 ms in the same rounds): it waited for the
whole export, so the stall is confirmed and is the same length as for one account.

## 9. Milestones

Each is one sprint. An account is hostable end to end after MA3.

| | Question | What lands | On-disk change |
|---|---|---|---|
| **MA1** | Does every request name its account before a handler runs? | `Hosting`, `PdsHost`, addressing, the two-handler seam, cross-account credential resolution, the login decoy, by-host well-knowns, the isolation tests. The shell threads a `Hosting` that holds the one account it loads today. Landed 2026-11-17. | none |
| **MA2** | Is an account one directory? | The §6 layout, per-account keys and signers, event-log recovery over many heads, per-account genesis progress, the upgrade verb and its rehearsal, the server-wide blob budget. Landed 2026-11-17. | yes |
| **MA3** | Can the operator add an account? | `pds account add` (offline, takes the data lock), `keygen` per account, `listRepos` paging, the deploy and Caddy documentation, a two-account end-to-end gate. Landed 2026-11-17. | additive |
| **MA4** | Can an account stop being hosted? | Deactivate, activate and delete as operator verbs, `#account` events with status, the `getRepoStatus`, `listRepos` and session states, the tombstone. Landed 2026-11-17. Backup and restore per account: MA4b. | additive |
| **MA4b** | Can one account be backed up and restored? | `account export` and `account import`; the bundle under `exports/`; an import writes `genesis` `complete` and `status` `<T> unplanned` instead of resetting `genesis`; activation announces `#account`, `#identity` and `#sync`; a restore brings back a tombstoned DID only after the operator removes the tombstone. Landed 2026-11-18. | additive |
| **MA5** | Can an account be created over the wire? | `createAccount`, gated by an admin credential or invite codes. Depends on the answer to §1. | additive |

Recorded for later, in no milestone yet: a per-account login rate limit; `did:plc`
accounts (parent Phase 6); disk-backed blob reads (#4372); loading accounts on
demand; `takendown` and `suspended` as further `AccountStatus` values (nothing
produces either: no verb or route sets one, the `status` file refuses both words,
and the event type the server had for `suspended` was deleted, so there is no
producer to design a state for); a verb that removes a tombstone (hand removal stays).

## 10. Claims probed while writing this

- **An account directory can be a `DataDir d`.** Probed at `1a46b2288` with
  `medaka check`: `accountDir (DataDir root) name = DataDir "\{root}accounts/\{name}/"`
  checks at the type `DataDir d -> String -> DataDir d`, and a caller passing the
  result to `persistHasHead` keeps the row `<FileRead "data/*">`. Control: the same
  function building `"elsewhere/\{name}/"` is rejected (`reaches "elsewhere/*" where
  only d is admitted`), so the check is the one doing the admitting.
- **The hosted-account check is the first parameter check in every read**, so
  addressing at the seam does not reorder any refusal: read off
  `pds/lib/handlers.mdk` at `:1367`, `:1462`, `:1513`, `:1595`, `:1610`, `:1626`,
  `:1695`, `:1761`, `:1811`, `:1905`. The one reordering is on a `Store` with no
  repository at all, which only tests construct.
- **Only hostname-level `did:web` is valid in atproto**: quoted in §1 from
  `atproto.com/specs/did`, fetched 2026-11-16.
