# atproto PDS: hosting more than one account

**Status:** DESIGN (2026-11-16). MA1 (`pds-a-request-names-its-account`) is built on `pds-multi-account`; MA2 onward are not. Work lands on the long-running
branch `pds-multi-account` (cut from `1a46b2288`) until CI is available again. The
first sprint, `pds-a-request-names-its-account`, covers milestone MA1 below.

This amends [`ATPROTO-PDS-DESIGN.md`](ATPROTO-PDS-DESIGN.md): its "Multi-repository
(P14)" paragraph says the server hosts exactly one account through 0.1.0. That stays
true of every released binary until MA3 lands. Everything else in that document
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
  `pds/lib/handlers.mdk`'s `apply*` functions keep their signatures.
- The **server handler** receives the `Hosting` read-only and returns a `Response`.
  It has no successor to return, so a server-wide route cannot transition anything.

After an account handler returns, the seam writes the successor `Store` back under
the addressed account and reports which account that was, so the shell knows which
directory to persist.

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
- **Event log.** One log (MA-D10). Two things change.
  - *Recovery.* A staged entry is owed when its anchor is the head of **any**
    hosted repository. A commit CID covers the DID and the signature, so no two
    accounts share one and set membership is exact. The on-disk entry format does
    not change.
  - *Genesis events.* The quartet can no longer be located by sequence number,
    since a second account's quartet starts wherever the log happens to be. Each
    account records its own progress: before emitting step *k* it durably writes
    "*k*, planned at sequence *S*". On restart, a log whose next sequence is still
    *S* has not emitted step *k*, and one past *S* has. Nothing else appends
    between the plan and the emit, because both happen before the listener binds
    or inside one `applyRequest` sequence. This is `SPIKE-FIRST` in MA2: the
    crash matrix is written out and graded before the format is fixed.
- **Rate limits.** Unchanged in MA1–MA3: they key on the client identity, and the
  `updateHandle` limit is already per DID. A per-account login limit is a follow-up
  recorded in §9.
- **Startup.** Accounts are loaded one after another, with a lock heartbeat
  between accounts, since the unbeaten gap in `configure` otherwise grows with the
  account count.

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
secrets/
  token.hex                   the server's, optional, as today
  accounts/<did>/key.hex      the account's signing key
  accounts/<did>/password     bootstrap only, deleted after first start
```

- **The directory name is the DID.** A DID admits no `/` (`lib.atsyntax`), and it
  starts with `did:`, so it is never `.` or `..`. The function that forms the path
  takes an admitted `Account`, not a string. An operator can read the directory
  listing.
- **The set of hosted accounts is the listing of `data/accounts/`.** There is no
  separate roster to disagree with it. `--did` and `--handle` leave the command
  line; `--hostname` stays.
- **An account directory is a `DataDir`.** `shell.persist`, `shell.blockfile` and
  `shell.blobfile` take a `DataDir d` and work unchanged on an account's
  directory. See §10 for the probe of this claim.
- **Effects.** `serve`'s row changes from the literal `secrets/key.hex` and
  `secrets/password` to the pattern `secrets/accounts/*`. `data/*` is unchanged,
  and so is `pds.service`, which already grants `secrets/` read-only and `data/`
  read-write. `pds/capabilities/*.toml` and `sandbox_agreement_test` move with it.
- **Upgrade (MA-D8).** With the server stopped and a backup taken: create
  `data/accounts/<did>/`, move the seven account entries into it, write `handle`,
  `genesis` and `layout`, and move `secrets/key.hex`. `serve` refuses a directory
  with a top-level `head` and no `layout`, and names the section of
  `docs/ops/PDS-DEPLOY.md`. Every open session survives: tokens are signed by the
  server secret, which does not move. The procedure is rehearsed on a copy of the
  live directory before it is run on the original.

## 7. Identity and routing

One `did:web` account per hostname (MA-D2). For each one the operator points the
hostname at the box and adds it to the Caddy site, so that every hosted hostname
reverse-proxies to the same loopback port with `Host` passed through, which is
Caddy's default. The server then answers the two well-knowns by host (§4.2). An
account whose handle is a different domain resolves by DNS TXT, as today, or by
routing that domain here too.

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
  is verified on load. Measured, not assumed, in MA2.
- **One reactor thread** (P6) is now shared across accounts: one account's
  `getRepo` stalls every account's requests for its duration. The parent design
  accepts the number for one account; MA2 re-measures it with two.

## 9. Milestones

Each is one sprint. An account is hostable end to end after MA3.

| | Question | What lands | On-disk change |
|---|---|---|---|
| **MA1** | Does every request name its account before a handler runs? | `Hosting`, `PdsHost`, addressing, the two-handler seam, cross-account credential resolution, the login decoy, by-host well-knowns, the isolation tests. The shell threads a `Hosting` that holds the one account it loads today. Landed 2026-11-17. | none |
| **MA2** | Is an account one directory? | The §6 layout, per-account keys and signers, event-log recovery over many heads, per-account genesis progress, the upgrade procedure and its rehearsal, the server-wide blob budget. | yes |
| **MA3** | Can the operator add an account? | `pds account add` (offline, takes the data lock), `keygen` per account, `listRepos` paging, the deploy and Caddy documentation, a two-account end-to-end gate. | additive |
| **MA4** | Can an account stop being hosted? | Deactivate and delete, `#account` events with status, `getRepoStatus` states, backup and restore per account. | additive |
| **MA5** | Can an account be created over the wire? | `createAccount`, gated by an admin credential or invite codes. Depends on the answer to §1. | additive |

Recorded for later, in no milestone yet: a per-account login rate limit; `did:plc`
accounts (parent Phase 6); disk-backed blob reads (#4372); loading accounts on
demand.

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
