# Byte streams: one reader and one writer

Status: design note, draft, 2026-11-25. Nothing is built. Both of its questions
are ruled (section 8); the surface still needs its review. It is unit
D1 of [`STDLIB-ROADMAP.md`](STDLIB-ROADMAP.md) and runs alongside phase A.

## 1. The problem

A program that reads bytes names the thing it reads from. The standard library has
four such things and they share nothing.

| Family | Read | Write | End of stream | Error | Row |
|---|---|---|---|---|---|
| `file` | `read : Reader p -> Int -> Result FileError Bytes` | `write : Writer p -> Bytes -> Result FileError Unit` | empty `Bytes` | `FileError` | `<FileRead p>`, `<FileWrite p>` |
| `net` | `recv : Connection h -> Int -> Result String Bytes` | `sendAll : Connection h -> Bytes -> Result String Unit` | empty `Bytes` | `String` | `<Net h>` |
| `net_async` | `recv : Connection h -> Int -> Async … (Result String Bytes)` | `sendAll`, the same in `Async` | empty `Bytes` | `String` | `<Clock, Net h \| e>` |
| `process` | `tryRead : Process p -> OutputStream -> Int -> Result ProcessError (Option Bytes)` | `tryWrite`, with an offset and a count | `Option` | `ProcessError` | `<Exec p>` |
| `process_async`, `stdio_async` | `readUntil`, with a deadline and a cancel token | `writeUntil`, the same | `ReadResult.EndOfStream` | `ProcessError`, `StdioError` | `<Clock, Exec p \| e>`, `<Clock, Stdin \| e>` |
| standard input (blocking) | `readExactly`, `readAll`, `readLine` externs | `putStr`, `writeStdoutBytes` | varies by extern | none | `<Stdin>`, `<Stdout>` |

Three consequences are visible in the tree today.

- **Line reading is written three times.** `file.readLine`, `net.recvLine` and
  `runtime.readLine` each carry their own buffer and their own newline rule.
- **Protocol libraries take loose closures.** The TLS driver on branch
  `feat/tls-client` is handed its transport as two functions,
  `(Bytes -> <e> Result TlsError Unit)` and `(Unit -> <e> Result TlsError Bytes)`,
  at five signatures in `tls/lib/drive.mdk`. That pair is a writer and a reader
  with no name.
- **Nothing composes.** `gzip` inflates a whole `Bytes`; `json.parseLines` and
  `csv.parse` take a whole `String`. There is no way to say "the lines of this
  socket" or "this file, decompressed, as CSV rows" without holding everything in
  memory, because there is no type for the thing in the middle.

## 2. Precedent

| Language | Mechanism | How it is regarded |
|---|---|---|
| Go | `io.Reader` and `io.Writer`, one method each; `bufio`, `io.Copy`, `io.TeeReader`, `io.LimitReader` written once over them | The most praised design in the standard library. Every format and protocol package composes through it |
| Rust | `Read`, `Write`, `BufRead` traits; `BufReader` adds buffering to anything | Praised. The regret is the second copy: `AsyncRead` and `AsyncWrite` live outside `std`, differ by runtime, and split the ecosystem in two |
| Zig | A concrete reader and writer struct holding a buffer and a table of functions | Redesigned in 2025 away from generic readers towards exactly this: one concrete type, buffer in the interface |
| Haskell | `Handle` for files and sockets; lazy I/O; no abstraction over sources | The cautionary tale. Lazy I/O is regarded as a mistake, and three incompatible streaming libraries filled the gap |
| OCaml | Concrete `in_channel` and `out_channel` | Regretted; the effects-based I/O library introduced a generic flow type to fix it |
| Elixir | `IO` device processes, `File.stream!`, `Stream` | Liked; it works because every device is a process speaking one protocol |

The settled lessons: have exactly one reader and one writer type; put buffering in
one place; and do not let the blocking and the scheduled worlds each grow their own.
Section 5 is about the last one, which no surveyed language has solved cleanly.

## 3. Three shapes, probed

Probes were checked with `MEDAKA_STRICT=1 ./medaka check` at `5e9b6ff91b`. The
essential code is inline below.

### Shape A: an interface, one instance per transport

```medaka-nocheck: the interface shape this note rejects, with elided bodies; the compiler does not accept an effect-kinded interface parameter today
interface ByteSource s (e : Effect) where
  readSome : s -> Int -> <e> Result String (Option Bytes)

impl ByteSource (F.Reader p) <FileRead p> where …
```

**Rejected by the compiler today:** `unknown authority p: an authority name must be
bound to its left in the same signature`. An instance head cannot bind the
authority that its row mentions. Making this work needs a typechecker feature
(authority binders in instance heads, and a rule that the transport type determines
the row). The alternative spelling, an interface over a type of kind
`Effect -> Type`, forces every transport into a wrapper of that kind, which is
shape B with an interface on top.

### Shape B: a stream is a value that carries its capability

```medaka-nocheck: a sketch of the proposed stream values for a module that does not exist yet, with elided bodies
data Source (e : Effect) = Source (Int -> <e> Result String (Option Bytes))
data Sink (e : Effect) = Sink (Bytes -> <e> Result String Unit)

fileSource : F.Reader p -> Source <FileRead p | e>
netSink : N.Connection h -> Sink <Net h | e>

copy : Source e -> Sink e -> <e> Result String Int

upload : (path : String) -> (host : String) -> <FileRead path, Net host> Result String Int
upload path host = … copy (fileSource r) (netSink c)
```

**Checks, and runs.** `copy` is written once. `upload`'s inferred row is exactly
`<FileRead path, Net host>`: the authority of each end survives the abstraction,
and `medaka manifest` would report the same grants as hand-written code. A source
over an in-memory `Bytes` has type `Source e` for every `e`, so it needs no
capability. The same shape with `Async e` results checks too:

```medaka-nocheck: a sketch of the proposed async stream type and one signature over it, not a standalone program
data AsyncSource (e : Effect) = AsyncSource (Int -> Async e (Result String (Option Bytes)))
netSource : Connection h -> AsyncSource <Clock, Net h | e>
fetchSize : (host : String) -> Async <Clock, Net host | e> (Result String Int)
```

This is not a new idea in the tree. `stdlib/async.mdk` already builds its waits
from `Timer e` and `Poller e`, two records of closures indexed by the row their
builder performs; the scheduler's row stays the program's own for that reason.
It is also what Go's `io.Reader` is at run time (a value with one method), and
what Zig moved to.

Two facts from the probe that shape any surface:

- An adapter must be row-polymorphic (`Source <FileRead p | e>`, not
  `Source <FileRead p>`), because a row in a type argument is invariant
  (`MedakaLang/medaka#1094`, row argument invariance). `stdlib/async.mdk` and
  `net_async` already follow this rule.
- Two row variables cannot be joined in a signature (`<a, b>` does not parse), so
  `copy` takes a source and a sink at one shared row, and the adapters'
  polymorphic tails are what let the two ends meet.

### Shape C: do nothing

Keep the four families and pass closures, as the TLS driver does. It costs nothing
now. Every protocol package then invents its own pair of function types, and
buffering, line reading, limits and copying are rewritten per package.

### Recommendation

**Shape B.** It works on today's compiler, keeps capability rows exact, has a
precedent inside the standard library, and is the shape the reference languages
converged on. Shape A becomes worth revisiting only if the typechecker gains
authority binders in instance heads for an independent reason; shape B does not
block it, since an interface could later be laid over the same value type.

## 4. Laws

A design under shape B should hold these, each of which a reviewer can check.

- **S1. One reader type and one writer type per world.** No module exports its own
  stream type; a module exports adapters into the shared one.
- **S2. A stream performs the row of whoever built it, and no more.** An adapter
  never widens a row; a combinator's row is the row of its arguments.
- **S3. End of stream is a value, distinct from an empty read and from an error.**
  `Option Bytes`, never an empty `Bytes`. Today's `file.read` and `net.recv` signal
  the end with an empty result, which a zero-length request also produces.
- **S4. Buffering lives in one place.** A buffered reader wraps any source; no
  adapter buffers on its own. `file.Reader` already buffers internally, so its
  adapter hands out its buffered reads and the generic buffer is not stacked on it.
- **S5. One error type.** Streams carry the shared `IoError` of roadmap unit A5.
  This note depends on that unit: a stream type over `String` errors would have to
  be migrated, which is the thing the roadmap's order exists to avoid.
- **S6. Closing is not part of the stream.** The owner of a file or a connection
  closes it through `withReader` or `withConnection`. A stream is a view. Go's
  optional `io.Closer` and Rust's `Drop` both exist because their streams own the
  resource; Medaka's scoped `with*` functions already own it.

## 5. Blocking and scheduled

This is the hard part and the reason the note exists. The library has two worlds:
blocking calls (`file`, `net`, `process`) and `Async` tasks (`net_async`,
`process_async`, `stdio_async`). Three ways to place streams across them:

| Option | What it means | For | Against |
|---|---|---|---|
| Two types | `Source e` returns in `<e>`; `AsyncSource e` returns `Async e …`. Every combinator is written twice | Honest about what blocks. Both probe clean | Rust's regret, reproduced: `lines`, `copy`, `limit`, gzip and TLS each exist twice |
| Scheduled only | One type whose operations return `Async e`. A blocking program wraps its `main` in `runAsync`; a blocking transport lifts with `liftIO` | One of everything. `main : Async e Unit` is already rewritten by the driver on every target | Scripts pay the scheduler for a file read; a lifted blocking read stalls every other task; files have no non-blocking form on any engine |
| Blocking only | One type in `<e>`. Scheduled code does not use it | Simplest | Leaves the servers, which are the heaviest stream users, with nothing |

A fourth route removes the split instead of placing streams across it: make the
blocking calls themselves park the task when they run under the scheduler, as Go's
runtime does. That is a runtime and effects design of its own (it is what
`MedakaLang/medaka#2928` (resolve blocks the scheduler) asks for one call at a
time) and is out of scope here, but it is the only option under which "one type"
costs nothing, so the ruling on this section should say whether it is the
long-term direction.

**Ruled by Val, 2026-11-25: two types now, with the pure layers written once.** The layers
that hold the logic (framing, line splitting, limits, gzip, TLS records, HTTP
framing) are already written as pure step functions in this tree: the TLS engine,
the HTTP codec's scanners and the `httpc` engine all take bytes in and give bytes
and events out. Only the thin drive loop differs between the worlds. So the rule
is: protocol logic is a pure machine; the stream types and their drive loops are
the only code written twice. That keeps Rust's regret small, because what is
duplicated is a loop of a few lines, not a library.

## 6. Surface sketch

Names here are placeholders for the surface review, not a proposal.

| Piece | Sketch | Notes |
|---|---|---|
| Module | `stream` (blocking), `stream_async` (scheduled) | mirrors `net` and `net_async` |
| Types | `Source e`, `Sink e`; `AsyncSource e`, `AsyncSink e` | exported abstractly, like `Wait` |
| Primitive operations | `readSome : Source e -> Int -> <e> Result IoError (Option Bytes)`; `writeAll : Sink e -> Bytes -> <e> Result IoError Unit`; `flush` | S3, S5 |
| Constructors | `fromBytes : Bytes -> Source e`; `toBuilder`; `fromFunction` for a transport defined outside the library | the escape hatch that replaces loose closures |
| Adapters, in the owning module | `file.source`, `file.sink`, `net.source`, `net.sink`, `process.source`, `process.sink`, `io.stdin`, `io.stdout` | S1, S2 |
| Written once | `buffered`, `readExactly`, `readUntil`, `readLine`, `lines` (a fold, or a `seq` after the iteration ruling), `limit`, `copy`, `tee` | S4 |
| First consumers | `json.parseLines` and `csv` over a source; the TLS driver's two closures; a streaming `gzip` | each is a deletion of hand-written code |

`file.Reader`, `net.Connection` and the process handle all stay. They own the
resource; the stream is a view of it.

## 7. Order of work

1. This ruling (section 8).
2. Roadmap unit A5, `IoError`, because S5 depends on it.
3. `stream`: the two types, the primitives, `fromBytes`, the file and standard
   input and output adapters, and the written-once layer. No new extern is needed.
4. `net` and `process` adapters; `net.recvLine` and `file.readLine` re-expressed
   over the shared line reader and their private buffers deleted.
5. `stream_async`, after the async vocabulary of roadmap unit D3 lifts `Deadline`
   and `CancelToken` out of `process_async`, so scheduled streams are born with
   the shared deadline type.
6. Consumers: JSON Lines and CSV over a source; then the ring 2 packages.

## 8. Questions

Adopted under decision triage; each can be overturned in one line.

| # | Decision | Settled by |
|---|---|---|
| B1 | Shape B, a value carrying its capability | The interface shape is rejected by the compiler today; `Timer e` and `Poller e` are the in-tree precedent; Go and Zig are the external one |
| B2 | End of stream is `None`, not an empty `Bytes` | Law S3; Rust's `Ok(0)` and Go's `(0, nil)` are both documented traps |
| B3 | Streams do not close their resource | The scoped `with*` owners already exist |
| B4 | Streams wait for `IoError` | Roadmap order A |

Ruled by Val, 2026-11-25:

- **Blocking and scheduled (section 5): two types, with protocol logic as pure
  machines.** `Source e` and `Sink e` for blocking code, `AsyncSource e` and
  `AsyncSink e` for tasks. Scheduled-only and blocking-only are rejected. Whether
  blocking calls should one day park under the scheduler was not ruled and is not
  assumed.

Ruled by Val, 2026-12-01:

- **`lines` over a source is a fold with early exit, not a lazy sequence.** The
  iteration protocol's `Seq a` is pure (`MedakaLang/medaka#4513` (iteration protocol);
  [`ITERATION-PROTOCOL-DESIGN.md`](ITERATION-PROTOCOL-DESIGN.md), section 10), so
  effectful iteration stays here, in `Source e`, as folds. The accepted cost is no lazy
  `zip` of two effectful sources without a hand-written loop.

Still open: nothing.
