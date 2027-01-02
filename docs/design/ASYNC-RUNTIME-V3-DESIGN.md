# Async runtime v3: blocking operations, cancellation and the wait

**Status:** approved for implementation by Val on 2026-12-29; the adoptions of §10
stand unless she overturns one. Built so far: V3-0, the stall report (PR #6208,
merged 2026-12-29; `docs/ops/TOOLING-REFERENCE.md` § "The async stall report").
V3-1 onward are not built. Written against `main` at `f07b7b84ab`, in a worktree
of its own. Every claim is marked **measured** (the
command is in §12), **read** (with the file), **fetched** (a web search made that
day, §12) or **recalled** (from memory of a source that was not opened; §13 lists
them). Companion to `docs/design/ASYNC-RUNTIME-DESIGN.md` (v2, implemented), whose
R1–R6 and G1–G9 stand except for the one amendment §3.10 names, and to
`docs/design/WASM-ASYNC-DESIGN.md`.

This document covers the layer under `stdlib/async.mdk`: the C runtime
(`runtime/medaka_rt.c`, `runtime/medaka_process.c`, `runtime/medaka_stdio.c`), the
VM (`runtime/vm/`), the tree evaluator's extern table and the wasm hosts. The
surface above it (`timeout`, `race`, `bracket`, `onCancel`, `shield`, scopes) was
approved on 2026-12-29 and is designed elsewhere; its cancellation rules are
amendment M5 of `ASYNC-RUNTIME-DESIGN.md`. §7 proposes an extern surface and two
library modules, approved with the rest; a name or a signature may still move
while its slice is built, and the slice's pull request says so when it does.

## 1. Prior decisions this design sits under

None is reopened. §3.10 names the one sentence of a locked guarantee that the
design amends, and why.

- **The runtime is C; the model is Lwt for meaning and libuv for architecture; the
  wait is the `poll(2)` family behind one extern** (`ASYNC-RUNTIME-DESIGN.md` R1,
  R2, R3). §5 item 5 of that document reserves this work: "a small
  `GC_pthread_create`'d pool running *C shims only*, completing back to the loop via
  a self-pipe/eventfd the reactor already knows how to wait on".
- **One thread runs all Medaka code** (v1 D3, G1). Parallelism is out of this round.
- **One driver, and a wait carries its capability** (R6, M1): a `Wait e` is built by
  a function that already performs the row it closes over.
- **G4, G5, G6, G9**: no task outlives its scope and the runtime orphans nothing;
  runtime state is visible to the collector; no busy-wait; every new extern is a
  whole multi-engine change or a ledger row.
- **A cancelled task stops at its next park** (ruled 2026-12-29): its finalizers
  run, the code after the park does not, the parent sees a value, and nothing
  inside can catch it. A finalizer is shielded, runs once, may wait, and its first
  step runs in the turn of the cancellation.
- **No catchable panics.** A panic in any task ends the process.
- **The effects claim covers what a program asks its runtime for**
  (`docs/design/HOST-AUTHORITY-DESIGN.md` §13). A file call is judged by a held
  directory walked with `openat`, inside the file bound of the caller's row.
- **The targets law** (`docs/design/TARGETS-DESIGN.md` §3.2): only the binding of an
  extern may differ between targets, never a Medaka body; a backend that claims a
  label implements every catalog extern under it.

## 2. What blocks today — measured

### 2.1 The stall

One task makes one blocking call under `liftIO`; another sleeps 2 ms in a loop and
records the longest gap between two of its wake-ups. The gap is how long the
scheduler was stopped. The essential lines of the probe (whole source in §12):

```
ticker done last worst n =
  if !done then deferPure n
  else deferThen (sleep (millis 2)) (_ => deferThen (liftIO (_ => noteGap last worst)) (_ =>
    ticker done last worst (n + 1)))

probe what arg = scope (owner => defer
  ticks <- Scope.spawnTask owner (ticker done last worst 0)
  _ <- sleep (millis 50)
  said <- liftIO (_ => blocking what arg)   -- readFile, hashFile, runCommand, ...
  ...
```

Native build, page cache warm unless said otherwise (**measured**):

| Call | The call took | Longest gap of the ticker |
|---|---|---|
| nothing | 0.011 ms | 8.4 ms (the probe's own floor) |
| `readFile` of 1 GiB | 667 ms; 872 ms on a second run | 669 ms; 874 ms |
| `readFile` of 1 GiB, that file's cache dropped | 1094 ms | 1095 ms |
| `hashFile` of 1 GiB | 477 ms | 478 ms |
| `runCommand "/bin/sleep" ["0.5"]` | 502 ms | 504 ms |
| `writeFile` of 64 MiB, then `fsync` | 34.8 ms + 64.0 ms | 127.8 ms |
| `listDir` of 402 entries, 200 times | 22.9 ms (114 µs each) | 25 ms |
| `netResolve` of a name that does not exist | 9.7 ms | 11.8 ms |

In every row the gap equals the call: nothing else runs while one task is in a
blocking extern. The worst in kind are `runCommand`, which stops every task for the
life of the child, and the standard-input readers, which stop them until a peer
writes (`mdk_stdin_more` calls `poll(&input, 1, -1)`: **read**,
`runtime/medaka_rt.c`). The worst measured file call is `readFile`: 0.65 to 1.07 ms
per MiB.

### 2.2 Which externs block

Derived by listing every call of `mdk_performed_extern` in `runtime/medaka_rt.c`,
`runtime/medaka_process.c` and `runtime/medaka_stdio.c` (each effectful extern makes
one as its first statement) and reading the body under it (**read**).

| Class | Externs | Bound on the stall |
|---|---|---|
| A. A file-system call | whole file: `readFile`, `readFileBytes`, `writeFile`, `writeFileBytes`, `writeFileMode`, `appendFile`, `appendFileExceptStdout`, `copyFileRaw`, `hashFile`, `fsync`. Names and status: `listDir`, `statFile`, `fileExists`, `pathEntryExists`, `fileMode`, `setFileMode`, `isSymlink`, `readLink`, `canonicalizePath`, `makeDir`, `removeDir`, `removeFile`, `rename`, `renameLink`, `createSymlink`, `createPrivateEntryRaw`, `makeTempDir`, `setModifiedTime`. Streams: `fileOpenReadRaw`, `fileOpenWriteRaw`, `fileOpenAppendRaw`, `fileReadRaw`, `fileWriteRaw`, `fileWriteBlockRaw`, `fileCloseReadRaw`, `fileCloseWriteRaw` | the device; none on a FIFO, a network file system or a failing disk |
| B. Waits for a peer | standard input: `readLine`, `readLineOpt`, `readAll`, `readAllBytes`, `readExactly`. Blocking sockets: `netResolve`, `netTcpConnect`, `netTcpListen` (each calls `getaddrinfo` inline), `netTcpAccept`, `netRecv`, `netSend`, `netSendFrom`, `netSendBytesFrom`. Children: `runCommand`, `runCommandBatch` (`waitpid`), `processStartRaw`, `processRetryStartRaw` (wait for the launch to settle). `ioPoll` with a timeout, `sleepMs` | none |
| C. Writes standard output or error | `putStr`, `putStrLn`, `ePutStr`, `ePutStrLn`, `byteBlockWriteStdout`, `byteBlockWriteStderr` | none when the reader of a pipe is slow |
| D. Does not block | `ioWatch`, `ioWatchEnd`, the `netTry*` family, `netConnectStart`, `netSetNonblock*`, the `signal*Raw` family, `processSubmitRaw`, `processCheckStartRaw`, `processAbortStartRaw`, `processPollExitRaw`, `processTryReadRaw`, `processTryWriteRaw`, the `runtime/medaka_stdio.c` `try` externs, the clock reads | — |

Classes B and C already have a surface that parks, in `net_async`, `process_async`
and `stdio_async`, and no function of those modules reaches a blocking extern
(§2.3). Class A has none: that is the gap. `netResolve` is the one member of B with
no parking form of its own (`netConnectStart` resolves on a helper thread, §3.9).

### 2.3 Which library functions reach them

A script over `stdlib/` (92 modules that are not tests, 3359 declarations, 1556
exported) closed "mentions a blocking extern" over the calls between declarations
(**measured**; method and its limit in §12). **156 exported functions reach a
blocking extern**: `fs` 46, `fs_host` 18, `file` 17, `net` 15, `test_process` 15,
`process` 7, `net_async` 6, `process_async` 6, `io` 5, `temp` 3, and one or two each
in `async`, `async.channel`, `async.deadline`, `async.task`, `bytes`, `core`, `log`,
`stdio_async`, `args`, `file_mode`, `test`, `time`.

By extern, the largest: `sleepMs` 25, `statFile` 24, `listDir` 18, `runCommand` 12,
`fileMode` 8, `isSymlink` 7, `readFile` 6, `fileWriteBlockRaw` 6, `removeFile` 6,
`fileReadRaw` 5, `fsync` 5, `makeDir` 5, `processStartRaw` 5. Three notes on
reading that list:

- **136 of the 156 stop a task.** The other 20 are every entry of `async`,
  `async.*`, `net_async`, `process_async` and `stdio_async`, and each reaches
  `sleepMs` alone: it is the scheduler's own idle sleep, reached through the
  `Timer` of a deadline. No function of the parking modules reaches any other
  blocking extern.
- Of the five remaining callers of `sleepMs`, `time.sleep` stops a task by design
  and the four `process.run*` functions sleep in their own supervising loop, with
  `ioPoll`.
- No library function reaches the standard-input readers, `hashFile`, `netSend`,
  `netSendFrom`, `fetchText`, `pathEntryExists`, `appendFileExceptStdout` or
  `fileWriteRaw`. Programs call those catalog names directly.

Two programs in this repository run file calls inside tasks today: `agent-service/`
and `pds/` (**read**, by search only; their call sites were not opened).

### 2.4 What a hand-off costs, and what it buys

| Measurement | Result |
|---|---|
| One round trip to a worker thread and back: mutex and condition variable out, eventfd and `epoll_wait` back (C, 200,000 trips) | 9.88 µs |
| `fileExists`, `statFile`, no bound in force | 0.42 µs, 0.61 µs |
| `readFile` of a 31 KiB file; `listDir` of 402 entries, no bound | 11.8 µs; 90 µs |
| The same under `FileRead "<dir>/*"` (the held-directory walk): `fileExists`, `statFile`, `readFile` | 5.32 µs, 5.27 µs, 16.3 µs |
| `statFile` two directories further down, same bound | 7.55 µs |
| Worker reads 1 GiB straight into the caller's buffer | caller waits 526 ms, runs 0 ms |
| Worker reads 1 GiB into its own buffer, caller then copies it | worker 404.5 ms, caller's copy 651 ms |

All **measured**. Three consequences the design uses:

1. A hand-off costs about as much as reading a small file and twenty times a
   `statFile`. Pooling does not make a warm small call faster; it bounds how long
   one call can stop the others.
2. The judgement of a path costs about 5 µs plus 1.1 µs for each directory level.
   It is what stays on the program's thread (§3.6).
3. A result copied on the program's thread after the worker is done stops the
   scheduler for as long as today's read does. The worker must fill the cell the
   program will hold (§3.4).

## 3. The pool

### 3.1 The mechanism

A pooled operation is one C shim cut in three. **Start** runs on the program's
thread, inside the extern the task called: it counts and logs the call
(`mdk_performed_extern`), judges the path against the grant and the bound in force
and takes the held directory, allocates any collected cell whose size is already
known, builds a `malloc`'d job that holds only raw addresses, descriptors and
numbers, roots a ticket for it, and queues it. **Work** runs on one of a few plain
threads: it makes the blocking system calls, stores counts and `errno` in the job,
moves the job to the done list and writes one wake descriptor. It calls no
allocator and reads no cell it was not handed. **Finish** runs on the program's
thread: `ioWatch` sees the wake descriptor, drains the done list and reports the
slot of each task parked on a finished job; the task's **take** then builds the
Medaka result. The blocking extern of the same name becomes the three parts run in
sequence on one thread, so the two forms share every line that decides a result.

### 3.2 Threads

- **Made on demand.** The first start makes one worker; a start makes a worker
  for each queued job beyond the idle workers, while there are fewer than the cap,
  so that a job does not wait behind one a worker is blocked in. A program that
  never starts a pooled operation has no pool thread. A worker ends when it has
  waited ten seconds without being woken for a job.
- **Plain `pthread_create`, detached, every signal blocked**, as `mdk_lookup_spawn`
  makes the name-lookup thread (**read**, `runtime/medaka_rt.c`). A signal handler
  therefore never runs on a worker, and the collector never signals one (§3.10).
- **The cap** is 16, and `MEDAKA_IO_THREADS=N` changes it. `0` runs every job inside
  its start, which is the binding of a target without threads (§6) and a
  deterministic mode for gates. The number is provisional: libuv's default of 4 can
  be raised by `UV_THREADPOOL_SIZE` (**fetched**), Trio's is 40 and Tokio's 512
  (**recalled**), and slice V3-1 measures before it is fixed.
- **Two lanes.** Jobs that can wait on something outside the machine (name lookups,
  §3.9) may hold at most half the workers, so they cannot starve file jobs. libuv
  caps its slow work at `(nthreads + 1) / 2` for the same reason (**fetched**).
- **Kernel confinement.** The seccomp filter is installed with
  `SECCOMP_FILTER_FLAG_TSYNC`, so it holds every thread; a Landlock domain holds the
  thread that took it and the threads made afterwards, which is why
  `mdk_confine_install` retires the process launch thread before
  `landlock_restrict_self` and makes it again after (**read**,
  `runtime/medaka_rt.c`, `runtime/medaka_process.c`
  `mdk_process_launch_thread_retire`). The pool gets the same pair: retire ends
  every worker before its next job and waits for none, since a job a worker is at
  work on was judged before the domain and can wait without limit, and workers
  made later are made by a thread already inside the domain.
- **Jobs in flight are bounded** at four times the cap. Each judged job holds one
  directory descriptor from start to work (§3.6), so an unbounded queue would trade
  a stall for `EMFILE`. A start that finds no room answers `Ok None`, the
  would-block convention of the `netTry*` externs (**read**, `stdlib/runtime.mdk`),
  and the task parks on the pool's room number (§3.5), which reports one parked
  task for each place freed, oldest first.
- **A finished job holds its place until it lands**, and landing is the program
  thread's: in `ioWatch`, and at every start before the start asks for a
  descriptor of its own. A program that cancels its jobs, parks no task on the
  pool and starts nothing more keeps their descriptors, at most one for each
  place.

### 3.3 Records: who allocates what, and when

| Record | Allocator | Made by | Read or written by | Freed by |
|---|---|---|---|---|
| **Job**: kind, state, the taken place (directory descriptor and last name), flags, a descriptor it opened, a borrowed stream, raw addresses and sizes of buffers, the count, `errno` and the step that failed, `struct stat`, links | `malloc` | start | the worker, under the pool's lock for its state | finish or take, on the program's thread |
| Names of a directory, an address list, the tail of a file that outgrew its cell | `malloc` | the worker | take | take |
| **Ticket**: the job's address, its number, the base address of every collected cell the job may touch (the path, the buffer to write from, the cell to fill), the result once finished | the collected heap, a scanned cell | start | the program's thread only | the collector |
| The body a read fills (a `String` or `ByteBlock` cell) | `mdk_alloc_atomic` | the program's thread: at start when the size is known, at finish of the first phase for a whole file (§3.4) | the worker fills its bytes; take writes its header | the collector |
| `Result`, `Option`, lists, the error text | the collected heap | take | — | the collector |

The rules behind the table, each from a fact of the runtime (**read**,
`runtime/medaka_rt.c` unless said):

- **A worker never calls an allocator.** The allocator's inline free lists are per
  thread, and two of its comments rest on one thread using them: "A thread that
  allocated and then exited would need its block unlinked at thread exit; today
  only the main worker allocates (the process submission worker calls no
  allocator…)", and "only a thread that allocates may start a collection; today
  only the main worker allocates". A worker that allocated, and ended when idle,
  would break both.
- **A worker touches collected memory only as bytes of a pointer-free cell the
  program's thread allocated.** The collector does not move cells, and does not
  read a pointer-free cell. `mdk_alloc_atomic` stays on the collected heap inside a
  region and its cells are not listed, so `regionLeave` never moves one; an
  `Array Int` is a value cell that a region does move, so no pooled extern takes or
  fills one. The generational mode records dirty pages by hand
  (`GC_set_manual_vdb_allowed(1)` before `GC_enable_incremental`), so no heap page
  is write-protected and a kernel `read(2)` into a cell cannot fault; a pointer-free
  cell needs no barrier.
- **The runtime roots a ticket for exactly as long as a thread may touch its
  cells**: from start until finish, on a static list, as `process_roots` holds a
  `MdkProcess` (**read**, `runtime/medaka_process.c`). The ticket holds base
  addresses, since interior pointers are off (`GC_set_all_interior_pointers(0)`).
  After finish only the task's own reference keeps the ticket and its result, so a
  ticket nobody takes is collected and leaks nothing.
- **Take builds every value the program sees**, on the program's thread, with the
  stores the collector's contract asks for.

### 3.4 Buffers

- **Stream read of at most `n` bytes.** Start allocates the `ByteBlock` (word 0 the
  tag, word 1 the length, bytes from offset 16: **read**,
  `runtime/medaka_process.c` `mdk_process_try_read`). The worker reads into the
  body. Take writes the count into the header and clears the bytes up to the word
  boundary, as today's builders do.
- **Whole file.** Two phases under one ticket. Phase 1, on a worker: open the file
  under the held directory and `fstat` it. Finish of phase 1, inside `ioWatch`:
  allocate a cell of that size and queue phase 2. Phase 2, on a worker: read into
  the cell and, for `readFile`, count and validate the UTF-8
  (`mdk_utf8_valid_count` allocates nothing). Take writes the header. Today's
  `mdk_read_to_end` already reads into a cell sized by "a first guess" and fixes the
  header afterwards (**read**). The page faults of a large fresh cell are then the
  worker's: they are inside the 526 ms of §2.4, during which the caller ran for
  0 ms.
- **A file with no size, or one that grew.** A FIFO, a device, or a file longer
  than its `fstat` said: the worker keeps the rest in `malloc`'d blocks and take
  copies it, at the 0.64 ms per MiB of §2.4. A program that expects much from such
  a file reads it as a stream.
- **Writes.** The worker writes from the body of the `String` or `ByteBlock` the
  task passed, pinned by the ticket: no copy. A `ByteBlock` can be stored into
  (`byteBlockSetUnsafe`, `byteBlockBlit`: **read**, `stdlib/runtime.mdk`), so a
  block handed to a pooled write must not be stored into until its job is taken;
  the library passes blocks it does not share.
- **Paths.** A job judged as `MDK_JUDGED_PLACED` carries the last name inside its
  `struct mdk_place`; one judged as `MDK_JUDGED_PLAIN` opens by text, from the
  path's own pinned cell.

### 3.5 Completion

`ioWatch` already tells apart two kinds of number in a change: a socket token (at
or above `MDK_SOCKET_FIRST_TOKEN`, `1 << 32`), whose wait hangs on the socket's
record, and a plain descriptor (**read**, `runtime/medaka_rt.c` `mdk_watch_add`).
A job's number is a third range. A wait on it is satisfied when the job is done.
A wait on a number that names no job in flight is satisfied at once, which is what
a closed socket already gets (`MDK_WAIT_GONE`). So:

- **No change to `Wait`.** The library parks on `waitRead (jobNumber job)`, which is
  `Wait <Clock | e>` today (**read**, `stdlib/async.mdk`). No new constructor, no
  new arm in the scheduler.
- **One wake descriptor for the process**: an eventfd on Linux, a pipe elsewhere,
  made with the first worker. A watch set that holds a job wait registers it once in
  its epoll set, or names it as one more entry of the `poll(2)` call. A worker
  writes it only when the done list goes from empty to not empty.
- **Finish is in one place**: `mdk_io_watch`, when the wake descriptor is reported.
  It reads the descriptor, takes the whole done list under the pool's lock, and for
  each job: moves what the worker stored into the ticket, takes the ticket off the
  root list, runs the next phase if there is one, frees a place for a task waiting
  for room, and reports the slots that wait on it.
- **No lost wake-up.** A job that finished before its task parked is marked done by
  whichever `ioWatch` call drained it, and `mdk_watch_add` checks that mark when the
  wait arrives. Only the program's thread reads or writes the mark. A wait that
  belongs to another watch set than the one that drained is recorded on its own set
  and reported by that set's next call.
- **Timers are untouched.** The scheduler keeps them in Medaka and passes the
  nearest deadline as the timeout (**read**, `stdlib/async.mdk` `pollTimeout`,
  `askPoller`); a completion simply ends the same `epoll_wait` early.
- **The room number** is the first number of the job range. A wait on it hangs on
  the pool and is reported when a place is free.

### 3.6 Where the authority check runs

**On the program's thread, in start, before anything is queued.** The effects
claim covers what a program asks its runtime for, and start is the asking. The
runtime leaves no other choice (**read**, `runtime/medaka_rt.c`): the file bounds
are `static _Thread_local struct mdk_file_bound *mdk_file_bounds`; grants are
collected lists; a refusal is a string built with the allocator. The two helper
threads already work this way: `mdk_net_connect_start_granted` calls
`mdk_confine_host` before it spawns the lookup, and `mdk_process_submit_granted`
judges the program first, "here and not on the worker, which has none of the
caller's bounds" (`runtime/medaka_process.c`).

What start hands on depends on what the judgement (`mdk_place_take`) answered:

| Judged as | Start, on the program's thread | Work, on a pool thread |
|---|---|---|
| refused, or failed | answers `Err` with today's text; nothing is queued | — |
| `MDK_JUDGED_PLAIN` (nothing to hold) | pins the path | `open` by the text, as `mdk_place_open` does |
| `MDK_JUDGED_PLACED` | moves the held directory and the last name into the job | `openat(dir, name, flags \| O_NOFOLLOW)`, then closes `dir` |
| `MDK_JUDGED_CANONICAL` (a path under `/proc`, `/dev/fd`, `/dev/std*`: `mdk_text_special`) | opens and judges the descriptor itself (`mdk_open_held` reads the bounds), then queues the job with the file already open | reads or writes the descriptor |

- The final open belongs on the worker because it is the step that can wait
  without limit: on a FIFO with no peer, on a network file system. Opening without
  blocking on the program's thread instead would change what a FIFO read means.
- The wider gap between judgement and open admits nothing new. The directory is
  held by descriptor and the name is opened with `O_NOFOLLOW`, so what is opened is
  that entry of that directory whenever the open happens. A name that became a link
  in between fails with `ELOOP`, which take turns into the refusal `mdk_place_open`
  builds today.
- A stream operation is checked in start by `mdk_file_stream_check` ("Check the
  current authority on every operation": **read**). The worker gets the stream
  with its borrow count raised and takes the stream's own lock.
- **Take carries the label too**: its row is `<FileRead p>` at the job's own `p`,
  and the job type does not vary in `p`, so code with a narrower or a wider bound
  cannot be handed the job. Nothing is judged again at take, unlike a stream
  operation: a take performs no I/O, and the read it hands over was judged at
  start. (Amended 2026-12-30: the first form of this item had take re-check as a
  stream operation does.)
- The performed-call log (`call<TAB>name<TAB>…`, written by
  `mdk_performed_extern`) gets its line at start, on the program's thread, so the
  order of the log is the order tasks asked in.

### 3.7 Error text

The worker stores `errno` and a small code for the step that failed. Take calls the
builder the blocking extern calls (`mdk_file_error`, `mdk_err_errno`, the UTF-8
error that names the path, the directory guard, `mdk_held_refusal`). Because the
blocking extern is the same three parts run in sequence (§3.1), the text of an
error is the same in both forms by construction, and a parity test over the two
forms is the gate (§9).

### 3.8 Order

1. **One task.** It is parked from start to take, so its operations happen in the
   order it wrote them.
2. **One stream.** Jobs on one stream token run one at a time, in the order they
   were started, whichever tasks started them: the stream's entry in the handle
   table keeps its own list and gives the pool at most one job at a time. The
   blocking form on a stream with a job in flight waits for it, on the stream's
   lock, as two threads would today (**read**: `mdk_file_stream` has a
   `pthread_mutex_t lock`, and a closed entry "stays whole" until its last user
   returns).
3. **One path, several tasks, whole-file operations.** No order is promised between
   two that are in flight together. Each is as atomic as its blocking form, since
   the worker runs that form's code.
4. **Between files.** The order of completion is outside the contract (G2). No gate
   may golden it.
5. **Starts** happen in scheduler order, which is deterministic, and judgement and
   the log follow it.

### 3.9 The two helper threads that exist

**The name lookup** (`mdk_lookup_thread`, **read**): one detached thread for each
`netConnectStart`, with no cap. Its comment says "It cannot be stopped, so an
abandoned dial leaves it to the resolver's own timeout". It owns only `malloc`'d
memory and completes by writing a pipe that stands in for the socket's descriptor
until `dup3` replaces it. **It folds into the pool**, as a job on the slow lane: the
thread count becomes bounded, and `netResolve`, `netTcpConnect` and `netTcpListen`
can use the same job in place of an inline `getaddrinfo`. The pipe and `dup3`
wiring of a connecting socket stays; only who runs `getaddrinfo` changes. It is a
slice of its own (V3-5), after the pool is proven on files.

**The process submission worker** (`runtime/medaka_process.c`, **read**) **stays a
separate thread**. It must be made by the thread that holds the Landlock domain;
it launches with a clone that borrows the address space and stops the calling
thread until `execve`; it has its own cancel handshake (`stop`, `stop_unpublished`,
`child_tid`) and a fixed table of eight submissions. None of that is a pool job.
What it lacks is a way to tell the scheduler that a launch has settled:
`process_async` naps instead ("nothing the scheduler can poll becomes ready when a
launch settles, so the wait is a nap": **read**, `stdlib/process_async.mdk`
`launchNap`). **It gains the pool's wake**: a submission gets a number in the job
range, the worker marks it and writes the wake descriptor, and the nap becomes a
wait (V3-4).

### 3.10 What is new against G1–G9

- **G5a, amending the second sentence of G5** ("any future helper thread is created
  via `GC_pthread_create`"). A thread that runs C shims and holds no collected cell
  of its own is a plain thread. It never allocates and never starts a collection;
  what it owns is `malloc`'d; a collected cell it reads or fills is pointer-free,
  was allocated by the program's thread, and is rooted by the runtime from before
  the job is queued until after the thread is done with it. G5's first and third
  sentences stand: nothing the collector cannot see owns a collected cell. The
  lookup thread has been this kind of thread since it was written ("The thread is
  not one of the collector's: everything it touches is malloc'd, and no signal
  reaches it"), and §3.3 gives the allocator's reasons. Registered threads would also be stopped by signal at
  every collection while inside file system calls.
- **G10 — No Medaka code off the program's thread.** G1, restated for the pool.
  There is no `blocking (closure)`; an operation is pooled by having a shim.
- **G11 — Authority is judged where it is asked**: on the asking thread, in the
  asking call, with the log line.
- **G12 — A completion is never lost and never polled for.** G6, extended to jobs,
  launches and children.
- **G13 — Nothing in flight outlives its scope unobserved** (§4.1). G4, extended to
  operations.
- **G14 — One text.** A pooled operation and its blocking form give the same
  result and the same error for the same file system.

## 4. Cancellation as the runtime sees it

The scheduler's part is small. `unpark` tells the poller `Unwatch slot` and frees
the slot (**read**, `stdlib/async.mdk`). The rest is what the cancelled task owned,
and that is the business of finalizers the library registers with `bracket` and
`onCancel`.

### 4.1 A pooled operation in flight

One extern, the job's cancel, answers whether the job is now dead:

| The job is | A read whose only effect is its result (`readFile`, `readFileBytes`, `listDir`, `statFile`, `hashFile`, a name lookup) | Anything that changes the file system or a stream's position (write, append, sync, rename, remove, make, a stream read, a stream open or close) |
|---|---|---|
| queued | taken off the queue; the held directory is closed; the ticket is un-rooted. It never runs. | the same |
| running | marked abandoned. The worker finishes; finish discards the result, closes a descriptor the job opened and un-roots the cell. | not dead: the finalizer parks until it is done, then takes and drops the result |
| done, not taken | discarded | taken and dropped; a stream that an open job produced is closed |

- **Why a mutation is waited for.** An abandoned write is work started inside a
  scope that outlives it (G4, and the approved rule that a scope does not finish
  until everything started inside it has). It could also land after a later write
  to the same path. The finalizer is shielded and may wait, so the wait has a
  place. Trio and AnyIO make this the default (`abandon_on_cancel=False`:
  **fetched**), and Eio's thread pool states that "systhreads do not respond to
  cancellation once running" (**fetched**); the runtimes that abandon by default
  are Tokio and asyncio (**recalled**).
- **What it costs.** `timeout d (writeFile …)` returns when the write has settled,
  which can be later than `d`, and never on a file system that never answers.
- **Nothing interrupts a running system call.** No signal is sent to a worker and
  no descriptor is closed under it.
- **An abandoned read holds a worker until the kernel answers.** A read of a FIFO
  nobody writes holds one for the life of the process. Sixteen such reads stop the
  file lane. libuv has the same limit (**recalled**).
- **A result is never delivered to a cancelled task.** The descriptor, the buffer
  and the job belong to the runtime from the cancel on.

### 4.2 An abandoned descriptor wait: is `Unwatch` enough?

Yes, for the wait itself (**read**, `runtime/medaka_rt.c`):

- `mdk_watch_drop_slot` unlinks every wait of the slot. A socket's epoll
  registration is left and corrected at the next readiness nobody waits for.
- Changes are applied oldest first, all of them before the kernel is asked
  (`changeWords` in `stdlib/async.mdk`, the loop at the top of `mdk_io_watch`), so
  an `Unwatch` followed by a `Watch` that reuses the slot does what it says.
- A plain descriptor whose number is reused after the cancel is safe: its wait is
  gone before the next `poll(2)`.
- A slot reported ready in the same call has its waits dropped already; an
  `Unwatch` after that is a no-op.
- A socket closed by a finalizer goes through `mdk_socket_drop` and
  `mdk_socket_unwatch`; a lookup still running keeps its own count and frees itself.
- A job wait is unlinked the same way; nothing else is needed for it.

`Unwatch` releases nothing the task owned. That is §4.5.

### 4.3 Child processes and launch tickets

- **A launch in flight.** A task cancelled inside `start` (`startUntil` when
  this was written) holds a
  `LaunchTicket`. Its finalizer calls `stopLaunch`, whose first step
  (`processAbortStartRaw`) does not block, and so runs in the turn of the
  cancellation. The answer `LaunchCleanupPending` means a child may still appear:
  the finalizer keeps waiting on the launch and calling `abortStart` until it
  answers `LaunchStopped` or `LaunchCleanupFailed` (**read**,
  `stdlib/process_async.mdk`). With V3-4 that wait is a wait on the launch's
  number, not a nap.
- **A started child.** Its waits are descriptor waits (`processStreamFdRaw` gives
  the stream and exit descriptors), so `Unwatch` covers them. The finalizer is
  `terminateUntil` with a deadline, then `dispose`, so no child and no zombie
  outlives the scope.
- **`runCommand` is not pooled.** A worker would be held for the child's life, and
  a cancel could not reach the child. A task that runs a command uses
  `process_async`.

### 4.4 Signals

- Workers block every signal, so `mdk_signal_note` never runs on one and a pooled
  system call is never cut short by a handler.
- A signal watch is a pipe the handler writes and a task waits on (**read**,
  `runtime/medaka_rt.c`: sixteen watches, each a non-blocking pipe). `Unwatch`
  covers the wait. The watch itself is released by `closeWatch`
  (`signalUnwatchRaw`), which restores the handlers and frees one of the sixteen:
  it must be a finalizer.
- A signal with no watch ends the process as before. A write in flight is cut where
  the kernel was.

### 4.5 The cancel hooks

| Library operation | Needs a hook | What it must do |
|---|---|---|
| every pooled file operation (§7) | yes | the job's cancel; for a mutation, wait for it |
| `net_async.connect` | yes | close the connection: between `netConnectStart` and the caller receiving the `Connection`, only the wrapper holds the socket (**read**) |
| `net_async.serve`, `handleThenClose` | yes | close the accepted connection; the caller holds the listener |
| `net_async.accept`, `recv*`, `send*` | no | the caller holds the socket. A `sendAll` cancelled part-way has sent an unknown prefix: documented, not hooked |
| `signal.withWatch` | yes | `closeWatch`: today it runs after the body with no finalizer (**read**, `stdlib/signal.mdk`) |
| `signal.withCancel` | yes | its `cancelOnArrival` task was started with a bare `spawn` when this was read; it is a task of a scope since scopes landed |
| `stdio_async` `open` … `release` | yes | `release`: until then standard input is `/dev/null`, standard output is standard error and both are non-blocking (**read**, `runtime/medaka_stdio.c`) |
| `process_async.startUntil` | yes | §4.3 |
| a `Process` in a scope | yes | `terminateUntil`, `dispose` |
| `file_async` reader or writer (§7) | yes | close the stream, as a job behind any in flight |
| `sleep`, `waitAt`, `Task.join`, channel operations | no | Medaka state only |

## 5. The wait

### 5.1 What `ioWatch` and `ioWatchEnd` do today

All **read** in `runtime/medaka_rt.c` (`mdk_io_watch`, `mdk_watch_add`,
`mdk_watch_poll`, `mdk_watch_epoll`, `mdk_io_watch_end`).

- **A set per `async.run`**, numbered, kept from one call to the next, all of it
  `malloc`'d: waits, a record for each watched socket, the slot table, the ready
  list. A call applies its changes (slot, number, interest; interest 0 drops the
  slot), asks the kernel once, and answers the set's number and the ready slots,
  whose waits are then over.
- **Linux.** Each set has an epoll set. A socket stays registered after its waits
  are over, so a task that reads, parks and reads again makes no `epoll_ctl`. With
  only socket waits the call is one `epoll_wait`. A set whose epoll refuses a
  socket closes its epoll and goes on with `poll(2)`.
- **Plain descriptors** (pidfds, the pipes of a child, signal watches, the pins of
  `stdio_async`) are always given to `poll(2)`, with the epoll descriptor as one
  more entry: "another part of the program closes those, and their numbers are
  reused, without a word to this table". Each such call allocates four private
  arrays sized by the plain waits.
- **Elsewhere.** No epoll and no kqueue: every call hands every watched socket that
  has a wait to `poll(2)`.
- **Timeout.** An `int` of milliseconds, `-1` forever, forced to 0 when a change
  already produced a ready slot. `EINTR` answers with no slot. The call flushes
  standard output first (`mdk_stdout_sync`).
- **`ioWatchEnd`** drops every wait, unlinks every socket record, closes the epoll
  set and frees the set; the number may be given to a later set.

### 5.2 Limits

- **Nothing but a descriptor or the timeout ends a wait.** Hence the naps. A
  program that waits two seconds for a child makes 194 `poll` calls and 195
  `waitid` calls in that time (**measured**): 97 wake-ups a second, against G6.
  `stdio_async` parks 10 ms at a time for the same reason ("nothing wakes a parked
  reader": **read**, `runtime/medaka_stdio.c`).
- The scheduler makes one `ioWatch` call with timeout 0 in every round while
  anything is watched (**read**, `stdlib/async.mdk`): one system call a round.
- Plain waits cost a scan and four allocations per call (§5.1).
- Away from Linux every wait is a scan of every watched socket.
- A deadline is rounded to the millisecond.
- Sixteen signal watches; eight process submissions (**read**).

### 5.3 One wait for descriptors, timers and completions

After this design a blocked scheduler is in one `epoll_wait` (or `poll`) that ends
on the first of: a socket or plain descriptor ready; the wake descriptor (a job
done, a launch settled, room in the pool); the nearest timer, as the timeout.
Nothing is added to the scheduler: it still makes one call with one timeout.

### 5.4 The kqueue arm

R3 and §5 item 4 of v2 already place it: behind `ioWatch`, with no change above.
A kqueue set takes the place of the epoll set, sockets and plain descriptors as
`EVFILT_READ` and `EVFILT_WRITE`, and the wake as `EVFILT_USER` or the pipe. It is
slice V3-6, after the pool, because the pool does not need it: on a host without
epoll the wake descriptor is one more `pollfd`. Processes are Linux-only today
(`mdk_process_try_read` answers "native process unsupported" elsewhere: **read**),
so the arm serves sockets and jobs.

## 6. Engines

Under the targets law the library body of §7 is one body: start, then take, and
park on the job's number only when take answers `None`. What differs is the
binding of each extern.

| | Native | VM (`medaka run`) | Tree evaluator (`run --engine eval`) | `wasmgc/node`, `wasmgc/browser-worker` |
|---|---|---|---|---|
| start | judge, queue (§3) | the same C function: the VM's extern table is generated by `compiler/entries/bc_extern_gen_main.mdk` into `runtime/vm/externs_table.h` and calls `runtime/medaka_rt.c` directly, as `call_ioWatch` calls `mdk_io_watch` (**read**) | runs the evaluator's existing primitive for the blocking form and answers a finished job | lowers to the blocking form's host import and answers a finished job; no new host import |
| take | builds the result | the same | answers the stored result | answers the stored result |
| the job's number, `ioWatch` | a token; the wake descriptor | the same | never reached, since take answers first. `ioWatch` stays without a binding there (`vmBoundOnly`: **read**, `compiler/backend/extern_catalog.mdk`) | never reached. `ioWatch` stays the `E-WASM-NO-BINDING` trap (**read**, `compiler/backend/wasm_emit.mdk`) |
| cancel | §4.1 | the same | answers "dead"; nothing is in flight | the same |
| room | `Ok None` when full | the same | never full | never full |

- **A profile without threads runs the operation inside its start.** The task does
  not park, and the other tasks wait as they do for the blocking form today. That
  is a capability the profile lacks, overlap, and not a change of meaning: G2
  already puts completion order outside the contract, and the result and the error
  are the same. `MEDAKA_IO_THREADS=0` gives native that binding, so the two can be
  compared on one machine.
- **Label grain.** Every new extern is under `FileRead` or `FileWrite`, which
  `eval/run`, `wasmgc/node` and `wasmgc/browser-worker` grant (**read**,
  `docs/design/TARGETS-DESIGN.md` §8.1), so each of them must bind every one. The
  inline binding is what makes that a few lines per extern. Each new extern is a
  row of `compiler/backend/extern_catalog.mdk`, checked by
  `compiler/backend/extern_catalog_gate_test.mdk`, with its lines in
  `test/EXTERN-DOMAIN-LEDGER.txt` and `test/EXTERN-ROW-LEDGER.txt` (G9).
- **`Clock`.** The library row carries `Clock` on every engine, since the body
  names `waitRead`. Every wasm profile and `eval/run` grant it (**read**, same
  table).
- **JSPI, later.** A host operation that answers with a promise (`fetchText`, an
  asynchronous file API) would bind start as "begin the promise" and `ioWatch` as a
  `Suspending` import that waits for the first settled promise or the timeout: the
  JS event loop in the place of `epoll_wait`, which is §5 item 6 of v2. The contract
  this design fixes is enough for that: a job has a number that can be waited on,
  and take answers `None` until it is done. On a host with only `Atomics.wait`
  nothing can wait on a promise (`WASM-ASYNC-DESIGN.md` §3.2), so such an operation
  stays the capability error it is today (`promiseImport`: **read**,
  `playground/medaka_host.mjs`). None of this is in this round.
- **The VM and the collector.** Loading a bytecode object turns the generational
  mode off (**read**, `runtime/medaka_rt.c`), so the pool meets that mode only in
  native code.

## 7. Proposed surface — for review

This section is a proposal. Names, the split into modules and the first set are
Val's to review; nothing here is settled.

### 7.1 Catalog externs

Two abstract types beside `LaunchTicket` in `stdlib/core.mdk`, indexed as it is:

```
export extern data FileReadJob (p : Authority FileRead)
export extern data FileWriteJob (p : Authority FileWrite)
```

Every start answers `Result (Int, String) (Option job)`: `Err` is the refusal or a
bad argument, at once, in the `(code, message)` form of the stream externs;
`Ok None` is "the pool has no room"; `Ok (Some job)` is a job in flight.

| Start | Arguments | Row | Job | Take |
|---|---|---|---|---|
| `readFileStartRaw` | `(path : String)` | `<FileRead path>` | `FileReadJob path` | `readJobTextRaw` |
| `readFileBytesStartRaw` | `(path : String)` | `<FileRead path>` | `FileReadJob path` | `readJobBlockRaw` |
| `listDirStartRaw` | `(path : String)` | `<FileRead path>` | `FileReadJob path` | `readJobNamesRaw` |
| `statFileStartRaw` | `(path : String)` | `<FileRead path>` | `FileReadJob path` | `readJobStatRaw` |
| `fileOpenReadStartRaw` | `(path : String)` | `<FileRead path>` | `FileReadJob path` | `readJobTokenRaw` |
| `fileReadStartRaw` | `(path : String)`, token, size | `<FileRead path>` | `FileReadJob path` | `readJobBlockRaw` |
| `fileCloseReadStartRaw` | `(path : String)`, token | `<FileRead path>` | `FileReadJob path` | `readJobDoneRaw` |
| `writeFileStartRaw`, `appendFileStartRaw` | `(path : String)`, `String` | `<FileWrite path>` | `FileWriteJob path` | `writeJobDoneRaw` |
| `writeFileBlockStartRaw`, `appendFileBlockStartRaw` | `(path : String)`, `ByteBlock`, offset, count | `<FileWrite path>` | `FileWriteJob path` | `writeJobDoneRaw` |
| `fsyncStartRaw`, `removeFileStartRaw`, `makeDirStartRaw` | `(path : String)` | `<FileWrite path>` | `FileWriteJob path` | `writeJobDoneRaw` |
| `renameStartRaw` | `(src : String)`, `(dst : String)` | `<FileWrite src, FileWrite dst>` | `FileWriteJob dst` | `writeJobDoneRaw` |
| `fileOpenWriteStartRaw`, `fileOpenAppendStartRaw` | `(path : String)` | `<FileWrite path>` | `FileWriteJob path` | `writeJobTokenRaw` |
| `fileWriteBlockStartRaw` | `(path : String)`, token, `ByteBlock`, offset, count | `<FileWrite path>` | `FileWriteJob path` | `writeJobDoneRaw` |
| `fileCloseWriteStartRaw` | `(path : String)`, token | `<FileWrite path>` | `FileWriteJob path` | `writeJobDoneRaw` |

The rest of the family:

```
-- None while the job is in flight; the label is the job's.
extern readJobTextRaw   : FileReadJob p -> <FileRead p> Option (Result (Int, String) String)
extern readJobBlockRaw  : FileReadJob p -> <FileRead p> Option (Result (Int, String) ByteBlock)
extern readJobNamesRaw  : FileReadJob p -> <FileRead p> Option (Result (Int, String) (List String))
extern readJobTokenRaw  : FileReadJob p -> <FileRead p> Option (Result (Int, String) Int)
extern readJobDoneRaw   : FileReadJob p -> <FileRead p> Option (Result (Int, String) Unit)
extern writeJobDoneRaw  : FileWriteJob p -> <FileWrite p> Option (Result (Int, String) Unit)
extern writeJobTokenRaw : FileWriteJob p -> <FileWrite p> Option (Result (Int, String) Int)
-- readJobStatRaw answers what statFile answers.

-- The number `async.waitRead` waits on: ready when the job is done.
extern readJobWaitRaw  : FileReadJob p -> Int
extern writeJobWaitRaw : FileWriteJob p -> Int
-- Ready when the pool has room for one more job.
extern poolRoomWaitRaw : Unit -> Int

-- Whether the job is dead: it never ran, or its result will be discarded.
extern readJobCancelRaw  : FileReadJob p -> <FileRead p> Bool
extern writeJobCancelRaw : FileWriteJob p -> <FileWrite p> Bool
```

Notes for the review:

- All are internal (`Raw`), as the stream and process primitives are.
- A take of the wrong shape answers `Some (Err …)`.
- Pooled results are `String`, `ByteBlock` and lists built at take. None is an
  `Array Int`: `fileReadRaw` and `readFileBytes` answer one today, eight bytes of
  scanned cell for each byte of file (**read**, `mdk_file_read`,
  `mdk_read_file_bytes`), and §3.3 rules it out for a worker.
- `hashFile`, `copyFileRaw` and the remaining names of class A have no start in
  this first set. A copy is a loop of pooled stream reads and writes in Medaka.
- V3-4 adds one extern, the wait number of a `LaunchTicket`; V3-5 adds a start and
  a take for a name lookup under `Net`.

### 7.2 Library modules

Following `net_async`, `process_async` and `stdio_async`, a parking sibling beside
each blocking module, with the names and results of the module it mirrors
(**read**: `fs.readFile : (path : String) -> <FileRead path> Result IoError String`;
`net_async.accept : Listener a -> Async <Clock, Net a | e> (Result IoError (Connection a))`).

**`fs_async`**, beside `fs`:

```
readFile       : (path : String) -> Async <Clock, FileRead path | e> (Result IoError String)
readFileBytes  : (path : String) -> Async <Clock, FileRead path | e> (Result IoError Bytes)
readLines      : (path : String) -> Async <Clock, FileRead path | e> (Result IoError (List String))
listDir        : (path : String) -> Async <Clock, FileRead path | e> (Result IoError (List String))
stat           : (path : String) -> Async <Clock, FileRead path | e> (Result IoError FileStat)
writeFile      : (path : String) -> String -> Async <Clock, FileWrite path | e> (Result IoError Unit)
writeFileBytes : (path : String) -> Bytes -> Async <Clock, FileWrite path | e> (Result IoError Unit)
appendFile     : (path : String) -> String -> Async <Clock, FileWrite path | e> (Result IoError Unit)
fsync          : (path : String) -> Async <Clock, FileWrite path | e> (Result IoError Unit)
removeFile     : (path : String) -> Async <Clock, FileWrite path | e> (Result IoError Unit)
makeDir        : (path : String) -> Async <Clock, FileWrite path | e> (Result IoError Unit)
rename         : (src : String) -> (dst : String) ->
                 Async <Clock, FileWrite src, FileWrite dst | e> (Result IoError Unit)
```

**`file_async`**, beside `file`, over the same `Reader p` and `Writer p`:
`openReader`, `read`, `readUntil`, `readLine`, `closeReader`, `openWriter`, `write`,
`flush`, `closeWriter`, and `withReader` and `withWriter` built on `bracket`.

Every function is one shape, kept in one internal helper:

```
-- Start until there is room; then take, parking on the job's number while it is in
-- flight.  The release is the job's cancel: it does nothing after a take, and when it
-- answers False (a mutation that is running) it parks until the job is done and drops
-- the result.  A start that answers Err has no job and nothing to release.
settle start number take cancel =
  bracket (startWhenRoom start) (job => released number take cancel job) (job => taken number take job)

taken number take job = deferThen (liftIO (_ => take job)) (answer =>
  match answer
    Some result => deferPure result
    None => deferThen (awaitAny [waitRead (number job)]) (_ => taken number take job))
```

What the review should look at:

- **`Clock` is in every row.** The wait is `waitRead`, which is `Wait <Clock | e>`,
  because `ioWatch` is "a timed wait, charged as the clock" (**read**,
  `stdlib/runtime.mdk`). Every `net_async` function carries it already. An
  asynchronous file read therefore adds `Clock` to a program's manifest.
- **The blocking forms keep their meaning.** `liftIO (_ => readFile p)` still
  stops every task; the documentation of `fs` and of `async.liftIO` should say so
  and name the sibling.
- **There is no `blocking`.** A program cannot hand the pool a closure (G10).

## 8. Must not preclude: isolates

Parallelism is not designed here. If Medaka later runs several isolates, each with
its own heap and scheduler, the runtime would need at least: an allocator and
collector state per isolate or a shared heap whose invariants allow many
allocating threads (today they name one, §3.3); regions per thread (they belong to
"the thread that opened the first one"); watch sets, the socket and stream tables
and the signal watches divided or shared on purpose (they are process-wide under
one lock); and a way to pass pointer-free cells between isolates.

What in this design could make that harder, and the choice made so that it does
not:

- **"The program's thread" is written as the owner of a job**, never as the main
  worker: start, finish and take run on the thread that started the job. The done
  list, the root list and the wake descriptor are fields of one owner record, of
  which there is one today.
- **Workers run C only and allocate nothing**, so they can serve any number of
  owners unchanged. A pool that allocated on behalf of the program would tie each
  worker to one heap.
- **The file bounds are already thread-local**, and judgement is on the owner's
  thread, so two isolates with different bounds do not meet in the pool.
- **The pool is not a place for Medaka work** (G10). CPU-bound work that should
  overlap is what isolates would be for, and nothing here pretends otherwise.

## 9. Slices

| Slice | Content | What it proves | Gate |
|---|---|---|---|
| **V3-0** | `MEDAKA_ASYNC_STALL_MS=N`: `mdk_io_watch` notes the time it returns and the time it is next entered while waits exist, and reports on standard error a scheduler round longer than `N` ms with the last extern performed. C only, off by default. | Where real programs stall, before anything is pooled (`agent-service/`, `pds/`). | A fixture in `test/async_fixtures/` whose round holds a 50 ms blocking call: the report names the extern. |
| **V3-1** | The pool: threads, job, ticket, wake descriptor, the job range in `mdk_watch_add`, room, cancel, the retire hook; `readFileStartRaw`, `readFileBytesStartRaw` and their takes on every engine. | G5a, G10, G12. The ticker's gap under a 1 GiB read falls from 669 ms to the probe's floor. | The stall probe of §12 as a fixture of `test/diff_async_test.mdk`; ten thousand concurrent small reads under `MDK_GC_STRESS=1`, and under `MEDAKA_GC_GENERATIONAL=1` with `MEDAKA_GC_GEN_VERIFY=1` (`test/gc_generational_test.mdk`); the same fixtures with `MEDAKA_IO_THREADS=0`, on the evaluator and on wasm, same lines; `compiler/backend/extern_catalog_gate_test.mdk`. A ThreadSanitizer build of the runtime runs the fixtures once before merge. |
| **V3-2** | The rest of §7.1's path operations and `fs_async`. Needs `bracket` and `onCancel`. | G11, G13, G14. | For each function, the pooled and blocking forms agree on a table of cases, errors included; the authority fixtures of the blocking forms run against the pooled ones, with the performed-call log compared; a cancelled write is on disk whole or not at all; `timeout` over a read returns at its deadline with the worker still busy. |
| **V3-3** | Streams and `file_async`. | §3.8 item 2. | Two tasks write through one writer and the file holds their blocks in start order; a close behind a read in flight; `withReader` cancelled closes the stream. |
| **V3-4** | The wake for launches; `process_async` waits on the launch's number and on the child's descriptors; `stdio_async` waits on its pins. | G6 for children and standard input. | The program of §5.2 makes fewer than ten wait calls in its two seconds, counted in the performed-call log; `test/process_runtime_test.mdk` and `test/stdio_async_runtime_test.mdk` unchanged. |
| **V3-5** | Name lookups as slow-lane jobs; `netResolve`, `netTcpConnect`, `netTcpListen` stop calling `getaddrinfo` inline under a task; a parking `resolve` in `net_async`. | The lane cap; one bounded mechanism in place of a thread for each dial. | With every slow-lane worker held by a lookup that does not answer, a file job completes; the connect fixtures of `test/async_fixtures/` unchanged. |
| **V3-6** | The kqueue arm of `ioWatch`. | R3 on macOS. | The nightly macOS smoke; required checks are Linux-only. |

V3-0 is independent. V3-1 needs nothing from the surface work; V3-2 and V3-3 need
`bracket`. V3-4 and V3-5 need V3-1 only. Every slice that adds an extern touches
`stdlib/runtime.mdk`, `runtime/medaka_rt.c`, `compiler/backend/extern_catalog.mdk`,
`compiler/eval/eval.mdk`, `compiler/backend/llvm_emit.mdk` and
`compiler/backend/wasm_emit.mdk`, and so is gated by the fixpoint (the steps of
`test/CAPABILITY-MATRIX.md` § "How to add a new primitive").

### 9.1 The ThreadSanitizer run

The run a slice's gate asks for is made by hand: no check builds the runtime
with a sanitizer. A program's IR is kept (`MEDAKA_NO_LTO=1 medaka build
--no-confine --keep-ir`) and compiled alone with `clang -O1 -c`.
`runtime/medaka_rt.c` is compiled with `-fsanitize=thread -g -O1 -pthread`, with
`runtime/` and the vendored collector's headers on the include path, and the two
objects are linked with `-fsanitize=thread`, the collector's archive and `-lm`.
A program that starts a process or reads standard input needs
`runtime/medaka_process.c` and `runtime/medaka_stdio.c` compiled and linked too,
and a link by clang needs `-no-pie`. The same link without the sanitizer runs a
program against a changed copy of the runtime, which is how a mutant of the pool
is tried. gcc's sanitizer does for the runtime where clang's is not installed. The
collector is not instrumented, so the program runs with
`TSAN_OPTIONS=report_signal_unsafe=0`, under `setarch -R`. A run with no report
counts only beside a seeded race which the same build does report.

V3-1's run: `pool_reads_many` with ten thousand tasks, `pool_read_overlap`,
`pool_blocked_reads`, `pool_cancel_lets_go`,
`test/engine_fixtures/read_pool_jobs.mdk` and loops of start, cancel and take
gave no report, and `mdk_pool_give` without the pool's lock gave reports. The sanitizer
does not see the collector, so it says nothing of a cell let go while a worker
writes it: `pool_blocked_reads` is the check of that.

No gate reaches `mdk_pool_retire` with a job in flight, since a program takes
its domain before its first start. The review of V3-1 linked a runtime that
takes the domain in the middle of a run: an idle worker made before the domain
took no job after it, a read queued across it was refused by the domain, and
with the retire call removed the forbidden file was read.

## 10. Triage

Each choice below was put to the three questions of the `decision-triage` skill:
Q1, does an existing law or fact of the tree settle it; Q2, does a mature
language's mechanism settle it, and is it regretted there; Q3, which answer ages
better. An adoption is not a ruling; Val can overturn any of them. The first three
change text she has ruled or approved, and are the ones to show her.

| # | Adopted | Settled by |
|---|---|---|
| 1 | Pool threads are plain threads that never allocate; the program's thread allocates before or after (G5a amends a sentence of G5) | Q1: the allocator's own invariants (§3.3) and the lookup thread. Q2: Lwt runs a job's C function on another system thread and returns to the main thread by notification (**fetched**); its result is built there (**recalled**) |
| 2 | A cancelled mutation is waited for; a cancelled read is abandoned (§4.1). `timeout` over a pooled write can run past its duration | Q1: G4 and the approved scope rule. Q2: Trio, AnyIO, Eio (**fetched**) |
| 3 | The rows of pooled operations carry `Clock` | Q1: the catalog's rule for `ioWatch`; every `net_async` row |
| 4 | The worker fills the pinned, pointer-free cell the program will hold; a whole file is read in two phases | Q1: measured, §2.4: a copy at completion costs what the stall cost |
| 5 | A completion is a wait on a third range of number in `ioWatch`; one wake descriptor; no change to `Wait` | Q1: `mdk_watch_add` already tells tokens from descriptors |
| 6 | Authority is judged in start, on the asking thread; the final `openat` under the held directory is the worker's | Q1: thread-local bounds, collected grants, `mdk_process_submit_granted`, the effects claim |
| 7 | Take carries the label, at the job's own index, and judges nothing again | Q1: a take performs no I/O; the read was judged at start (amended 2026-12-30) |
| 8 | One shim in three parts; the blocking extern is the three in sequence | Q1: the targets law's one meaning; it is what makes the inline binding and G14 free |
| 9 | Jobs in flight are bounded; `Ok None` means no room; room is handed out oldest first | Q1: a judged job holds a descriptor; the `netTry*` convention |
| 10 | One stream runs one job at a time in start order; no order between paths | Q1: the handle table's lock and borrow count. Q2: libuv gives none between requests (**recalled**) |
| 11 | No running system call is interrupted | Q2: libuv cancels only work that has not started (**recalled**) |
| 12 | Name lookups fold into the pool on a lane capped at half | Q2: libuv, `(nthreads + 1) / 2` (**fetched**) |
| 13 | The process submission worker stays and gains the wake | Q1: its Landlock and launch constraints; G6 |
| 14 | `runCommand`, standard input and standard output are not pooled | Q1: `process_async` and `stdio_async` exist; an abandoned read of standard input would swallow input |
| 15 | Every operation of the asynchronous file surface is pooled, cheap ones too | Q2: libuv and Tokio pool all of them (**recalled**); Lwt's choice of method per call was deprecated (**fetched**, by title) |
| 16 | No `blocking (closure)`, no shim that only computes | Q1: G1 |
| 17 | `fs_async` and `file_async`, mirroring `fs` and `file` | Q1: `net_async`, `process_async`, `stdio_async` |
| 18 | Threads on demand, cap 16, `MEDAKA_IO_THREADS`, idle exit, retired around `landlock_restrict_self` | Q1 for the retire hook; Q3 for the rest, and the number is provisional |
| 19 | A profile without threads runs the job in its start | Q1: the targets law; G2 |
| 20 | No io_uring | Q1: the runtime's own seccomp filter refuses it (**read**, `runtime/medaka_rt.c`); R3 |
| 21 | The kqueue arm is a later slice behind `ioWatch` | Q1: R3 |
| 22 | The stall report of V3-0 | Q2: asyncio's debug mode, Node's `--trace-sync-io` (**recalled**) |

**No decision survived triage.** One question is outside this document and is
passed on: whether `exit` called in a task unwinds scopes. If it does, a mutation
in flight is waited for by its finalizer; if it does not, the write is cut where
the kernel was, as it is today for any call in progress.

## 11. Named limits

- A `timeout` over a pooled mutation returns when the mutation settles (§4.1).
- An abandoned read holds a worker until the kernel answers; enough of them stop
  the lane (§4.1).
- A path that `mdk_text_special` names is opened on the program's thread (§3.6).
- A file with no size, or one that grew, is copied at take (§3.4).
- On a profile without threads a pooled operation overlaps nothing (§6).
- The blocking form on a stream waits for a job in flight on that stream (§3.8).

## 12. Measurement log

Run 2026-12-29 in `/root/medaka/.claude/worktrees/agent-aa806bbcf719edc2f` at
`f07b7b84ab`, on the shared Debian 13 box (12 cores, 32 GB). `$WT` is that worktree
and `$S` the session's scratch directory, where the probe sources are. Every probe
ran under `systemd-run --quiet --scope -p MemoryMax=3G timeout 120`.

```sh
/var/tmp/medaka-build-slots/run.sh make -C "$WT" medaka          # exit 0
"$WT/medaka" build "$S/stall.mdk" -o "$S/stall"                  # §2.1; also small, judged, idle
dd if=/dev/zero of="$S/big.txt" bs=1M count=1024                 # the 1 GiB file
"$S/stall" none x
"$S/stall" read "$S/big.txt"                                     # twice
dd of="$S/big.txt" oflag=nocache conv=notrunc,fdatasync count=0  # drop that file's cache
"$S/stall" read "$S/big.txt"
"$S/stall" hash "$S/big.txt"
"$S/stall" run 0.5
"$S/stall" fsync "$S/synced.txt"
"$S/stall" list "$WT/test"
"$S/stall" resolve name-that-does-not-exist.invalid
cc -O2 -pthread "$S/hop.c" -o "$S/hop"
"$S/hop" 200000 "$S/big.txt"                                     # §2.4 rows 1, 6, 7
"$S/small" "$WT/AGENTS.md" "$WT/test"                            # §2.4 rows 2, 3
"$S/judged" "$WT/AGENTS.md" "$WT/test"                           # §2.4 rows 4, 5
"$WT/medaka" run --policy "$WT/scripts/agent/read.toml" "$S/census.mdk" "$WT/stdlib"   # §2.3
strace -f -c -o "$S/idle.strace" "$S/idle"                       # §5.2
```

- `stall` is quoted in §2.1. Its ticker sleeps 2 ms; the floor of 8.4 ms is the
  probe's own.
- `hop` hands 200,000 empty jobs to one worker through a mutex and a condition
  variable and waits for an eventfd with `epoll_wait`; then it times a worker
  reading the file into the caller's buffer, and into its own buffer followed by
  the caller's `memcpy` into a fresh one.
- `small` and `judged` time each call over 2,000 to 200,000 repetitions; `judged`
  declares `main : <Clock, FileRead "<worktree>/*", Stdout> Unit`.
- `idle` starts `/bin/sleep 2` with `process_async.startUntil` and waits for it
  with `waitUntil`.
- `census` strips comments and strings, takes a whole-word mention of a blocking
  extern's name in a declaration as a use, and closes over calls between library
  declarations and their imports. A module's own declaration of the same name
  hides the extern. Its limit: a local variable named like an extern would count.
  `readFile` was checked against the compiler's own reference search: the only
  library use outside tests is `fs_host.readFileRaw`.

**Fetched** on 2026-12-29 by web search, from the results' own text: Trio's
`abandon_on_cancel` defaults to `False` (Trio 0.31 source, and AnyIO's
documentation of the same default); libuv's slow-work threshold is
`(nthreads + 1) / 2`, `getaddrinfo` is slow work, and the pool defaults to 4
threads under `UV_THREADPOOL_SIZE` (libuv documentation and `threadpool.c`); Eio's
thread pool says systhreads "do not respond to cancellation once running"; Lwt's
job description says the C function "may be executed in another system thread",
and `set_default_async_method` is deprecated.

## 13. Not verified

- **Nothing is prototyped.** The pool's cost on top of the 9.88 µs round trip (the
  judgement, the scheduler's park and wake, the take) is not measured, so the cost
  of a small pooled read is an estimate from its parts.
- **The collector with a plain thread writing into a pinned cell** is argued from
  the runtime's comments and the settings it makes, not run. V3-1's stress
  fixtures are the check. The vendored collector's patches under `runtime/bdwgc`
  were not read.
- **macOS**: nothing here was run there. The pipe as wake descriptor, the
  held-directory walk without `openat2`, and the kqueue arm are unchecked.
- **The seccomp filter** was read as a list of refusals; that it lets `eventfd2`
  through was not tested. A pipe is the fallback.
- **The VM**: that a new catalog row reaches the VM with the native binding is
  read from the generated table, not run. What `medaka repl` withholds
  (`mdk_session_withheld`) was not checked against the new externs.
- **Why `process_async` and `stdio_async` tick** when the descriptors exist was not
  found in the source; V3-4 assumes a descriptor wait can replace the tick and must
  show it.
- **`Bytes`**: whether any public function can store into the block under a `Bytes`
  was not read (§3.4).
- **Cold and remote storage**: one run with one file's cache dropped; no network
  file system, no spinning disk, no slow name server.
- **`fetchText`** has no library caller; its native binding was not read.
- **`agent-service/` and `pds/`**: found by search; their call sites were not read.
- **Recalled, not opened this session**: the default pool sizes of Trio and Tokio;
  that Tokio and asyncio abandon a running blocking call on cancellation; that
  libuv cancels only work not yet started and gives no order between requests on
  one descriptor; that an Lwt job's result is built on the main thread; asyncio's
  debug mode and Node's `--trace-sync-io`.
- `docs/README.md` is generated and was not regenerated for this file.
