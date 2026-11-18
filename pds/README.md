# pds/

A Bluesky PDS (Personal Data Server) written entirely in Medaka, from the HTTP
framing and the cryptographic primitives up. It implements the AT Protocol
server a Bluesky account lives on: signed repository commits, the record, blob,
sync, identity, and session endpoints, and the well-known paths.

It is **live at `pds.medaka-lang.dev`**, hosting the language's own Bluesky
account. It hosts the accounts `data/accounts/` lists, one directory per DID, each with its signing key under `secrets/accounts/<did>/`; `--init` or `pdsd account add` creates the first, and `pdsd account add` adds each later one with the server stopped (docs/ops/PDS-DEPLOY.md § "Adding an account"); `pdsd account deactivate`, `activate` and `delete` stop and resume hosting one, also with the server stopped (§ "Deactivating or deleting an account"); `pdsd account export` writes one account to a bundle and `pdsd account import` hosts one from a bundle, in this data directory or another server's (§ "Backing up and restoring one account"). One operator runs it, behind a same-box reverse proxy, for every account it hosts. The live instance still runs the layout-1 build until its operator upgrades the directory (2026-11-17). It runs loopback-only behind a reverse proxy, and it is
experimental: read the two caveat lists below before relying on any of it. The
write-up of how it was built is [docs/blog/pds.md](../docs/blog/pds.md).

## Build and run it locally

Build the compiler first (see the [README](../README.md#install)), then:

```sh
./medaka build pds/serve.mdk -o pdsd
./pdsd --version
```

Serving needs a data directory and secrets; the first run also needs the DID
and handle of the account to create (`--init --did D --handle H`, once).
`docs/ops/PDS-DEPLOY.md` walks through generating the secrets with `pdsd keygen`
and every `serve` flag, and is the operator's document; a data directory
written before account directories is upgraded with `pdsd upgrade-layout`, as
its "Upgrading to account directories" section says. `serve` binds loopback
only, with no flag to change that, and terminates no TLS: a reverse proxy on the
same machine does that.

The in-language test suites run with `medaka test`, for example
`./medaka test pds/test/vector_provenance_test.mdk`. The "Running the gate
locally" section under Contributor notes has the native and all-engines forms.

## What has and has not been checked

Nobody should rely on this code for anything that matters yet. These are the
blog post's two honest-caveat lists, carried over with one sentence scoped to
its section.

### Crypto: the current blind spots

Hand-rolled cryptography, checked against outside answer keys (NIST, Wycheproof,
libsecp256k1, Bluesky's own code) and a Valgrind Memcheck constant-time probe.
If anyone wants to use these in something that actually matters, they have been
warned. _Caveat emptor_.

- **No cryptographer has reviewed this.** Everything in this section is just testing. Nobody with real crypto expertise has read
  through the code, and that's a major shortcoming of the current state of the project.
- **Memcheck only sees branches and memory lookups.** It can't see instructions whose running time depends on
  their inputs, like division or some multiplications on certain CPUs. Hardware-level attacks like speculative
  execution and physical ones like power analysis are out of scope too, as they are for nearly all software checks.
- **The garbage collector is switched off during the check.** Medaka's garbage collector scans memory and makes
  decisions based on what each value looks like, so a number derived from the key sitting in memory could in
  principle influence it. That's a known gap that hasn't been measured yet.
- **The Memcheck check only covers the signing key.** The session-token secret and the password check use a
  constant-time comparison function, but it isn't under the same Memcheck test.
- **Only the native build is covered.** The constant-time claim is for the compiled native binary, which is what
  actually runs the PDS. The interpreter and the WebAssembly build make no such promise.
- **It's a sample.** Memcheck runs three test keys on one machine architecture, in a test binary that's linked
  slightly differently from the deployed one. Constant-time code should take the same path for every key, so
  this matters less than it sounds, but it's still a sample.

The blog's own estimate: the primitives likely have a number of smaller
undiscovered security bugs, and the author is fairly confident they have no
major holes. Each cryptographic claim, the gate that checks it, and what is not
claimed are listed in [docs/ops/PDS-CRYPTO-CLAIMS.md](../docs/ops/PDS-CRYPTO-CLAIMS.md).

### Effects: the caveats

The server's type says what it may touch, and `medaka manifest` prints that as a
checked-in capability manifest that a test compares with the systemd unit.

- **These are upper bounds.** A manifest says what the server could do, not what it will do on any given request.
- **`Net` only knows about addresses.** `"127.0.0.1"` limits which addresses the code passes around, not which
  ports, and host names aren't normalized.
- **A custom effect is only as trustworthy as the module that defines it.** `Sign` means something because
  `SecretKey` is opaque and only one module can open it. The built-in effects are enforced by the compiler
  and standard library, but for custom effects you need to trust that the implementer didn't leave any holes
  or bugs that let you execute an effect without the corresponding effect type.

Security findings go through [SECURITY.md](../SECURITY.md).

## Contributor notes

Everything below is the contributor-facing ledger: what each module is, which
gate holds each claim up, and how to run it.

The self-hosted atproto PDS (Personal Data Server) written in Medaka. The pure
core covers strict secp256k1 signing and `did:key`, canonical DAG-CBOR/CIDs, the
atproto MST, verified CAR/block storage, signed repository transitions, strict
HTTP/1.1 framing, structural XRPC routing, explicit immutable handler state, and
the nine atproto record/sync/identity endpoints, `applyWrites` as one signed
commit, the blob routes (`uploadBlob`/`getBlob`/`listBlobs`) with on-disk
persistence, the four session endpoints
(`com.atproto.server.{createSession, refreshSession, deleteSession,
getSession}`), plus the two well-known paths.

`pds/serve.mdk` serves that core over a TCP listener: it admits a configuration,
rehydrates or initializes the account repository, and hands
`pds/shell/server.mdk`'s accept loop a listener and the shared `Ref Store`.
`pds/test/serve_e2e.sh` grades it end to end (queries, pipelining, keep-alive, a
chunked-transfer write, every one of the nine XRPC NSIDs and both well-knowns
driven over the socket, a malformed request, an over-cap body, the
idle-connection timeout, and restart-and-resume across a process boundary), and
`pds/test/lib_boundary_test.mdk` proves the `pds/lib` ⇄ `pds/shell` boundary holds (no
`pds/lib` import of `pds/shell`, every `pds/lib` export explicitly signed, and no
such signature naming a host effect — the signature check is what stops an
unannotated export from carrying an inferred effect row past the effect check). The server
listens on loopback, `127.0.0.1`, and nowhere else: the address is
`shell.server`'s `listenAddress`, not a flag, and a reverse proxy on the same
box terminates TLS in front of it, because nothing here terminates TLS itself.

Authentication gates the writes, `updateHandle`, and the three session routes that need it — the
five record/blob writes, `updateHandle` and `getSession` require a valid access token,
`refreshSession`/`deleteSession` require a valid refresh token, and
`createSession` is the public login that issues both — while the eight reads,
`resolveHandle`, and the two well-knowns stay public.

See `docs/ops/PDS-DEPLOY.md` for what exposing this server past localhost
requires, `docs/design/ATPROTO-PDS-DESIGN.md` for the full design, and
`pds/HISTORY.md` for how the tree got here.

### Architecture overview

A stranger arriving fresh gets the most out of these in this order:

1. **`docs/design/ATPROTO-PDS-DESIGN.md`** — why the project exists, the locked
   decisions (§0), and the phase-by-phase design. Read this first; it answers
   "why does this look like this" before any code does.
2. **This file's "Layout" section, below** — the module map: what lives in
   `pds/lib/` (pure, no I/O — P14) versus `pds/shell/` (native-only effectful
   adapters), and the one-way dependency between them.
3. **`docs/ops/PDS-DEPLOY.md`** — how to run it: the systemd unit, Caddy in
   front of it, secrets, backup/restore, and the versioned-binary rollback
   procedure. This is the operator's document, not the reader-of-code's.
4. **The subject sections further down this file** — the protocol core, the
   endpoints, storage and state, rate limiting, the cryptographic primitives,
   the answer keys they are graded against, and the CI classification policy.
   Each carries the gate that holds it up.
5. **`pds/HISTORY.md`** — the phase-by-phase build log: which phase and which
   issue each of those landed under, and which claims about this tree have since
   been retired. It states nothing about what holds now; this file does.

The shape in one sentence: a pure core (`pds/lib/`) that performs no I/O
(P14) is driven by a thin native shell (`pds/shell/`, `pds/serve.mdk`) that
owns the socket, the filesystem, and the signing key — so the entire protocol
and crypto surface is doctestable and runs on all three engines, while only
the shell is native-bound.

### Layout

- `pds/medaka.toml` — project root marker (`[package]` only; no `entry` — see
  below).
- `pds/lib/` — pure library modules. Pure means no host effect: an exported
  signature's row may name only the three labels the core declares for
  spending its secrets, `Sign` (`pds/lib/sign.mdk`, the repo key, indexed by
  `"commit"` or `"service-auth"`), `Mint` (`pds/lib/jwt.mdk`, the session key,
  indexed by `"access"` or `"refresh"`) and `Kdf` (`pds/lib/pbkdf2.mdk`, every
  PBKDF2 iteration), plus row variables; `lib_boundary_test.mdk` check 2
  enforces it. Production modules under this directory
  may not import exported identifiers
  ending in `ForTest`, selectively or through `.*`, nor alias a module that
  exports any such identifier; `opaque_field_scalar_test.mdk` derives and enforces
  that deployment boundary while observing the allowed test-only consumers
  under `pds/test/`.
- `stdlib/http.mdk` and `pds/lib/xrpc.mdk` — bounded HTTP/1.1 framing,
  deterministic responses, body/query policy, and structural XRPC routing. The
  framer and its framing/body ceilings are stdlib; only the XRPC routing on top
  of them is atproto-specific.
- `pds/lib/store.mdk` and `pds/lib/server_core.mdk` — opaque immutable state
  (blob blocks plus the configured account's repository — see "The Store is
  secret-bearing") plus configured pure composition from request bytes to
  successor state and response bytes.
- `pds/lib/handlers.mdk` — every atproto endpoint this PDS serves over that
  state: the five record/blob-write procedures
  (`createRecord`/`putRecord`/`deleteRecord`/`applyWrites`/`uploadBlob`), the
  eight read/sync/identity queries (`getRecord`/`listRecords`/`describeRepo`/
  `sync.getRepo`/`sync.getLatestCommit`/`sync.getBlob`/`sync.listBlobs`/
  `identity.resolveHandle`), and the two non-XRPC well-known paths.
- `pds/shell/` — native-only effectful adapters. `pds/shell/datadir.mdk` is
  the data directory, fixed at `data/` under the working directory: every
  shell function that reaches the disk takes its `DataDir`, so their rows
  name the `data/*` subtree rather than the bare file labels.
  `pds/shell/blockfile.mdk`
  stores blocks as flat sharded CID-to-bytes files (design row P7),
  `pds/shell/persist.mdk` persists and reloads the account repository's head
  commit, `pds/shell/blobfile.mdk` does the same for the blob half under a
  `blobs/` directory SIBLING to `blocks/` (a blob is not part of the signed
  block graph), `pds/shell/dirlock.mdk` is the single-writer lock that keeps
  two processes off one data directory, and `pds/shell/server.mdk` is the
  accept loop and the
  per-connection HTTP/1.1 lifecycle. The dependency runs one way only: a shell
  module may import `pds/lib/`, and no `pds/lib/` module may ever import
  `pds/shell/` — the pure core performs no I/O (P14), so reconstruction logic
  lives in `pds/lib/repo.mdk`'s `repoFromBlocks` and the shell stays a thin
  effectful wrapper. No signing key can reach a file through this directory:
  nothing here takes a `SecretKey`, `blockfile.mdk`, `blobfile.mdk` and
  `persist.mdk` take neither a `SecretKey` nor a `Repo`, and `server.mdk`
  reaches a `Repo` only to export the block graph the account's own head
  already names.
- `pds/serve.mdk` — the entry point. It admits every configuration value before
  binding anything, rehydrates the repository from disk under the configured
  signing key, and hands `pds/shell/server.mdk` a listener and the one
  `Ref Store` all connection tasks share. Its `main` dispatches to `keygen`,
  `--version` or `serve`; `serve` runs `configure` in one synchronous step and
  then hands the serving loop to the async scheduler (`runAsyncMain`), so
  `medaka build pds/serve.mdk` produces a program the scheduler drives. There is no `--data` flag: the server serves
  `data/` under its working directory, which must already exist.
  The listener is bound by `shell.server`'s `bindAddress` at the fixed
  loopback address, so its type is `Listener "127.0.0.1"` and every
  connection it accepts is charged `Net "127.0.0.1"`; there is no bind flag.
- `pds/capabilities/` — the checked-in capability manifests: `main.toml` is
  `medaka manifest pds/serve.mdk`, and `serve.toml` is the same with
  `--fn serve`. See "What the server is allowed to do".
- `pds/test/` — in-language `medaka test` suites (`*_test.mdk`) plus gate
  scripts that run them (`*.sh`). Every gate must be placed explicitly in
  exactly one `ci.yml` shard by measured cost; directory location alone does
  not enroll it.

`pds/medaka.toml` intentionally has no `entry` key: the manifest reader
(`compiler/driver/loader.mdk`) never reads `entry` — its only job is to mark
the project root so `pds/test/*.mdk` and `pds/serve.mdk` can
`import lib.<mod>`. `pds/serve.mdk` is therefore named by path, not by the
manifest, and is not called `pds/main.mdk` for that reason.

### What the server is allowed to do

`pds.service` runs `pdsd` with no subcommand, which is `serve` in
`pds/serve.mdk`. Its row is everything the running server may do:

```text
serve : List String ->
  <Clock, FileRead "data/*", FileRead "secrets/accounts/*", FileRead "secrets/token.hex", FileWrite "data/*", Kdf, Mint {"access", "refresh"}, Net "127.0.0.1", Rand, Sign "commit", Sign "service-auth", Signal, Stderr, Stdout> Unit
```

`medaka manifest pds/serve.mdk --fn serve` prints that row as
`pds/capabilities/serve.toml`:

```toml
[package.capabilities]
Clock = true
FileRead = ["data/*", "secrets/accounts/*", "secrets/token.hex"]
FileWrite = "data/*"
Kdf = true
Mint = ["access", "refresh"]
Net = "127.0.0.1"
Rand = true
Sign = ["commit", "service-auth"]
Signal = true
Stderr = true
Stdout = true
```

The unit's sandbox confines the writes and the dials from the operating
system's side:

```ini
WorkingDirectory=/opt/pds
ProtectSystem=strict
ReadWritePaths=/opt/pds/data
ReadOnlyPaths=/opt/pds/secrets
IPAddressDeny=any
IPAddressAllow=localhost
```

For writes and dials the two sides agree. `ReadWritePaths` is the only place
the process may write, which covers the `data/*` writes, and `IPAddressAllow`
is `Net "127.0.0.1"`. `serve` writes nothing under `secrets/`. Only `keygen`
does, and the unit never runs it, so `main`'s manifest
(`pds/capabilities/main.toml`) is wider than the unit allows and `serve`'s is
not.

For reads they do not agree, and the manifest is the narrower of the two.
`ProtectSystem=strict` leaves most of the filesystem readable (`ProtectHome`
hides `/home` and `/root`, and `/tmp` and `/dev` are private), so the sandbox
lets the process read `/usr`, `/etc` and the rest of `/opt`. `ReadOnlyPaths`
grants no read that was not already allowed; it records that the `secrets/`
reads are intended. What bounds `serve`'s reads is its row: everything it
reads is beneath one of the two directories the unit names, `data/` and
`secrets/`.

The remaining labels are the clock, randomness, output, signal handling and
the three secret-spending labels, which systemd does not govern.

`pds/test/sandbox_agreement_test.mdk` checks both claims. It compares both
checked-in manifests with a fresh `medaka manifest` run byte for byte, derives
a `check-policy --allow` list from `pds/pds.service` (`FileWrite` and `Net`
from the lines that confine them, `FileRead` from the directories the unit
names), and requires `medaka check-policy pds/serve.mdk --fn serve` to answer
`accepted.` under it. Two mutation controls narrow the unit (`ReadWritePaths`
to `data/blocks`, `IPAddressAllow` to `10.0.0.1`) and each must turn the
verdict to `rejected.`. A third control checks `runKeygen`, which writes under
`secrets/`, with every read allowed: it must be `rejected.` for its writes
alone.

`pds/test/authority_pins_test.mdk` pins the signatures that row rests on. Each
program under `pds/test/authority_pins/` imports the real modules and must be
refused with a named error code, beside an accepted twin: an `egressCall`
caller whose row names `Net "10.0.0.1"`, pure callers of `signCommitDigest`,
`signServiceAuthDigest`, `mintAccessToken` and `pbkdf2HmacSha256`, a `DataDir`
rooted at `secrets/` passed to `blockFileWrite` under a `data/*` row, and a
`Server <>` built from `pdsHandler`. A pure caller is what pins a label to its
primitive: every production row above the primitive still declares the label,
and a row that declares more than it needs is accepted.

### Running the gate locally

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" MEDAKA="$MEDAKA_ROOT/medaka" \
  ./medaka test --native pds/test/inlang_test_oracle_test.mdk
```

Requires a built native `medaka` binary. No oracle build needed — `medaka
test` runs the interpreter directly.

The focused protocol parity gate additionally requires the local Wasm modules
emitter, Node, and `wasm-tools` and refuses to degrade to two engines:

```sh
./medaka test --native pds/test/protocol_all_engines_test.mdk
```

### Data model

The four data-model vector gates grade external answer corpora on all production
engines. DAG-CBOR/CID and CAR run the same full checks on eval, native, and
Wasm; MST runs them on native and Wasm in the merge tier and on eval in the
nightly `pds-eval-engines` job. Repository signing is intentionally split to fit required CI: eval
grades an exact initialization plus first CREATE transition—including commit
and CAR bytes—and all semantic boundary controls; native and Wasm grade the
complete five-operation official-reference transcript. The dedicated `pds` CI
row requires its Wasm prerequisites, so a missing third engine is a failure.

### The protocol core

`stdlib/http.mdk` accepts one complete buffered HTTP/1.1 request with strict
duplicate-aware framing and exposes typed malformed versus resource-excess
failure classes without diagnostic-string inspection. Responses serialize
deterministically. `pds/lib/xrpc.mdk` turns framed requests into typed query or
procedure calls, preserving ordered parameters on both, and owns the canonical
JSON error envelope. `uploadBlob`-shape input is a wildcard raw MIME body, not
multipart, so its media type never selects JSON or text decoding. NSID authority
identity is case-insensitive while method names remain case-sensitive.

`pds/lib/store.mdk` is an opaque immutable wrapper around the verified
`BlockStore` plus the configured account's repository (see "The Store is
secret-bearing"). `pds/lib/server_core.mdk` configures an account
and a registry plus injected pure handler and exposes `handle : Server -> Store -> Request -> (Store, Response)`
and the raw-byte `handleBytes` composition. Protocol failures return the input
store; successful writes return a successor. Neither module imports file,
socket, runtime-I/O, or async code.

The buffered policy caps combined headers at 64 KiB, JSON at 150 KiB, text at
100 KiB, and raw/blob bodies at 5 MiB, with separate bounded line, field,
trailer, and chunk counts. `pds/test/protocol_all_engines_test.mdk` requires exact
eval/native/Wasm agreement on its hand-authored protocol cells and runs a
native direct-red mutation of the empty reg-name port cell's expected response.

`pds/lib/hosting.mdk`'s `Account` — the repository owner's DID and the owner's
handle — and `pds/lib/server_core.mdk`'s `PdsHost` — this PDS's hostname — are
admitted by `pds/lib/atsyntax.mdk`'s validators, which are the ones graded against the official atproto interop
corpora. (`pds/lib/repo.mdk` still carries its own older, divergent
`validateDid`, which wrongly accepts digits in a DID method; record admission
does not go through it.) The account is configuration on the `Server`, not an
argument on the `handle`/`handleBytes` composition seam.

### Endpoints

#### Record writes

`pds/lib/handlers.mdk` implements `com.atproto.repo.createRecord`,
`com.atproto.repo.putRecord`, `com.atproto.repo.deleteRecord`, and
`com.atproto.repo.applyWrites` as real handlers: lexicon-shaped JSON in (`pds/lib/lexjson.mdk` maps the `record` field
to and from DAG-CBOR), the `lib.repo` transition in the middle, lexicon-shaped
JSON out. `swapCommit` and `swapRecord` are honored as compare-and-swap
preconditions and fail with `InvalidSwap`. `swapRecord` is three-valued: absent
means no check, an explicit `null` asserts the record is ABSENT, and a CID
string asserts it is exactly that record.

`com.atproto.repo.applyWrites` is the batch counterpart, and the reason it
exists is that it signs exactly ONE commit: N operations advance the repository
by one revision, not N, so a client that needs several records to appear
together never publishes a half-written repository to a relay reading the
commit log. `pds/lib/repo.mdk`'s `repoApplyWrites` threads every edit through a
single MST and blockstore and signs once at the end. The batch is
all-or-nothing — the first failing operation aborts before anything is signed,
so a rejected batch leaves the repository at its prior commit — and an empty
`writes` array is accepted as a genuine no-op that returns the current commit
rather than signing a vacuous one. A `create` element that names no `rkey`
takes the next TID in the same sequence the revision came from, so several
rkey-less creates in one batch cannot collide on the revision's own spelling.
`pds/test/batch_handlers_main.mdk` grades the batch commit against
`pds/test/vectors/repo_batch_reference_corpus.txt`, generated by the same
pinned official `@atproto/repo` that answers for the single-write transcript.

`pds/test/record_handlers_main.mdk` replays the provenance-pinned reference
transcript (`pds/test/vectors/repo_reference_corpus.txt`) through `handleBytes`
end to end and compares every `uri`, record `cid`, `commit.cid`, and
`commit.rev` against the corpus's pinned values. It runs as a row of
`pds/test/repo_vectors_test.mdk`.

#### Reads, sync, and identity

`pds/lib/handlers.mdk` also implements the six read routes. None of them can
transition the `Store`: `readHandled` returns a bare `Response`, so the read
half is structurally incapable of writing, and `pdsHandler` returns the input
`Store` for every one of them.

| Route | Answer | Refusals |
|---|---|---|
| `com.atproto.repo.getRecord` | `{uri, cid, value}` | `RecordNotFound` when absent, or when an explicit `cid` parameter names a different record |
| `com.atproto.repo.listRecords` | `{records, cursor?}` | — |
| `com.atproto.repo.describeRepo` | `{did, handle, didDoc, collections, handleIsCorrect}` | `RepoNotFound` |
| `com.atproto.sync.getRepo` | the repository CAR, `application/vnd.ipld.car` | `since` is refused, not ignored |
| `com.atproto.sync.getLatestCommit` | `{cid, rev}` | `RepoNotFound` |
| `com.atproto.identity.resolveHandle` | `{did}` | `HandleNotFound`; needs no repository |

`listRecords` implements atproto's `limit` (1–100, default 50), `reverse`
(`false` — descending record key, newest first — is the default; `true` is
ascending), and `cursor`. A `cursor` is emitted ONLY when a further page
exists, so a client that gets none knows it has seen the whole collection.

`sync.getRepo`'s body is `pds/lib/repo.mdk`'s `repoExportCar` verbatim, not a
second CAR emission. `pds/test/read_handlers_main.mdk` grades that three ways at
once — response bytes == `repoExportCar`'s bytes == the pinned corpus `CAR` row
(557 bytes for the reference transcript's final state) — because either
equality alone could be satisfied by a wrong pair. It runs as a row of
`pds/test/repo_vectors_test.mdk`, beside the write-side replay.

#### The well-known route class

`/.well-known/did.json` and `/.well-known/atproto-did` are not XRPC methods and
have no NSID, so `pds/lib/xrpc.mdk` routes them as their own explicitly-typed
class (`WellKnown`), reached through the same `routeRequest`/`handle` seam and
the same `Store` as every other path — not beside it. They are graded exactly
as a query endpoint is: GET only (405 otherwise), no request body framing (400
otherwise). Every OTHER path outside `/xrpc/` still 404s with
`NotFound`/`XRPC route not found`, unchanged.

Both are addressed by the request's `Host` (`lib.addressing`), compared
without its port and trailing dot and case-insensitively.
`/.well-known/did.json` serves **the document its own DID subject owes a
resolver**. At the host of a hosted `did:web:<host>` account, the server and
the account are the same subject and this URL is where that DID resolves, so
it serves the ACCOUNT's document — the one `describeRepo` reports as `didDoc`,
carrying the repository signing key under `#atproto` and an `alsoKnownAs`
naming the handle. The comparison is the lower-cased host against
`did:web:<host>` exactly, so a `did:web` DID with an upper-case letter is never
served at any host. At this PDS's own hostname, when no account holds that
`did:web`, it serves this PDS's own did:web document, keyed by the hostname
`makeHost` admitted, which describes the SERVER's atproto service endpoint and
carries no key. At any other host, or at the host of a `did:web` account that
holds no repository, it is 404 `Not served here`.
`/.well-known/atproto-did` serves the DID of the account whose handle is the
host, as bare `text/plain; charset=utf-8`, with no trailing newline; any other
host is 404.

`pds/test/read_routes_all_engines_test.mdk` grades the repository-FREE half of all of
this — both well-knowns as a `did:key` account answers them, `resolveHandle` in
full, every read's unconfigured-store `RepoNotFound` refusal, and the non-XRPC
404 control — as named cells on native and real Wasm (the eval arm runs in the
nightly `pds-eval-engines` job), with direct-red mutations. It is
repository-free deliberately: nothing in it signs, which is what makes an eval
arm affordable at all (see "The Store is secret-bearing" for the 600s
measurement). The `did:web` arm of
`/.well-known/did.json` publishes the repository's signing key, so it is graded
where a repository exists: `pds/test/read_handlers_main.mdk`, under
`pds/test/repo_vectors_test.mdk`.

#### Blob routes

`pds/lib/handlers.mdk` implements the blob half:
`com.atproto.repo.uploadBlob` (a write — it joins `recordHandled` rather than
the read half because it is the only route besides the four record writes
that can return a successor `Store`), `com.atproto.sync.getBlob`, and
`com.atproto.sync.listBlobs`.

| Route | Answer | Refusals |
|---|---|---|
| `com.atproto.repo.uploadBlob` (access token, or a service credential whose `lxm` is this method; route class `AccessOrServiceRoute`) | `{blob}` (a blob-ref: CID, MIME type, size) | admission failure (oversize, per `admitBlob`) |
| `com.atproto.sync.getBlob` | the raw bytes, with the declared MIME `content-type` | `BlobNotFound` when absent |
| `com.atproto.sync.listBlobs` | `{cids, cursor?}` | `since` is refused, not ignored, the same policy `getRepo` uses |

`pds/lib/blob.mdk`'s `admitBlob` is the single admission point: it computes the
blob's CID (`cidForRaw`), and enforces `maxBlobBytes` (5 MiB) per blob and
`maxAccountBlobBytes` (100 MiB) per account before any byte reaches storage.
Blobs are independent of the repository half — `getBlob`/`listBlobs` answer on
an unconfigured server too, and `uploadBlob` needs only a credential: an access
token (which needs no repository), or a service credential whose `lxm` is
`com.atproto.repo.uploadBlob` (the `AccessOrServiceRoute` class in `pds/lib/xrpc.mdk`;
the inbound check is `pds/lib/service_jwt_verify.mdk`). A service credential is
checked against the repository's own signing key, so on a store with no
repository it is refused 401 `InvalidToken`.

`pds/test/blob_handlers_main.mdk`
grades the three routes end to end against an EXTERNAL answer key: it uploads
every row of `pds/test/vectors/blob_reference_corpus.txt` through the real
`uploadBlob` route and compares the response's CID and whole `blob` ref JSON
against the pinned official `@atproto/lex-data`'s own columns, then reads each
row back through `getBlob` and `listBlobs` (run by `pds/test/repo_vectors_test.mdk`,
which takes the corpus path from the provenance ledger rather than naming it).
`pds/test/blob_routes_test.mdk` carries the routes' remaining in-process
behavior — the refusals, the MIME-shape rejection, and cursor pagination —
where an expected CID is our own `blobCid`'s and proves plumbing, not content
addressing.

#### Consequences shipped, deliberately

- **Auth is enforced in the pure core, not the shell.** `handleBytes` resolves
  the caller's credential and refuses an `AuthenticatedRoute`/`RefreshRoute`
  call via `refusalFor` before the handler ever runs — there is no unguarded
  path from `handleBytes` to a repository write. Three exposure gaps are closed:
  per-client rate limiting (#2612, see "Rate
  limiting and `--trusted-proxy`"), the read-path cost bound (#2478), and the
  quadratic framing rescan (#2571). What is not claimed is a hardened
  multi-tenant service: this is a server run by one operator behind a
  same-box reverse proxy that hosts every account in `data/accounts/`, and
  the two caveat lists in the introduction
  are the honest limits of what has been checked. The remaining launch criteria
  are tracked in `docs/ops/PDS-LAUNCH-PLAN.md`.
- **Lexicon validation covers the reference's twenty collections.** With
  `validate` absent or `true`, a record in one of the twenty collections the
  pinned reference PDS knows is graded by `pds/lib/lexicon.mdk`: `"valid"` if
  it passes, `400 InvalidRequest` if it fails, `"unknown"` if only a grapheme
  bound of a non-ASCII string is left open (a pure ASCII string is counted
  exactly, so one over its bound is refused; other strings are not segmented). A collection outside the
  twenty is stored and reported `"unknown"`, where the reference refuses it.
  `validate: false` stores the record as given and reports `"unknown"`.
- **One account loaded per server.** The pure core addresses each request to
  one hosted account (`Hosting`, `lib.addressing`) and hands a handler that
  account's `Store` alone; the shell loads and persists one. A write whose
  `repo` names another hosted account is refused 401, one naming no hosted
  account `RepoNotFound`. `resolveHandle` resolves any hosted handle, and
  `describeRepo`'s `handleIsCorrect` is `true` because `makeAccount` admitted
  the DID/handle pair, not by a bidirectional resolution this core cannot
  perform.
- **`describeRepo`'s `didDoc` is synthesized, not resolved.** There is no DID
  resolver in the pure core, so the document is built from state this server
  actually holds: `id`/`alsoKnownAs`/`serviceEndpoint` from configuration, and
  a `#atproto` `Multikey` verification method whose `publicKeyMultibase` is
  `repoPublicKey`'s — the key that signed the commits this server serves, so a
  verifier can check a commit signature against it. When an account's DID is a
  `did:plc:` or `did:web:` whose real document lives elsewhere, this one
  restates the operator's own configuration rather than that document.
- **No `since` on `sync.getRepo`.** Incremental sync is not implemented, so the
  parameter is REFUSED rather than ignored: answering the whole-repository
  question when a narrower one was asked would return something plausible and
  wrong.

### Storage and state

#### The Store is secret-bearing

`pds/lib/store.mdk`'s `Store` has two halves: the verified blob
`BlockStore` (`storeGet`/`storePut`/`storeSize`, and `storeSize`
counts only that half), and the configured account's `Repo`.

**A `Store` built by `storeFromRepo` transitively owns the account's secp256k1
signing secret**, because `Repo` must own it to sign every commit. Nothing in
`store.mdk` exposes the key and `Store`'s representation is private, but a
caller that logs, serializes, or copies a `Store` is copying the signing key.
The socket shell must treat a `Store` as key material.

The repository half is `Option`-shaped and starts `None`: `storeEmpty` is a
store with no account configured. That is not a hedge, it is a measured
requirement. Protocol composition (framing, routing, media negotiation) is
tested with no account at all by `pds/test/protocol_all_engines_test.mdk`, whose eval
arm runs the tree-walking interpreter; one `repoInit` under that interpreter did
not finish in 600s on this box, so making `storeEmpty` sign would have moved a
seconds-long merge-queue gate into the >10-minute band that #2208 removed from
this project. A record write against an unconfigured store is refused with
`RepoNotFound`, never silently accepted.

#### Where the revision comes from

`repoCreate`/`repoUpdate`/`repoDelete` each require an explicit, strictly
monotonic `Tid`, and the pinned lexicon input has no `rev` or `tid` field for a
caller to supply one. Nothing in the pure core may read a clock, so the shell
passes its instant in as `RequestContext`'s `nowSeconds`, and
`pds/lib/handlers.mdk`'s `nextRevision` proposes the revision from it:

```
next = tidNext prior (nowSeconds * 1000000) (tidClockId prior)
```

`tidNext` returns the proposal when it is strictly newer than `prior`, the
latest commit's revision, and otherwise advances `prior` by exactly one
microsecond. Four properties follow:

- The revision is strictly increasing across a restart, across a clock that
  steps backwards, and across several writes in one second, because the
  fallback always moves forward from the latest commit.
- Several rkey-less creates in one `applyWrites` batch get distinct keys: each
  takes the next one-microsecond successor of the batch's revision, and the
  commit lands past all of them.
- While the clock has not stepped backwards, the revision runs ahead of it by
  at most the number of revisions and keys already minted in the current
  second, in microseconds. The proposal is the start of the request's second,
  never rounded up, because a relay refuses a commit whose revision is in the
  future. After a backwards step, the one-microsecond successors lead the
  clock until it catches up; strict increase wins.
- A repository whose revision was minted by any earlier rule, including the
  one that advanced every write by one microsecond from the initializing
  `Tid`, is followed by a clock-based revision on its next write once the
  clock is past the prior revision (otherwise the +1 µs successor continues),
  with no special case.

The clock id is always the one the repository was initialized with. The
reference transcript is replayed at the instant its repository was initialized
(`3ke6kg3wk222b`, micros `1700000000000000`, clock id `7`), so no proposal there
is newer, and its revisions are the successors `…232b`, `…242b`, `…252b`,
`…262b`. That is why the handler layer still reproduces the transcript's record
CIDs, `rev`s, and commit CIDs byte for byte.

`createRecord` with no `rkey` uses its commit revision's canonical
thirteen-character TID spelling as the record key, which is what a real PDS
does with its clock.

#### Blob persistence on disk

Persistence is `pds/shell/blobfile.mdk`, mirroring `blockfile.mdk`'s
stage-then-rename discipline: one file per blob under `<data>/blobs`, sharded
like the block store, plus a `.mime` sidecar recording the declared MIME
type (bytes alone don't carry it) — the sidecar is promoted before the bytes,
so a reader keying on the bytes file ordinarily sees a blob only once its
declared type is already there. Each staged file is `fsync`ed before its own
`rename` and the shard once after the pair, so neither promotion outruns the
bytes it publishes; one directory barrier makes the two renames durable
together rather than in order, so sidecar-before-bytes remains a preference
rather than a guarantee, and the reader skips whatever it cannot
account for — a stray non-directory entry, an orphan sidecar, a bytes file
whose sidecar is gone, and a sidecar whose text is not a MIME type at all —
losing at most the one blob involved rather than refusing every later startup.
Nothing collects an unreferenced blob (#2572 tracks that as a
protocol-design question, not a filesystem one).

`pds/test/serve_e2e.sh` and `pds/test/store_persistence_test.mdk` extend their
socket/restart coverage to blobs:
upload over the socket, restart, `getBlob` returns identical bytes and MIME; a
tampered blob file is rejected at load; an oversize blob is refused with zero
files written to disk; and each of the four kinds of residue above is skipped
by a server that starts and still serves every undamaged blob.

### Rate limiting and `--trusted-proxy`

`pds/shell/server.mdk` refuses a request with `429 Too Many Requests` once
its caller's identity exceeds one of six independent per-window allowances
(`pds/lib/resource_limits.mdk`: `maxConnectionsPerWindow`,
`maxRequestsPerWindow`, `maxWritesPerWindow`, `maxCreateSessionPerWindow`,
`maxRepoExportsPerWindow`, `maxProxiedCallsPerWindow`, refilled every
`rateLimitWindowSeconds`; all placeholders pending real traffic data except
`maxProxiedCallsPerWindow`, which is sized from the official app's measured
traffic), and
refuses a `com.atproto.identity.updateHandle` call that authenticated and
passed handle syntax once its account's DID has made 10 such calls in 5
minutes or 50 in a day, as the reference does (`stepHandleUpdate`). Every
one of these counters is held in memory only, so a restart starts them all
again at zero.
`maxRepoExportsPerWindow` covers
`com.atproto.sync.getRepo` alone: its response is a whole-repository CAR
bounded only by `maxCarBytes`, so the request count that bounds every other
read says nothing about the bytes this one emits. The refusal carries `error: "RateLimitExceeded"`
and the three IETF `RateLimit-*` response headers naming the exceeded
class's own limit, remaining count, and seconds to reset — never a blended
figure across classes. This is layered UNDER Caddy (see
`docs/design/ATPROTO-PDS-DESIGN.md` § "Rate limiting: what Caddy does and
what this process does"), which owns the blunt, identity-blind ceiling in
front of it; this process is the only layer that knows which caller is
asking and what kind of request it made.

Two further ceilings are not per-caller allowances and refuse differently.
`maxRateLimitIdentitiesPerWindow` (`pds/lib/resource_limits.mdk`) caps how
many DISTINCT identities the shared per-window table tracks at once; an
identity arriving once that cap is already full is refused with a
`RefusedCapacity` verdict (`pds/lib/ratelimit.mdk`) rather than `Refused` —
it still gets `429`/`error: "RateLimitExceeded"`, but the message says "too
many distinct client identities tracked in the current window" and the
headers report the cardinality cap and zero remaining, since this identity
has no allowance usage of its own to report. `maxInFlightRequestBytes`
(`pds/lib/resource_limits.mdk`) bounds the total bytes reserved across every
connection's request body at once, independent of any one caller's identity;
past it, a new body is refused `503 Service Unavailable` with
`error: "RequestBufferLimitExceeded"` — a different status and error name
from the identity-scoped `429`s above, since what ran out is this server's
own inbound buffer rather than one caller's budget.

**Pass `--trusted-proxy` only when this process's peer genuinely is your
reverse proxy** — Caddy, in the deployment this design targets — configured
to set `X-Forwarded-For` itself and to strip any such header an inbound
client tried to supply. With the flag, each caller is identified by the
last hop of that header, so two different visitors get two different
budgets. **This is an operator assertion, not something the flag causes to
be checked**: this runtime has no way to confirm a TCP peer's identity
(no `getpeername`-equivalent), so passing the flag without a proxy in front
that actually sanitizes the header lets any direct client forge
`X-Forwarded-For` and either claim another identity's remaining budget or
spend it down on that identity's behalf. Without the flag (the default),
every caller — proxied or not — shares one `"direct"` identity bucket. That
is the right default for a loopback-bound process with nothing in front of
it yet, but it is not a *safe* one to leave in place, and the difference
matters: with a single bucket, all five ceilings stop being per-client and
become process-wide, so the first caller to reach one refuses **every other
caller** until the window turns. Exposing this server past loopback without
deciding this flag first hands the WHOLE deployment's allowance to a single
requester's mistake or abuse, not just one visitor's — and there is no way
to fix that from inside this process, since identifying an unproxied caller
requires its peer address, which this runtime cannot obtain. Treat
`--trusted-proxy` as part of exposing the server, not as a later tuning
step.

#### What the shipped Caddyfile does about the header

Both of `pds/Caddyfile`'s `reverse_proxy` blocks — the streaming half that
carries the firehose upgrade and the request half behind it — carry one line
that this flag depends on:

```
header_up X-Forwarded-For {remote_host}
```

`header_up` **sets** the field to the connecting peer as Caddy saw it,
replacing whatever the client sent. Without that line Caddy appends instead,
which leaves the field as `<whatever the client wrote>, <real peer>` — still
readable, because this server takes the *last* hop, but it means a client
chooses the entire prefix. Setting it removes the ambiguity at the one place
that can: the hop nearest this process.

#### Ceilings on the header itself

`X-Forwarded-For` arrives from outside, so it has two ceilings of its own
(`pds/lib/resource_limits.mdk`):

| Ceiling | Value | What it bounds |
|---|---|---|
| `maxXffHeaderBytes` | 4096 | the raw field, in **bytes on the wire** — checked before the value is decoded or split |
| `maxXffTokens` | 64 | comma-separated hops, checked on the split's result |

A field that violates either is **refused** — `400 Bad Request`,
`error: "InvalidRequest"` — and not demoted to the shared `direct` bucket.
Demotion would be a fresh allowance rather than a penalty: `direct` is a
different bucket, so a caller whose own budget was spent could pad a header
it writes itself and go on being served. The request is still charged to
`direct` before it is refused, for the same reason an unparseable request is:
answering it costs a parse and a response, and an uncharged failure is a work
channel with no ceiling.

A real proxy chain is a handful of short hops, so neither ceiling is
reachable by one.

### Cryptographic primitives

Every module in this section is pure `pds/lib/` code graded against an answer
key nobody here wrote — see "Vector provenance" for the rule that makes that
non-negotiable. Each cryptographic claim, the gate that checks it, and what is
not claimed are listed in
[docs/ops/PDS-CRYPTO-CLAIMS.md](../docs/ops/PDS-CRYPTO-CLAIMS.md).

#### Encodings

`pds/lib/base58.mdk` (base58btc encode/decode) and `pds/lib/multiformats.mdk`
(unsigned-varint / LEB128, multicodec prefix constants, multibase `z`
prefixing) are graded against six published, in-family answer keys under
`pds/test/vectors/`, each with a provenance row in
`pds/test/VECTOR-PROVENANCE.txt`:

- `multibase_basic.csv`, `multibase_leading_zero.csv`,
  `multibase_two_leading_zeros.csv` — byte-verbatim from
  `multiformats/multibase`'s own `tests/*.csv` (grades `multibaseBase58btc`
  end-to-end, including 1- and 2-leading-zero-byte inputs).
- `multicodec_table.csv` — byte-verbatim from `multiformats/multicodec`'s
  `table.csv` (grades the five multicodec constants this project needs).
- `base58_draft_msporny_02.txt` — hand-transcribed from IETF
  `draft-msporny-base58-02` (the alphabet + its 3 published test vectors).
  **This file discloses a known erratum** in the draft's own third vector
  (a leading-zero-byte case): the draft's stated output is inconsistent with
  its own algorithm — see the file's own comment and
  `pds/lib/base58.mdk`'s `base58btcEncode` doc comment for the full
  cross-check. The vector driver reports that one row as `ERRATUM`, not
  `PASS`/`FAIL`.
- `unsigned_varint_examples.txt` — hand-transcribed from
  `multiformats/unsigned-varint`'s README (6 worked encodings + the one
  published non-minimal-encoding rejection case).

**Multiformats unsigned-varint is NOT `sqlite/lib/varint.mdk`.** They share a
name and nothing else — LSB-first vs. BIG-endian payload concatenation,
minimality-required vs. no minimality requirement. See
`pds/lib/multiformats.mdk`'s module header for the full contrast; never
substitute one for the other.

**16383** has no reachable published in-family vector (only 16384 does); it
is covered by a structural boundary-length + round-trip property in
`pds/test/encodings_test.mdk` instead of a transcribed answer key. The
**empty base58 input** (`base58btcEncode [||] == ""`) is likewise asserted
structurally — no in-family source publishes it.

**Run the gates locally:**

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/encodings_vectors_test.mdk
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/inlang_test_oracle_test.mdk
```

#### secp256k1 field arithmetic

`pds/lib/field.mdk` is arithmetic modulo `p = 2^256 - 2^32 - 977` on **5
limbs in base 2^52** (limbs 0..3 hold 52 bits, limb 4 holds 48). That layout
is design decision **P10**: it is `libsecp256k1`'s `field_5x52_impl.h`
layout, and `feMul` is a straight-line port of its `secp256k1_fe_mul_inner`,
so the subtlest arithmetic here is cross-checkable against an audited
implementation of the identical representation. Read the module header before
changing anything in it — it summarizes the headroom derivation
(`docs/design/ATPROTO-PDS-CONSTANT-TIME.md` §3.1) and why the reference's own
magnitude-8 bounds are not the ones this module relies on.

**The answer key.** `pds/test/vectors/field_reference_corpus.txt` (944 rows:
`red`/`sqr`/`neg`/`inv` over 44 inputs, `mul`/`add`/`sub` over 256 pairs) is
GENERATED from `libsecp256k1` — never captured from our own implementation
(G5). Its provenance row and the `[impl]` pin are in
`pds/test/VECTOR-PROVENANCE.txt`; that file's POLICY block is canonical and is
not restated here.

**The pin is shared.** The `[impl] libsecp256k1` stanza pins one
repo + version + commit for every corpus derived from it: `pds/lib/scalar.mdk`'s
corpus reuses the same `id`, and the provenance gate REDS on a second `[impl]`
stanza pinning that id to a different commit. The `commit:` value is the
**peeled** commit of the annotated tag (`git rev-parse 'v0.8.0^{commit}'`) — a
bare `rev-parse`/`ls-remote` on an annotated tag returns the tag OBJECT's sha,
and nothing downstream can tell the two apart.

**Regenerating the corpus.** `pds/tools/gen_field_corpus.sh` is a **TOOL, not
a gate** — it needs network and a C compiler, is never run in CI, and lives
outside `pds/test/` for exactly that reason (see "CI classification policy"
below); its row is in `test/CI-COVERAGE-TOOLS.txt`. The input set and the pair
list live in committed source (`pds/tools/field_corpus_driver.c`), so the only
run-time parameter is the output path:

```sh
sh pds/tools/gen_field_corpus.sh /tmp/x
cmp /tmp/x pds/test/vectors/field_reference_corpus.txt   # must be byte-identical
```

**Run the gates locally:**

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/field_vectors_test.mdk
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/inlang_test_oracle_test.mdk
```

#### secp256k1 scalar arithmetic

`pds/lib/scalar.mdk` is arithmetic modulo the secp256k1 **group order**
`n = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141`
(SEC 2 v2 §2.4.1) — the ring ECDSA's `k`, `r` and `s` live in. It exports
`scAdd`/`scSub`/`scMul`/`scNegate`/`scInverse`, canonical 32-byte
serialization, and `scIsHigh`.

**It deliberately shares no code with `pds/lib/field.mdk`.** Each module
mirrors one `libsecp256k1` layout, so both stay element-by-element
cross-checkable (design decision P10): the field is `field_5x52`, and this
module is `scalar_8x32`: **8 limbs of 2^32**, stored as `Int`, with every step
straight-line `U64` code. A 32 × 32 product fits in a `U64`, and each column
sum stays below 2^36, 28 bits clear of 2^64.

**The field's reduction does not transfer, and that is the reason the two
modules are separate rather than shared.** `2^256 − p` is `2^32 + 977`, ~33
bits, which is what makes the field's fixed three-round carry/fold schedule
fully reduce under its conservative raw-limb bound. `2^256 −
n = 0x14551231950b75fc4402da1732fc9bebf` is **129 bits**: one fold of a
512-bit product lands below 2^385, not below 2^256. `scalar.mdk` therefore
runs exactly **three** folds (512 → 385 → 258 → 256 bits and a carry), including
zero high parts, and then makes one unconditional arithmetic subtract-and-select
that also absorbs the carry. Read the module header and
`docs/design/ATPROTO-PDS-CONSTANT-TIME.md` §4 before changing anything in it —
they carry that argument and the headroom derivation.

**The answer key.** `pds/test/vectors/scalar_reference_corpus.txt` (1028 rows:
`red`/`neg`/`inv`/`high`/`ovf` over 52 inputs, `mul`/`add`/`sub` over 256
pairs) is GENERATED from `libsecp256k1` — never captured from our own
implementation (G5). `ovf` rows pin the `>= n` rejection boundary
(`scFromBytes`); `high` rows pin the strict low-S predicate. Its provenance row
is in `pds/test/VECTOR-PROVENANCE.txt`, under the same `[impl] libsecp256k1`
stanza the field corpus is pinned by; there is no second `[impl]` stanza.

**Regenerating the corpus.** `pds/tools/gen_scalar_corpus.sh` is a **TOOL, not
a gate** — network + a C compiler, never run in CI, lives outside `pds/test/`
for that reason; its row is in `test/CI-COVERAGE-TOOLS.txt`. The input set and
the pair list live in committed source
(`pds/tools/scalar_corpus_driver.c`), so the only run-time parameter is the
output path:

```sh
sh pds/tools/gen_scalar_corpus.sh /tmp/x
cmp /tmp/x pds/test/vectors/scalar_reference_corpus.txt   # must be byte-identical
```

**`scIsHigh` is the predicate, not the normalization.** It answers
`s > floor(n/2)`, which is what atproto requires; replacing `s` by `n - s` is a
signature-encoding decision that needs `r`, `s` and the wire format, so
`pds/lib/sign.mdk` owns it and `scalar.mdk` deliberately exports no
`scNormalizeLow`/`scCondNegate`.

The fixed-control building blocks sit beside those public `Bool` helpers
without changing them: `feZeroBit`/`feEqualBit`/`feSelect`/`feNegateCt` and
`scZeroBit`/`scEqualBit`/`scSelect`/`scNegateCt`/`scHighBit`. Their arithmetic
bits, selection, and negation paths are enrolled in
`pds/test/constant_time_reductions.sh`'s closed source, emitted-IR, and linked
native controls, which certify those helpers alone; the point and signing call
graphs are audited by `pds/test/constant_time_signing.sh` instead.

**Run the gates locally:**

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/scalar_vectors_test.mdk
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/inlang_test_oracle_test.mdk
```

#### secp256k1 points

`pds/lib/secp256k1.mdk` carries opaque affine and Jacobian point carriers,
the SEC 2 generator, canonical infinity `(0, 1, 0)`, and the contract's
compute-and-select complete addition/doubling formulas. Its in-language suite
checks the infinity, equal, opposite, and ordinary-generator paths while also
asserting that every infinity result uses the canonical coordinates.

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/inlang_test_oracle_test.mdk
```

#### secp256k1 public keys

`pds/lib/sign.mdk` is the only consumer-facing key boundary. It exports
opaque `SecretKey` and `PublicKey` values plus
`secretKeyFromBytes`, `publicKeyFromCompressed`, `publicKeyCompressed`, and
`publicKeyForSecret`. PDS consumers must not import `lib.secp256k1` directly.

The producer runs the accepted fixed 256-round MSB-first ladder: every round
computes one complete addition and both complete doublings before coordinate
selection. Secret affine conversion performs one field inverse; compressed
encoding is exactly 33 bytes. Public decoding accepts only prefixes `0x02` and
`0x03`, canonical x coordinates, and square curve RHS values.

`pds/test/secp256k1_public_key_checks.mdk` documents the seven focused checks:
compressed G/2G/3G, keys for small and leading-zero secret scalars, both parity
prefixes, and malformed wire rejection. The existing assertion driver runs them
natively because the generic interpreter roster would put four complete
256-round ladders on its hot path:

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/secp256k1_public_key_test.mdk
```

#### secp256k1 signatures

`pds/lib/sign.mdk` completes that consumer boundary, nine functions in all,
with an opaque `Signature`, exact 64-byte P1363 compact parsing/serialization, fixed
two-candidate RFC 6979 signing, and public verification. The signer is
private: a key signs through `signCommitDigest` (`<Sign "commit">`) or
`signServiceAuthDigest` (`<Sign "service-auth">`), each of which accepts
only a 32-byte SHA-256 digest; compact parsing rejects zero, out-of-range,
and high-S components.

Production receives only the fixed signer's aggregate validity bit and opaque
selected signature. Nonce and intermediate scalar observations remain on the
internal corpus-test routes in `lib.secp256k1`.

`constant_time_signing_public_main.mdk` imports only `lib.sign`, exercises
eight of the nine public functions (all but `signServiceAuthDigest`, which
calls the same private signer as `signCommitDigest`), and roots the native P15 audit at `signCommitDigest` and
`publicKeyForSecret`. The separate internal carrier remains only for injected
candidate-1/exhaustion and raw negative evidence.

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/ecdsa_vectors_test.mdk
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" ./medaka test --native pds/test/opaque_field_scalar_test.mdk
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" sh pds/test/constant_time_signing.sh
```

#### secp256k1 did:key

`pds/lib/did_key.mdk` exposes only the public signing boundary's opaque
`PublicKey`. Encoding prepends the minimal `secp256k1-pub` multicodec bytes
`0xe7 0x01` to the exact 33-byte compressed SEC 1 key, encodes that payload as
base58btc multibase, and prepends the lower-case `did:key:` method. Decoding
requires those exact layers and delegates SEC 1 validation to `lib.sign`.

The 16-row answer key comes directly from the pinned official-PDS
`Secp256k1Keypair.did()` implementation. Its offline checker binds each row to
the same fixed private input and compressed public key already established by
the official-PDS signing corpus. The all-engine gate also rejects 14 named
malformed method, multibase, multicodec, length, and curve cases and proves
five disposable behavior mutations turn it red.

```sh
MEDAKA_ROOT="$(git rev-parse --show-toplevel)" \
  ./medaka test --native pds/test/did_key_all_engines_test.mdk
```

### Vector provenance

`pds/test/VECTOR-PROVENANCE.txt` is the mechanism for G5 (see
`docs/design/ATPROTO-PDS-DESIGN.md` §5): **no golden is ever captured from our
own implementation** in Phases 0–1, because on a protocol where correctness is
defined by other people's implementations, a self-captured golden is not weak
evidence but *anti*-evidence. The gate is `pds/test/vector_provenance_test.mdk`
— it runs the ledger checker against synthetic ledgers built to fail it, each in
a scratch directory, then checks the real tree. It is enrolled by name in a CI shard (`pds/test/*` is split
across several shards by cost — derive the current home, do not trust a shard
name written down here: `grep -n 'pds/test' .github/workflows/ci.yml`).

**Enumeration rule (what needs a row):** every regular file under `pds/test/`
at ANY depth, EXCEPT `*.sh`, `*.mdk`, and the ledger itself — no allowlist, no
filename convention. **Corollary: put prose in `pds/README.md`, never under
`pds/test/`** — a `.md` dropped in `pds/test/` needs a row too, since it isn't
excluded.

**Adding a row when you add a corpus:** every vector file needs exactly one
`[vector]` stanza in `pds/test/VECTOR-PROVENANCE.txt`, added in the SAME COMMIT
as the corpus file. See that file's own header for the full schema (required
keys per provenance kind) and two worked examples.

**The two provenance kinds, one paragraph each** (full policy, including which
implementation/artifact class each consumer slice may use, is in the ledger's
own header — that copy is canonical; this is a pointer):
- **published-artifact** — the answer key is a document (e.g. FIPS PUB 180-4,
  a published base58btc vector list). The row records the artifact, its URL,
  its digest (or `UNAVAILABLE` + a note), and how the values were extracted.
- **reference-impl** — the answer key is a program (e.g. libsecp256k1 for
  `field.mdk`/`scalar.mdk`, recording design decision P10). The row names an
  `[impl]` stanza pinning repo + version + commit; the FIRST slice to extract
  writes that pin, every later slice reuses it, and the gate reds on a second
  `[impl]` stanza pinning the same id to a different commit.

**What the ledger does NOT prove:** it never fetches `source-url` and never
verifies `source-sha256` (no network in the shard) — that column is an audit
anchor for a human reviewer, not a checked one. See the ledger header's
DOES-NOT-PROVE block for the full statement, including the residual gap
(expected values as inline literals in a `_test.mdk`, or a `.mdk` data module,
are invisible to this enumeration by construction).

**Run the gate locally:**

```sh
./medaka test pds/test/vector_provenance_test.mdk
```

The gate builds natively, so it needs a built `medaka`; at run time it only
enumerates files, hashes them, and parses text.

### Oracle

Two reproducible **library** routes answer for the data model. The committed
lockfile under
`pds/tools/atproto_reference/` pins the complete npm graph used by the corpus
generators (`@atproto/repo@0.10.12` and `@atproto/crypto@0.5.4`), while
`pds/tools/check_pds_phase1_image.sh` regenerates the MST, CAR, and repo corpora
with the image-installed `@atproto/repo@0.10.10` and `@atproto/crypto@0.5.4` inside the
**official Bluesky PDS image pinned by digest**. The latter starts Node only: it
does not start the service or perform XRPC.

`pds/oracle/` is the separate live-service harness, with a documented no-Docker
fallback. Its safety guard deliberately disables account creation against the
public PLC directory because that would make a permanent `did:plc` write. A
true live-service repo transcript is therefore not claimed. The full
manual procedure and limitation live in `docs/ops/PDS-ORACLE.md`; no CI job
provisions it.

#### Proxy answer key

`pds/test/vectors/pds_route_registration_corpus.txt`,
`pds/test/vectors/pds_service_auth_shape_corpus.txt` and
`pds/test/vectors/pds_protected_methods_corpus.txt` are the appview-proxying
answer key behind design P16/§4.5: which XRPC methods the official PDS registers
locally (and which of those only when an appview is configured), the wire shape
of the service-auth credential it mints for a proxied call, and the
account-management methods it will neither proxy nor service-auth at all. All
three are produced by one command, a third **library** route alongside the two
above — Node only, no service started and no XRPC call:

```sh
docker run --rm --entrypoint node \
  -v "$PWD/pds/tools:/medaka-tools:ro" \
  -v "$PWD/pds/test/vectors:/medaka-out" \
  ghcr.io/bluesky-social/pds@sha256:d95725b24dbe53af9d91dc69750556931ebed6c396f2cfa42b221434db642f12 \
  /medaka-tools/extract_pds_proxy_answer_key.mjs /medaka-out 1700000000
```

Run it from the repository root. The trailing argument pins `iat` so the minted
token is reproducible; re-running must reproduce all three files byte-for-byte,
which is what `pds/test/vector_provenance_test.mdk` checks the committed digests
against.
The extractor refuses if the image's `@atproto/pds`, `@atproto/xrpc-server`, or
`@atproto/crypto` version differs from the one its rows were derived at, so a
newer image cannot silently answer a different question.

#### Service-auth inbound answer key

`pds/test/vectors/pds_service_auth_inbound_corpus.txt` is the answer key for the
inbound direction: JWTs, each labelled with the verdict of the pinned image's own
`@atproto/xrpc-server` `verifyJwt`, so a native verifier is graded against fixed
data from outside our code. One command, Node only, run from the repository root:

```sh
docker run --rm --entrypoint node \
  -v "$PWD/pds/tools:/medaka-tools:ro" \
  -v "$PWD/pds/test/vectors:/medaka-out" \
  ghcr.io/bluesky-social/pds@sha256:d95725b24dbe53af9d91dc69750556931ebed6c396f2cfa42b221434db642f12 \
  /medaka-tools/extract_pds_service_auth_inbound.mjs /medaka-out
```

The only argument is the output directory. Tokens use a fixed jti and a fixed
public test keypair and are signed deterministically, so re-running must
reproduce the file byte-for-byte (`pds/test/vector_provenance_test.mdk` checks
the digest). `pds/tools/extract_pds_service_auth_inbound.mjs` also reads
`MEDAKA_IMAGE_STORE` to point at a copy of the image's pnpm store when Docker is
unavailable; only the run inside the pinned image produces the committed file.

#### Service-auth interop

`pds/lib/jwt.mdk`'s `mintServiceToken` is the other half of that answer key: it
mints the credential whose shape the corpus records. The corpus can only grade
the claim bytes, and `pds/test/jwt_test.mdk` does that — the SIGNATURE has to be
graded by the reference verifier, because the party that checks a service-auth
token is an off-box peer and nothing on this side can certify one without
grading this implementation against itself.

`pds/tools/check_pds_service_jwt.mjs` is that grading step, a fourth **library**
route: `@atproto/crypto@0.5.4` from the pinned lockfile, no service and no
image. `pds/test/service_jwt_interop_main.mdk` mints the tokens and prints them
as its manifest. From the repository root:

```sh
WORK=$(mktemp -d)
cp pds/tools/atproto_reference/package.json \
   pds/tools/atproto_reference/package-lock.json "$WORK/"
npm ci --ignore-scripts --prefix "$WORK"
./medaka build pds/test/service_jwt_interop_main.mdk -o "$WORK/mint"
"$WORK/mint" > "$WORK/manifest.txt"
node pds/tools/check_pds_service_jwt.mjs "$WORK/node_modules" "$WORK/manifest.txt" 1700000030
```

Eight rows: five accepts (with and without `lxm`, each at the default sixty-second
window and at a ten-minute window the request asked for, plus the thirty-minute
`uploadBlob` credential this server mints for its own DID) and three rejects (a
token offered under the wrong `did:key`, one minted for a different audience,
and the own-DID credential offered under a method it does not name), so one run
shows both polarities. The trailing argument is the
instant `exp` is checked against; `1700000030` is inside every row's window, the
narrowest of which is the sixty seconds of the manifest's pinned `iat`. A row
may state the exact `exp - iat` it expects as a seventh field, and one that
states none is graded against 60 — the figure a request naming no expiry of its
own mints. The script refuses a `@atproto/crypto` other than `0.5.4`, and
refuses a manifest with no rows rather than reporting a pass over nothing.

It verifies WITHOUT `allowMalleableSig`, which the corpus records the official
verifier as passing — so this check is strictly stricter than the real peer, and
an accept also certifies the low-S canonicalization `pds/lib/secp256k1.mdk`
performs. It is a manual tool rather than a gate, for the same reason the corpus
generators above are: it needs network access for `npm ci`. Nothing enrols it,
because the CI coverage census enumerates `.sh` files and this is a `.mjs` —
wrapping it in a shell driver would put it in scope and would then need a
`test/CI-COVERAGE-TOOLS.txt` row.

### CI classification policy

**The policy itself is not restated here.** It lives in `AGENTS.md`
[W-PROJECT-BY-MANIFEST] (a `medaka.toml` outside `compiler/`/`test/` makes a
project; it needs a floor gate under `<project>/test/` and a `shard` field in
`test/gates.toml`, whose real placement `medaka gate balance` + `make gen-ci`
derive from measured cost; `test/preflight.sh` derives its arm from the manifest
and needs no edit; `test/diff_compiler_project_enrolment.sh` re-derives and
compares all three on every run).

Three things are specific to `pds/` and are NOT in the general policy:

* **Depth is not the axis.** `.github/workflows/ci.yml` names gates one by one,
  and `test/diff_compiler_ci_shard_coverage.sh` classifies a gate by the
  REPO-RELATIVE STEM of its `test/gates.toml` `run` field: the path minus
  `.sh` for a `kind = "exec"` script, minus `_test.mdk` for a
  `kind = "native"` module — a path of any depth. What enrols a gate is a
  `[[gate]]` row with a valid `shard`; what leaves one unreachable is the
  absence of one. Keeping gates directly under `pds/test/` is the convention
  every existing gate follows, but it is a convention, not a coverage
  requirement.
* **Non-gates.** A script that proves nothing about the compiler — an oracle
  run/compose script, a corpus-extraction script — must live OUTSIDE `pds/test/`
  (`pds/oracle/`, `pds/tools/`) and needs a `test/CI-COVERAGE-TOOLS.txt` row keyed
  by its REPO-RELATIVE PATH MINUS `.sh`, not its basename.
* **Too expensive for the PR path** is not a TOOLS or EXCEPTIONS case — the gate
  still asserts something and can fail. Profile it arm by arm first, because the
  answer decides which of two shapes applies, and in both pds instances so far
  the cost turned out to be the ENGINE (one `medaka run`, or an interpreted
  WasmGC pass) rather than the assertions or the corpus size.
  * **Split it in place** when the gate has an affordable arm. It stays under
    `pds/test/` with an ordinary `shard`, an env var gates the expensive arm,
    and `tiers` declares both runs — `["merge", "nightly/<VAR>=1"]`.
    `pds/test/signing_parity_test.mdk` is the instance: `SIGNING_DEEP=1`
    selects the eval and interpreted-WasmGC arms, which are nearly all of its
    cost, leaving sampled native==Wasm parity and the whole 322-row corpus
    natively on the merge tier. The tree's general precedent for this shape
    is `diff_compiler_perf_scaling` and its `nightly/PERF_DEEP=1`.
  * **Move the whole gate out** when no arm is affordable, or when the
    expensive arm is better expressed as its own check. It goes to
    `pds/nightly/` with `tiers = ["nightly"]` and `shard = "other-job"`.
    `pds/nightly/repo_vectors_eval_engine_test.mdk` is the instance: the eval
    arm left the `pds/test/repo_vectors` gate and became a stronger standalone
    differential, requiring the interpreter to print the native bytes.

  Either way, a `.github/workflows/nightly.yml` step must run the gate itself.
  For a `kind = "native"` row that step is `medaka test --native <run path>`
  or `medaka gate run <name>`, in command position; for a `kind = "exec"` row
  it names the script's literal repo-relative path. That invocation is what
  `test/diff_compiler_ci_shard_coverage.sh` counts as covered, and the step's
  non-neutral `env:` keys are what `test/diff_compiler_tier_drift.sh` reads
  back as the registry's `nightly/<VAR>=<value>` token.

### Project history

`pds/HISTORY.md` is the build log: what each phase and slice delivered, under
which issue, and which claims this file used to make that have since been
retired. Nothing there is load-bearing for reading the code — it is the record
of how the tree arrived at what the sections above describe.
