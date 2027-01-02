# Async runtime v2 — the ASYNC-DESIGN §5 swap

**Status:** IMPLEMENTED 2026-09-02 (design locked 2026-07-16, amended §0a) — all four stages landed; the staging table marks each; implementation was staged as
tracking issue #500 (stages #496 A1 · #497 A2 · #498 A3 · #499 A4). Nothing below
is built yet; per-stage DONE markers land here as stages merge. Companion to
[`archive/design/ASYNC-DESIGN.md`](../../archive/design/ASYNC-DESIGN.md) (v1, IMPLEMENTED),
whose §0 decisions D1–D8 remain authoritative and are *inherited*, not reopened, here.

---

## 0. Locked decisions

| # | Decision | Rationale |
|---|---|---|
| **R1** | Runtime implementation language: **C**, extending `runtime/medaka_rt.c`. Reaffirms the 2026-06-16 decision. | What the runtime needs from native code is ~150–250 lines of syscall glue added to an existing 2,100-line C file; the scheduler *logic* stays pure Medaka (§4.3). Rust is wall-to-wall `unsafe` at the tagged-i64/Boehm boundary (the borrow checker buys nothing there); tokio-style runtimes both duplicate the scheduler Medaka owns in-language and keep task memory Boehm can't scan (use-after-collect). Revisit only if Medaka wants a real external library (TLS, HTTP) — crates beat hand-rolled C there. |
| **R2** | Model adoption: **OCaml Lwt for semantics, libuv/Node for architecture.** | Lwt is the existence proof that monadic promises + bind-as-yield-point + single-thread cooperative scales to real systems (MirageOS) — and it is what v1 already shipped. libuv is the decades-proven architecture for exactly our contract: one event-loop thread, readiness reactor, timer heap driving the poll timeout, blocking-only ops eventually offloaded to a pool. Rejected: **Go** (M:N parallel goroutines violate the locked D3 no-parallelism contract; preemption needs deep codegen support), **Tokio** (work-stealing multithread — same D3 violation, plus R1's GC conflict), **Erlang/BEAM** (preemptive process isolation is a different language's soul), **Python asyncio** (right model, but its exposed-event-loop API is the cautionary tale — Medaka's loop stays invisible behind the drivers). A bonus of the choice: the JS event loop is the same shape, so the WasmGC backend's eventual async story maps onto the host loop instead of fighting it (§6.5). |
| **R3** | Readiness syscall: **`poll(2)` only** in v2, wrapped by one extern. | POSIX — ONE code path satisfies the dual-platform (Linux + macOS) invariant; O(n) scan is irrelevant below ~1k fds. epoll/kqueue becomes a drop-in optimization behind the same extern later, zero API change (§6.4). |
| **R4** | v2 scope: **I/O overlap only.** `sleep`, `awaitReadable`/`awaitWritable`, async accept/recv/send, the real scheduler. **No `spawn`/`Task`, no cancellation — and therefore no `race`/`timeout`.** DNS (`getaddrinfo`), file I/O, and `netTcpConnect` (which resolves internally) stay blocking, documented. | Race without cancellation silently leaks the loser — exactly the trap D8's structured-first stance exists to prevent. Cancellation is the hardest open semantic question (fd/effect lifecycle of a dropped task) and must not block the overlap payoff; §6.1 names its seam. Blocking DNS/file matches libuv's own history (thread pool came later) — §6.3. |
| **R5** | Engine posture: **native-first, with capability-matrix ledger rows.** | The interpreter implements zero net externs today (the T7 family in `test/CAPABILITY-EXCEPTIONS.txt`); wasm rejects net as PERMANENT (`wasm_emit.mdk` gapL). The five new externs join those families with explicit rows — stated, never silent (G9). The A1 scheduler + `sleep` are pure Medaka over existing externs and work on **all three engines**. |
| **R6** | Effect-row honesty: **one driver.** `runAsync : Async e a -> <e> a` IS the scheduler, and `main : Async _` dispatch applies it on every target. Amended 2026-09-21 (#3320); the original two-driver form is below. | A driver must perform the program's row and nothing wider. The scheduler reaches that by never naming a clock or a poll extern itself: a `Wait` carries the capability whoever built it already performs (`sleep` and `deadlineAfter` are already `<Clock>`, `waitRead`/`waitWrite` already `<Net _>`), and the scheduler calls through the parked wait. A compute-only program therefore drives at `<>`, a sleep-only program at `<Clock>`, and no caller gains an atom its own program does not perform. **Superseded:** two drivers — `runAsync` as the v1 pure trampoline, plus a second one typed `Async e a -> <e, Clock, Net _> a` for the scheduler — because the scheduler statically performed `<Clock>`/`<Net _>` for programs that never parked, and folding that into `runAsync` would have taxed every pure async program's manifest. Carrying the capability on the wait removes the premise, so the split, and the `Await` panic that named the second driver, are both gone (§4.4). |

Inherited and **not reopened** (v1 D1–D8): value-level monad; no `<Async>` effect;
cooperative contract — interleave-at-yield, single thread, no observable parallelism;
errors ride `Result`, no rejection channel, `panic` aborts the process; `main : Async`
entrypoint; structured concurrency first.

---

## 0a. Amendments (ruled 2026-09-02, recorded on #500)

Re-derived after the graded-interfaces work (`Deferred*` family, `defer` blocks,
declared kinds). R1–R6 and G1–G9 stand. Four scope amendments make the result
usable for a real program (a TCP server), which the overlap-only scope could not
express: an accept loop cannot be written with `concurrent` (it waits for every
child), and a non-blocking socket ignores the `SO_RCVTIMEO` timeout the blocking
API relied on.

| # | Amendment | Replaces |
|---|---|---|
| **M1** | `Await` takes a **list** of waits (`Await (List (Wait e)) k`), woken by any one. A deadline is the wait set `[waitRead fd, deadline]`; the task itself decides what to do when the timer fires, so nothing is ever dropped. `Wait` is indexed by an effect row and abstract outside `async`: a wait is built, not constructed, and each builder fixes `e` to the row its own extern performs — `waitRead`/`waitWrite` to `<Net "_" \| e>`, `waitAt` to `<Clock \| e>`, `waitFlag` to any `e`, a flag being set by another task rather than polled. The poll and the clock read therefore happen under a parked wait's own capability, never under one the driver names for itself (R6, #3320). | §4.1's single, unindexed `Wait` |
| **M2** | A `Spawn (Async e Unit) k` arm with `spawn`, `spawnTask : Async e a -> Async e (Task a)`, and `await`. `Task a` is two `Ref`s the child fills; `await` parks on `WaitFlag`. The driver returns only when every spawned task has finished (structured: the root is the scope). A program whose remaining tasks can never be woken panics rather than hangs. `concurrent` is built on spawn, so nested fan-out is free and every child is scheduled independently (G7). Amended 2026-12-30: the `Spawn` arm and the bare `spawn` and `spawnTask` are retired, and a task starts through a `Scope` (S1, S3 below); `Task`, `await`, the driver's return and the deadlock panic stand. | R4's "no spawn/Task", D8's deferral |
| **M3** | Per-operation deadlines on the net surface (`recvWithin`, `sendAllWithin`: `Err` on expiry, the shape the blocking `setTimeout` produced). **General cancellation, `race`, and `timeout` of an arbitrary task stay out**: dropping a parked task needs a cleanup story (the language has no catchable exit) and gets its own design. | R4, unchanged in spirit |
| **M4** | `main : Async _` dispatch goes through the driver on **every** engine (#2506: `medaka build` used to force the inert value and print a heap pointer). The rewrite is `main_autoprint.asyncWrapModules`: the `async` module's driver is pinned under an unspellable name and imported into the entry module. Every target applies the same name, `runAsyncMain` — including the WasmGC target, which has no clock host-imports and no longer needs a driver of its own, because the scheduler names no clock extern (R6, #3320). | §4.4's interpreter-only dispatch |

Also: `sleep` takes a `Duration` (`time/duration.mdk`), matching `net.setTimeout`;
`concurrent : List (Async e a) -> Async e (List a)` has a pure arrow; the async net
surface lives in a sibling stdlib module named `net_async` (A3) over `net.mdk`'s handles, whose
constructors become `public export` (handles stay mutually unconfusable, become
forgeable from an `Int` — accepted).

Two facts the implementation learned, worth knowing before writing against the type:
an effect row written as a type ARGUMENT is invariant (#1094), so a `defer` block's
statements must share one index — write the labels (`Async <Clock, Stdout> Unit`), not
the `IO` alias, and prefer `putStrLn (display x)` (`<Stdout>`) over `println` (`<IO>`)
inside `liftIO`; and a NAMED pure function passed as a `deferThen` continuation closes
the index to `<>` (its arrow row is `<>`), so pass a lambda (`ts => awaitAll ts`).

Delivery: two PRs on one branch — S1 (A1 + M2 + M4, all-engine, compiler driver
touched), then A2 + A3 + A4 together.

**Review round (2026-09-02, independent adversarial review after both PRs merged)** found and
fixed: (1) G7 was false as built — parked tasks were only examined when the run queue was
empty, so one task that never parks starved every timer and socket and a `recvWithin`
returned a wrong `Err "timed out"` at exit 0; the scheduler now runs in ROUNDS (one pass over
the queue as it stood) and gives parked tasks a non-blocking wake at the end of every round.
(2) G1 was false as built — `runAsync` ran each spawned child to completion, so
`runAsync (concurrent …)` no longer interleaved as v1 did; `runAsync` is now the same run
queue minus the clock (only task flags can wake), pinned by
`test/engine_fixtures/async_interleave.mdk`. (3) The `main : Async` detection keyed on the
bare tycon name and the build path never re-checked the wrapped program; detection now keys on
the type's ORIGIN (`OriginModule "async"`), a non-`Unit` payload is a named diagnostic, and
every build path re-checks the rewritten program. (4) `sendAll`/`sendAllWithin` were
O(payload²) and the deadline was checked after each copy; the loop now keeps an offset and
`netTrySendFrom` copies at most 64 KiB per call, with the deadline checked first. (5) The run
queue is a two-list queue (was a list append per push); parked tasks wake oldest-first.

## 0b. Amendment M5: cancellation (ruled 2026-12-29)

M3 left general cancellation to a design of its own, because dropping a parked
task needs a cleanup story and the language has no catchable exit. This is that
design. R1–R6 and G1–G9 stand.

**The contract.** A cancelled task ends at its next wait. Its finalizers run,
the code after the wait does not, and the task that asked sees a value: `timeout`
and `until` answer `None`. Nothing inside the cancelled task can observe the
cancellation, catch it or go on after it, so there is still no catchable exit in
the language and no rejection channel in `Async`. The rejected alternative was a
cancellation the task receives as a value and may ignore, which every operation
would then have to thread, as the `…Until` variants and `CancelToken` do today.
Tokens stay, for a task that is asked to stop and decides for itself.

| Rule | Text |
|---|---|
| **C1** | A task is cancelled only where an operation that can wait begins, where it is parked, or where it yields. A step is never cut in two, and a task that is running when it is cancelled goes on until then. |
| **C2** | A cancelled task ends at the next operation that can wait, whether or not the operation has to wait this time: every such operation of the library begins with `checkpoint`, which ends a cancelled task and adds no step, or with `attempt`, which is `liftIO` for the call with which an operation looks at what it waits for and makes the test in the step that makes the call. Every look is an `attempt`, the first and the one after each wake, so no task looks once it has been cancelled. A task cancelled while it is parked ends when it wakes, whatever woke it, with one exception that keeps a hand-off whole. An operation that another task completes by handing it something (a channel slot filled or emptied) waits with `awaitHandOff`, which is given a test of whether that has happened and the look to make after the wake: a cancelled task that has been served goes on, at the wake and at that look, and ends where its next operation begins. So an operation that ends with its task has not happened, and one that has happened is not undone: a `send` cut short has not sent, and a value handed over is not lost. A permit is not such a thing, because it can be given back: a task cancelled while it waits for one ends at its wake, and a permit passed to it by then goes on to the next task in the line, so a task cancelled in the line does not go in. A task that has its permit before it is cancelled is in, and ends at its next operation that can wait, as any other does. A wait that ended for any other reason lets no cancelled task through: a channel that closed, a deadline, or an awaited task that ended hands over nothing. `timeout`, `until`, `concurrent` and `concurrentAtMost` begin with a `checkpoint` as well, a worker of `concurrentAtMost` takes one before each job, and `sendAll`, a pipe write and a write to standard output take one before each chunk and none after the last, so a write that has put its whole message out answers, and answers that it did without asking its deadline or its token. `bracket`, `finally`, `onCancel` and `shield` are not operations that wait and take none: a loop whose every wait is shielded or in a finalizer is never cancelled, and takes a `checkpoint` of its own. |
| **C3** | A finalizer (`bracket`'s release, `finally`, `onCancel`) runs once, is not itself cancelled, and may wait. Its first step runs in the scheduler turn the task is cancelled in, before any other task, so undoing a registration (leaving a channel's line) cannot be overtaken by a task that would serve the waiter. The finalizer around it starts in the step it ends in, so finalizers of one step each all run in that turn; one of several steps lets other tasks run between its steps. A release is applied to what was acquired when it runs, after the use. |
| **C4** | `timeout` and `until` answer only after every scope opened inside them has ended, which a scope does when each of its tasks has finished or has been cancelled and has unwound (S1). The answer is `None` when their task was cut short, as it is when a task of one of its scopes was (S2), and `Some` only when it ran to its end, whether or not the trigger fired meanwhile. A task cut short by a region inside this one, for that region's own trigger, is that region's: it answers `None` and this one goes on. A task that a scope inside cancelled itself, by `Scope.cancel` or as the loser of a `race`, is that scope's affair (S2) and does not make the answer `None`. The tasks of a scope that a finalizer or a shielded task opens are waited for, and are not cancelled. One it starts through a `Scope` from outside is that scope's (S3). |
| **C5** | `await` on a cancelled task ends the awaiting task when that task is cancelled too, and otherwise panics, as a deadlock does. Code under `shield` or in a finalizer is not cancelled, so it gets the panic: it reads such a task with `async.task.join`, the total form, which answers `None`. |
| **C6** | A program that uses none of this runs the same steps in the same order as before: the context a task is handed adds an argument to each bind and no step. The interleaving goldens of G1 did not move. |
| **C7** | A trigger that is found together with what an operation waits for comes first: the operation is cut and has taken nothing, unless it is a channel operation that another task has served, which has happened (C2). It follows from C2 and from the order of two wakes. The tasks found ready at one look run in the order they parked, a region's watcher parks before anything its body waits for, and the watcher cancels in its wake, so a body task found ready at the same look wakes cancelled and ends there. What it waited for is still there, and the same operation begun again answers it: a `recv` under a `timeout` of no time tries its socket once and does not wait, because a socket operation written directly under the limit makes its first look before the watcher can wake. `await`, `join` and the channel operations make that look too. An operation in a task started inside the limit begins too late for it. Two builds that let the operation win the tie were dropped for what they lost; they are described with the retirement of the limited operations below. |

**The mechanism.** `steps` hands every task a context: the event that cancels it
and `abort`, the step it takes in place of parking once it is cancelled. `Then` receives the context with its
continuation. A park inside a cancellable context adds the cancelling event to
its waits and decides on waking (C1, C2); a wait made with `awaitHandOff` asks
its test first. `steps` and the continuation it is handed perform
the task's row, so `abort` is called where the cancellation is seen and the
frames follow one another without a turn in between (C3). A `bracket` puts its
release in front of the `abort` it found, and a scope its wait for its tasks,
so calling `abort` unwinds the frames innermost first and ends at the region,
which continues its own continuation with `None`, or goes on unwinding when
the task around it is cancelled as well (C4). A region is a body and a watcher task parked on the trigger;
its event is a child of the event around it, so cancelling an outer region
cancels the inner ones. No C and no extern was added.

**Cost.** A loop of 8 million binds runs 4.0% more instructions (4.91 to 5.11
billion, `perf stat`, native), from the one more argument.

**Rejected for C2.** Four other rules were built and broken before this one.

- *A wait for an event that is set always lets a cancelled task through.* Two
  cancelled tasks that serve each other's waits never end: a sender and a
  receiver on one channel ran on under a `timeout` that had fired. Kotlin's
  channels had this rule, as atomic cancellation, and replaced it with a prompt
  one in kotlinx.coroutines 1.4.0 (its `Channel` documentation, read
  2026-12-29).
- *Each event lets one task through.* The same pair still never ends, since
  every wait has an event of its own, and of several tasks cancelled on one
  event only the first goes on: three tasks handed a ticket each gave one back.
- *A cancelled task ends at whatever wait it reaches, served or not*, checked
  at the wait and not before the task joins a line. `Async` is abstract, so a
  module outside `async` joins a line in one step and waits in a later one
  (`async.channel` does), and a task served between the two was cancelled with
  the value in its hands: 24 of 3,000 random channel programs lost a value.
- *A cancelled task goes on past a wait once, when any event it waits on is
  set.* A set event is not a hand-off. A producer that closed its channel in a
  finalizer as it was cancelled let the cancelled consumer's `recv` answer
  `None`, and the consumer ran its end-of-stream code after the `timeout` had
  fired (49 of 50 runs); `join` on a task cancelled with its caller answered
  `None` and the code after it ran. Entering a region was no checkpoint
  either, so a cancelled task that looped over `timeout` never ended.

The rule adopted is Trio's: "Raising Cancelled means that the operation did not
happen" (its reference, "Cancellation and primitive operations", read
2026-12-29). Trio gets there by undoing a wait in the step that cancels the
task; here the task asks, when it wakes, whether its operation was completed,
and a cancellation that came too late is seen at the next checkpoint. Only the
operation knows what a hand-off is, so the test is the operation's, and a
module outside `async` that serves waiters writes its own (`async.channel`
does). Such an operation begins with `checkpoint`: without it, a cancelled
task that was just served could join another line and be served again, and so
on without end. Kotlin's answer to the same loss is the other one, a prompt
cancellation that may drop a delivered value, with a hook
(`onUndeliveredElement`) to dispose of it; it leaves a `send` that reports
failure and was received.

**The test and the look are one step.** A lifted call runs a scheduler turn
after the bind that reaches it, so an operation written
`checkpoint (deferThen (liftIO look) rest)` tested the cancellation a turn
before it looked. In that turn a task cancelled with it could run a finalizer.
A producer closed its channel there, and the consumer's `recv`, begun before
the cancellation and looking after it, answered `None` and ran its
end-of-stream code: 25 of 615 schedules of two such tasks. A `send` on a full
channel, a `recvUntil` under a token the finalizer cancelled, an `awaitUntil`
(both since retired) and an `accept` did the same, 25 to 48 of 2,250 schedules
each. The look after
a wake had the same turn before it, and one more for the bind between the two.

So the test belongs to the look. `attempt act` is `liftIO act` with the test of
cancellation made in the step that calls `act`, and every look of an operation
is written with it: the first, the one after each wake, and each of two looks
that an operation makes before it parks, as a limited socket operation asked
its limit and then tried the socket. `awaitHandOff` takes the look after its
wake as an argument and makes it under the same test as the wake, cancelled
and not served. Neither adds a step or moves one, so C6 holds as before
(200,000 generated programs, the same steps as on `main`). The other code of a
task is not tested: between two operations that can wait a running task goes
on, as before.

A first fix made `checkpoint` and the wakes test again at the next step of the
task instead, and was dropped. A bind is a step of its own, so the step after
a wake is the bind and not the look, and what the test covered depended on how
the operation happened to be written.

### Scopes

`scope body` is the owner that `timeout` and `until` are for their one task,
made into a value the body can hand on. Its rules:

| | Rule |
|---|---|
| **S1** | A scope answers once its body has finished and every task started through its `Scope` has ended. `race`, `concurrent`, `concurrentAtMost` and `net_async.serve` are scopes, so none of them leaves a task of its own running. There is no other way to start a task. |
| **S2** | `Scope.cancel` cancels the tasks of the scope and not its body, which goes on and gives the scope its value. A task of the scope that calls it is cancelled with the others. Cancelling the task that opened the scope cancels its tasks with it, and the unwinding waits for them, as C4 has it for `timeout`. A scope whose body has its value answers it though the opener is cancelled while the scope waits for its tasks, when each of them ran to its end or was cancelled by the scope itself; it does not answer when that cancellation cut one of them short. |
| **S3** | A scope owns what is spawned through its handle and nothing else. A task is the scope's whose handle started it, wherever the call is made: a `shield`, a finalizer, a `timeout` or an `until` around the call does not own it and does not keep that scope's cancellation from it. Work that must be shielded opens its scope inside the `shield`. |
| **S4** | A scope is open until its body has finished and none of its tasks is running, so a task of a scope may start others through it. Spawning through a scope that has ended panics: the handle escaped, which is a mistake in the program. |
| **S5** | `race` answers the value of the first task to finish and cancels the rest. A task that finishes in the turns before its cancellation reaches it has run to its end, and its value is dropped: the same window as a `timeout` that fires as its task finishes. Once a race has its first value and has cancelled the others, it answers though the task that began it is cancelled while they end (S2). Cancelled in the turns before that, it does not answer, and the value is lost: its body is a task that waits for the first value, and a cancelled task ends at its wake (C2). `race []` is `None`. |

The mechanism is a `Region` for the tasks and nothing new in the scheduler. The
body runs under the context it was opened in, with an `abort` that waits for
the tasks before the unwinding goes on. The tasks run under a stop event that
is a child of the one that cancels the body. The scope's two waits, for its
tasks at the end of the body and in `Scope.join`, park on the region's idle
event, which is made anew once it has been set, since a scope can fill and
empty more than once.

`async` exports `scope`, `race` and the type `Scope`; the operations on a scope
are `spawn`, `spawnTask`, `cancel` and `join` of `async.scope`, written
`Scope.spawn` at a call, as `Channel.send` and `Task.join` are. `async` also
exports them as `spawnIn`, `spawnTaskIn`, `cancelScope` and `joinScope`, for
`async.scope` to wrap: the scope's representation is private to `async`.

The bare `spawn` and `spawnTask`, which started a task of the `timeout` or
`until` around the call, or of nothing, are retired. With them went the
`Spawn` step, the region a task's context named for such tasks, and the
count a `timeout` or `until` kept of them: a region is now a body and a
watcher, and only a scope counts tasks. While both existed, a task that a
scope's task started with the bare `spawn` belonged where one started by the
scope's opener would, which kept `concurrent` on its old steps (the same trace
as before over 200,000 generated programs).

`net_async.serve` answers the error that ended its accept loop once its
handlers have finished, whatever the error was. For a listener closed on
purpose that is the wanted shutdown. For any other failure of `accept` it means
the caller hears of a server that takes no more connections only when the last
open one has ended. `net_async.serveIn` is the same loop over a `Scope` the
caller holds: it answers as soon as `accept` fails, and the handlers, which are
that scope's tasks, are the caller's to wait for or to cancel. Cancelling the
handlers inside `serve` on every error but a closed listener was the
alternative, and was not taken (2026-12-30): the library would decide which
failures of a listener cut every open connection.

**Retired in favour of `timeout`** (2026-12-30): the nine limited forms whose
unlimited twins existed. They were `connectWithin`, `connectUntil`,
`recvWithin`, `recvUntil`, `sendAllWithin` and `sendAllUntil` of `net_async`,
`awaitUntil` of `async.task`, and `sendUntil` and `recvUntil` of
`async.channel`, with the result types `AwaitResult`, `SendResult` and
`RecvResult`. `timeout d op` answers `None` where a limited form answered an
error of kind `TimedOut`, and `until wait op` stands where a `CancelToken` was
passed. A cut `recv`, `accept`, channel `recv` or `join` has taken nothing; a
cut channel `send` leaves nothing behind; a cut `connect` has closed its
socket; a cut `sendAll` may have sent part of its bytes. On a loopback echo of
200,000 round trips, `timeout` around `recv` and `sendAll` costs the CPU the
limited forms did (4.5 to 5.4 CPU-seconds against 4.4 to 5.7; 3.0 to 3.7
unlimited).

One answer differs, and C7 is its rule. A limited form tried once more before
it gave up, so bytes that had arrived were answered though the limit had
passed: a `recvWithin` of 50 ms answered two bytes that came while another
task held the thread for 120 ms. `timeout (millis 50) (recv …)` answers `None`
there, and the bytes stay in the socket. Two ways to let the operation win
that tie were built and reviewed, and each lost what the tie rule keeps:

- The watcher cancelled a step after its wake, so every task found ready with
  the trigger took its step. A `recv` in a task under `race` or `concurrent`
  inside the limit took its bytes, and its parent was cut before the value
  reached it.
- The watcher made the look of the region's own task before it cancelled, and
  that task went on with what the look gave. The body of a `scope` with a
  running task took its bytes and was then ended by the scope, whose task the
  limit had cut; `serve` under a limit accepted a connection and closed it;
  and of two regions with one trigger, the look of the second saw what the
  finalizers of the first had done.

In both, a value passed through a wait that the same limit cut. The try
therefore belongs to a task the limit has not cancelled, which is the caller:
after `None` it begins the operation again under a limit of no time. The PDS
does that for its receives (`recvWithin` of `pds/shell/limit.mdk`). `join`
makes its first look before it waits, as the socket and channel operations
do, so a task that has finished is answered under a limit already reached.
That look is an `attempt`, so a `join` that has to wait parks two steps later
than it did; no other operation's steps changed. `await` got the look in a
change of its own: it reads the task in the step that asks, so an `await` of
a task that has finished takes no turn of the scheduler, and one that has to
wait takes the steps it took. `process_async` and `stdio_async` keep their `Deadline` and
`CancelToken` parameters: they have no unlimited forms, and four of their
answers carry what a cancelled task cannot give, the bytes written, the
output collected so far and the launch's cleanup ticket. Whether those go too
is undecided.

**The process and stdio operations follow** (2026-12-31): `process_async` and
`stdio_async` took a `Deadline` and a `CancelToken` in every operation and had
no form without them. They now have only the forms without: `start`, `read`,
`write`, `writeAll`, `drain` and `wait` of `process_async`, and `read`, `write`
and `writeAll` of `stdio_async`, bounded by `timeout` and `until` like every
other operation, under row C7. The result types `ReadResult`, `WriteResult`,
`WaitResult`, `StartResult` and `LaunchStop` went with the limited forms; a
read of no bytes is the end of a stream, as it is for a socket.
`terminateUntil` stays: it is shielded, and its deadline is what it does, not
a limit on it.

Three answers of the limited forms carried what a cut task cannot give, and
each has another home:

- **The count of a write that stopped part way.** `write` sends one piece and
  answers how much, and a `write` that is cut has written nothing, so a loop
  over it that adds each answer to a `Ref` in the step after the write always
  knows its count, also when the loop is cut. `writeAll` is that loop without
  the count, and says so.
- **The bytes a drain had read.** A cut `drain` loses them. The limit belongs
  on the `wait`: when it passes, the child is stopped, its streams end, and
  the drains answer everything. A caller that cannot stop the child loops over
  `read`, which consumes nothing when cut.
- **The ticket of a launch that was stopped.** A cut `start` aborts its launch
  in a finalizer that runs until the launch has settled, so there is no
  ticket to hand back. A failing abort is asked again for about five seconds
  and then given up without a report; a child may then remain, and its
  launch keeps its place in the runtime's queue.

What the rule does not cover is the same as for sockets, and costs more here.
A `start` that has answered has handed its process over; a `race` that drops
the answer of a loser, or a limit that cuts a scope whose task had the
answer, leaves the child running with no owner (a review measured 305 of
341 such races, and 455 of 800 scopes cut within 2.5 ms of the launch). The
limited forms had the same hole one level out, a `startUntil` in a task of a
scope that was cut. The answer is `bracket (start …) stop use`: no task runs
between the end of an acquire and the start of its use, so a start that
answered is always released.

**Still to come**: a `select` over waits that says which fired. What a
blocking call on another thread does when its task is cancelled belongs to the
design of that thread pool.

## 1. The gap this closes

v1 (`stdlib/async.mdk`) delivered the type, the laws, the `do` DX, `concurrent`, and
`main : Async _` dispatch — and deliberately deferred "the swap" (v1 §5). Today every
I/O extern **blocks**, so `concurrent [fetchA, fetchB]` interleaves *semantically* but
gains zero wall-clock overlap, and a server can't service two connections at once. The
runtime designed here makes yield points *real*: a task parks on an fd or a deadline,
someone else runs meanwhile, one OS thread throughout.

The entire v1 contract is preserved by construction — that was the point of committing
to the cooperative *contract* while shipping the degenerate scheduler (v1 D3). The swap
changes wall-clock, never observable behavior (G1).

Facts of the ground the design leans on: Boehm already runs `GC_THREADS` with the
program on a `GC_pthread_create`'d worker thread; a complete *blocking* BSD-socket
extern family already exists (`netTcpConnect`/`netSend`/`netRecv`/`netTcpAccept`/…),
plus `sleepMs`/`monotonicSec`; and nothing outside `stdlib/async.mdk` matches on the
`Async` constructors yet, so the ADT is still cheap to extend — which stops being true
at 0.1.0.

---

## 2. What we're building (one paragraph)

A **single-threaded readiness reactor**: the scheduler (pure Medaka) keeps a run queue,
a timer heap, and an fd park table. It runs runnable tasks round-robin; when every task
is parked or done, it makes **one** `ioWatch` call, over a set of waits the runtime keeps, with the earliest
timer deadline as the timeout; readied and expired tasks rejoin the queue. C contributes
exactly the syscalls Medaka cannot make: `poll(2)`, `O_NONBLOCK`, and would-block-aware
accept/recv/send variants. No second thread, no locks, no C-side state.

---

## 3. Guarantees

The contract the runtime must satisfy, numbered so gates and reviews can cite them:

- **G1 — Contract preservation.** Any v1 program behaves identically: interleaving only
  at `Suspend`/`Await` boundaries; all Medaka code executes on exactly one OS thread, so
  `Ref`s stay race-free with no locks; the swap changes wall-clock, never the observable
  order of a compute-only program. **Existing goldens must not move.**
- **G2 — Determinism where promised.** Compute-only scheduling is deterministic
  round-robin, v1-identical. I/O *completion order* is explicitly outside the contract —
  no gate may golden it. `concurrent` collects results **in input order** regardless of
  completion order (that part *is* contractual and golden-able).
- **G3 — Errors.** Result-canonical; no rejected-promise channel; `panic` in any task
  aborts the whole process (v1 D4, unchanged).
- **G4 — Structured concurrency.** `concurrent` returns only when every child is
  resolved; no task outlives its scope; the runtime itself owns no fds and orphans none
  (fds are user values; the runtime only ever *waits* on them).
- **G5 — GC safety.** All runtime state (queues, park table, timer heap, buffers) is
  ordinary GC-visible Medaka data. Any future helper thread is created via
  `GC_pthread_create`. No Boehm-invisible ownership, ever.
- **G6 — No busy-wait.** When nothing is runnable, the loop blocks in `poll` with the
  exact next-deadline timeout (or infinite if no timers). An idle async program consumes
  ~0 CPU.
- **G7 — Fairness.** A runnable task runs within one round; readied-I/O tasks rejoin the
  same round-robin queue as compute tasks — no priority lane, no starvation in either
  direction.
- **G8 — Stack safety.** The scheduler loop is tail-recursive; compiled `-O2` TCOs it
  (already validated for v1's `runAsync`). The `medaka run` interpreter's ~100–500k depth
  cap is inherited and unchanged.
- **G9 — Engine honesty.** Every new extern lands as the full multi-surface change or
  gets an explicit capability-matrix ledger row. "Async I/O is native-first" is *stated*
  (docs + ledger), never discovered.

---

## 4. Architecture

### 4.1 The type — one new arm

```
export data Async e a
  = Done a
  | Suspend (Unit -> <e> Async e a)          -- v1: a yield point
  | Await Wait (Unit -> <e> Async e a)       -- v2: a PARKED yield point

data Wait
  = WaitRead Int      -- park until fd readable
  | WaitWrite Int     -- park until fd writable
  | WaitUntil Float   -- park until monotonic deadline (seconds)
```

`Await` is the entire scheduler seam: it lets a task state *what* it is waiting on
without being run. The continuation takes `Unit` (not readiness data) because readiness
is level-triggered — the wake action is simply "retry the syscall", which makes spurious
wakeups harmless by construction. `WaitRead`/`WaitWrite` land in A1 with no producers
until A3 — one ADT change, staged producers. Doing this now is free (zero external
matchers); after 0.1.0 it is a breaking change to a public type.

`map`/`andThen` treat `Await` exactly as `Suspend` with the reason threaded through
(`andThen (Await w t) k = Await w (u => andThen (t u) k)`) — the monad laws are
untouched.

### 4.2 The C surface (all of it)

New externs — decl in `stdlib/runtime.mdk`, impl in `runtime/medaka_rt.c`, wiring in
`compiler/backend/llvm_emit.mdk`; interpreter arms deliberately skipped per R5:

```
extern ioPoll         : List (Int, Int) -> Int -> <Net _> Result String (List (Int, Int))
  -- (fd, interest) pairs, timeout-ms (-1 = infinite) -> readied (fd, revents). poll(2).
extern netSetNonblock : Int -> Bool -> <Net _> Result String Unit    -- fcntl O_NONBLOCK
extern netTryAccept   : Int -> <Net _> Result String (Option Int)
extern netTryRecv     : Int -> Int -> <Net _> Result String (Option (Array Int))
extern netTrySend     : Int -> Array Int -> <Net _> Result String (Option Int)
```

Conventions: `None` = would-block (`EAGAIN`/`EWOULDBLOCK`, and `EINPROGRESS` where
relevant); `Some` = the same payload the blocking sibling returns (so `netTryRecv`'s
`Some []` = EOF, matching `netRecv`); `Err` = real errno text. Encoding would-block as
`Result String (Option a)` needs **no new ADT and no new C-side constructor knowledge**
— the shims already build `Result`/`Option`. All returned buffers are GC-allocated as
today (G5). Timers need **zero C**: the scheduler computes deadlines with the existing
`monotonicSec` and passes the earliest as `ioPoll`'s timeout (or `sleepMs` when only
timers are parked — the A1 stage runs with no new externs at all).

`netTcpConnect` stays blocking in v2: it performs `getaddrinfo` internally, which blocks
anyway under R4's DNS cut. Async connect (the nonblocking-connect →
poll-writable → `SO_ERROR` dance) arrives together with the blocking-op pool (§6.3).

### 4.3 The scheduler (pure Medaka, `stdlib/async.mdk`)

State: a run queue (tasks that can step now), a timer heap (parked `WaitUntil`, ordered
by deadline — a sorted list is fine at v2 task counts; don't drag `import map` into
every async user program), and a park table (fd → parked task, with interest).

```
loop:
  while runQueue nonempty:
    pop task, force one step
      Done v      -> record result
      Suspend t   -> requeue at tail            (round-robin — G7)
      Await w t   -> park in table/heap by w
  if everything Done -> collect in input order (G2), return
  timeout := earliest timer deadline - now      (infinite if none — G6)
  readied := ioWatch set (changed waits) timeout   (or sleepMs when nothing waits on an fd)
  move readied + expired tasks back to runQueue
  goto loop
```

`concurrent` becomes "enqueue N children into this loop"; its public contract (input-
order collection, return-when-all-done) is unchanged. The v1 doctests must pass
byte-identically (G1) — for compute-only programs this loop *is* v1 round-robin.

### 4.4 The driver (R6, amended #3320)

```
runAsync     : Async e a    -> <e> a            -- the scheduler loop above
runAsyncMain : Async e Unit -> <e> Unit         -- what `main : Async _` dispatch applies
```

One driver, performing the program's own row and nothing wider. It gets there by owning
no capability of its own: a `Wait` carries one.

```
Wait e = WaitRead  Int   (Poller e)   -- built by waitRead / waitWrite, already <Net _>
       | WaitWrite Int   (Poller e)
       | WaitUntil Float (Timer  e)   -- built by sleep / waitAt, already <Clock>
       | WaitEvent Event              -- a spawned task's completion: no capability
       | WaitFlags (List (Ref Bool))  -- the caller's own flags, read every round
```

`Timer e` is a pair of closures (read "now", sleep for N ms) and so is `Poller e`
(`ioWatch`, `ioWatchEnd`), each built at a site that already performs the row it closes over. The
scheduler reads "now" from the nearest parked deadline's own `Timer`, and polls through a
parked descriptor wait's own `Poller` — so a park table holding nothing but task flags,
or nothing at all, costs no clock read and no poll. That is what makes the row honest
rather than merely narrow: `Wait` is invariant in `e`, so a wait built under one row
cannot be forced by a driver call typed in a narrower one.

Consequences: `runAsync (sleep 5)` now works instead of panicking, so the `Await` panic
that named the retired IO driver is gone; the deadlock panic stays. The WasmGC target runs the same
driver as native, because the scheduler itself references no clock and no poll extern —
only `sleep`/`waitAt`/`waitRead`/`waitWrite` do, and a program that calls none of
them links none of them. ⚠️ The rule from v1 stands: validate a row claim on the binary,
not on paper (`medaka check --types` on a driver call is the probe).

### 4.5 The user surface (A1 + A3)

```
sleep         : Int -> Async e Unit                              -- ms; <Clock> in e
awaitReadable : Int -> Async e Unit                              -- <Net _> in e
awaitWritable : Int -> Async e Unit
asyncAccept   : Int -> Async e (Result String Int)
asyncRecv     : Int -> Int -> Async e (Result String (Array Int))
asyncSend     : Int -> Array Int -> Async e (Result String Int)  -- full-buffer loop
```

Each net wrapper: `netSetNonblock`, try the syscall; `None` → `Await (WaitRead/WaitWrite
fd)` → retry on wake. Existing blocking externs are untouched — `liftIO readFile` still
works; it just doesn't overlap, and the docs say so (R4/G9).

---

## 5. What v2 must NOT preclude (and where each seam is)

1. **Cancellation** (§6.1 of nothing — *the* deferred question). The `Await` arm already
   makes a parked task a first-class value the scheduler holds; cancel = drop it from
   table/heap and never resume. What blocks shipping that is *semantics*, not mechanism:
   a dropped task's open fds and half-done effects need a finalizer/`bracket` story,
   which Medaka does not have and which deserves its own design doc. Nothing in v2 makes
   that harder; the park table is exactly the registry a canceller needs.
2. **`race`/`timeout`** — trivially expressible once cancellation exists (`race` =
   park both, first `Done` cancels the other). Deliberately absent until then (R4).
3. **`spawn`/`Task` handles** — v1 D8's deferral stands; the run queue is the substrate.
4. **kqueue** — `ioWatch` keeps sockets in an epoll set on Linux and gives them to
   `poll(2)` elsewhere; a kqueue arm goes behind the same extern.
5. **Blocking-op pool** (DNS, file I/O, async connect) — libuv's own answer: a small
   `GC_pthread_create`'d pool running *C shims only*, completing back to the loop via a
   self-pipe/eventfd the reactor already knows how to wait on. G5 is preserved because
   pool threads are GC-registered and results are GC-allocated before handoff.
6. **WasmGC / playground async** — the scheduler is pure Medaka, so A1 (`sleep`, compute
   concurrency) already runs wherever `sleepMs`/`monotonicSec` do. Real browser async
   (fetch) is a separate design that maps `Await` pumping onto the JS event loop
   (microtask per step) instead of `ioPoll` — same shape (R2), different reactor; net
   externs stay PERMANENT-gapped on wasm regardless.

---

## 6. Staging (tracking #500)

| Stage | Issue | Content | New C | Engines | Key gate |
|---|---|---|---|---|---|
| A1 ✅ DONE 2026-09-02 | #496 | `Await`/`Spawn` arms + `Wait`; run queue + park table; `sleep`; `spawn`/`spawnTask`/`await`; `concurrent` over spawn; the scheduler; `main : Async` dispatch on all three engines (#2506) | none | eval + native; at A1 wasm ran a sequential driver, so compute-only programs worked there and `sleep` did not (no clock host-imports, `WASM-GAP`) | v1 doctests byte-identical; 3×`sleep 100ms` concurrent in 0.15s wall, 0.00s CPU; `test/engine_fixtures/async_main_dispatch.mdk` |
| A2 ✅ DONE 2026-09-02 | #497 | `ioPoll` (parallel fd/interest arrays, readiness word per fd) + `netSetNonblock` + `netTry{Accept,Recv,Send}` | ~110 lines (`runtime/medaka_rt.c`) | native (+ ledger rows) | capability matrix green; would-block, poll-timeout, readiness-bit and EOF paths exercised by a native probe |
| A3 ✅ DONE 2026-09-02 | #498 | fd parking (`ioPoll` from `wakeParked`); `awaitAny`/`deadlineAfter`/`expired` in `async.mdk`; `stdlib/net_async.mdk` (`accept`/`recv`/`send`/`sendAll`/`recvWithin`/`sendAllWithin`/`sendString`/`close`/`closeListener`/`serve`) | none | native | `test/async_fixtures/echo_overlap.mdk`: a slow client does not stall a fast one, a deadline fires, closing the listener ends `serve` — 0.40 s wall, 0.00 s CPU |
| A4 ✅ DONE 2026-09-02 | #499 | `test/diff_async.sh` build-and-run gate over `test/async_fixtures/` (self-timed overlap fixture, order-of-magnitude margin); v1 determinism = the byte-identical v1 doctests + `engine_fixtures/async_main_dispatch.mdk`; doc sweep; this doc → IMPLEMENTED | none | — | CI green across the board |

A1 ∥ A2 (independent); A3 needs both; A4 sweeps. A1 and A2 each touch compiler source
(driver dispatch; `llvm_emit.mdk`) → fixpoint-gated, goldens blessed in the same commit,
`benchmark-emitter` skill before measuring anything, seed re-mint deferred unless forced.
