# META
source_lines=717
stages=DESUGAR,MARK
# SOURCE
{- | Cooperative concurrency: tasks that take turns on one thread.

   An `Async e a` describes work that produces an `a`. Nothing in it runs
   until `run` drives it, and the row `e` records the effects it
   performs when it does. Build one in a `defer` block, which sequences
   `Async` steps the way a `do` block sequences `Option` or `Result` steps.
   `deferPure` makes the step that produces a value and does nothing else:
   it ends a `defer` block where `pure` ends a `do` block.

   Another task may run between any two steps of a `defer` block, not only
   where a task yields or parks, and never inside a step. To read a `Ref` and
   write it back with no other task in between, do both in one step. A
   `let` line above the block's first step runs when the task is built, not
   when it is driven: read a `Ref` inside a `liftIO` step instead.

   `sleep` parks a task for a duration, `spawn` and `spawnTask` start a
   child task, `await` waits for a spawned task's value, and `concurrent`
   runs a list of tasks and collects their results in input order.
   `concurrentAtMost` does the same with a limit on how many of the tasks
   run at once. A `Semaphore` made with `newSemaphore` limits the same way
   for tasks that wait for each other: each takes a permit with
   `withPermit` only around its own work.

   `run` returns once the program and every task it spawned have
   finished, and performs the program's own row `e` and nothing wider. A
   program with a `main : Async e Unit` is run through `runMain`
   automatically. The `net_async`, `process_async` and `stdio_async`
   modules do input and output on top of this one, and `async.deadline`,
   `async.cancel_token` and `async.channel` hold time limits, cancellation
   and channels between tasks. -}

-- async.mdk — Medaka's cooperative-concurrency layer: the `Async` type, its
-- deferred instances, and the scheduler that drives them.
--
-- ASYNC-DESIGN.md (archive/design) locked the type and the contract:
-- `Async e a` is a value-level description of deferred work; tasks interleave
-- only at yield boundaries, on one OS thread, with no observable parallelism.
-- Errors ride `Result` inside `Async`; there is no rejected-promise channel and
-- `panic` still aborts the process.  docs/design/ASYNC-RUNTIME-DESIGN.md adds
-- the runtime behind that contract: a single-threaded scheduler with a run
-- queue and a park table, driven by `run`.
--
-- EFFECT POLYMORPHISM.  `Async` is parametric in an effect ROW `e` as well as
-- its value `a`: every stored continuation performs `<e>`, so the type carries
-- exactly the capabilities the deferred work needs, and the one driver performs
-- exactly that row — `run : Async e a -> <e> a`.  The scheduler calls no
-- clock and no poll extern of its own: a `Wait` carries the capability the code
-- that built it already performs, and the scheduler calls that.  A program that
-- never sleeps and never waits on a descriptor therefore drives at its own row,
-- down to `<>`.
--
-- Every scheduler queue is ordinary GC-visible Medaka data held in `Ref`s local
-- to one `run` call; the runtime owns no descriptors and no C-side state.

import array.{fromList}
import deque as D
import list.{partition, replicate, reverse, splitAt}
import time.duration.{Duration, hours, millis, toMillis}
import time.instant.{Instant}

-- Reading "now" and sleeping for a number of milliseconds, both performed in
-- the row of the code that built the deadline.
data Timer (e : Effect) = Timer (Unit -> <e> Instant) (Int -> <e> Unit)

-- Waiting for readiness over a set of descriptors, performed in the row of the
-- code that built the descriptor wait.
data Poller (e : Effect) =
  Poller (Array Int -> Array Int -> Int -> <e> Result String (Array Int))

-- A descriptor or deadline wait carries the capability its builder already
-- performs.  That is what keeps the driver's row down to the program's own:
-- the clock read, the sleep and the poll all happen through a parked wait,
-- never through an extern the scheduler names itself.

{- | Something a parked task waits for: a descriptor becoming readable or
   writable, a moment passing, or a flag being set.

   Build one with `waitRead`, `waitWrite`, `waitAt`, `waitFlag` or
   `waitAnyFlag`, and park on a list of them with `awaitAny`. The row `e`
   holds the effects the wait itself needs, which is `Clock` for a
   descriptor or a moment and nothing for a flag. -}
export data Wait (e : Effect) =
  | WaitRead Int (Poller e)
  | WaitWrite Int (Poller e)
  | WaitUntil Instant (Timer e)
  | WaitFlags (List (Ref Bool))

{- | A task: work that produces an `a` and performs `<e>` when it is run.

   A value of this type does nothing by being built. `run` runs it, and
   a `defer` block or `deferThen` sequences one after another. -}
export data Async (e : Effect) a =
  | Done a
  | Suspend (Unit -> <e> Async e a)
  | Await (List (Wait e)) (Unit -> <e> Async e a)
  | Spawn (Async e Unit) (Unit -> <e> Async e a)

-- | A handle to a task started with `spawnTask`. `await` reads its value.
export data Task a = Task (Ref Bool) (Ref (Option a))

-- The interface instances are the DEFERRED family (core.mdk `Deferred*`):
-- the instance head is the bare constructor `Async : Effect -> Type -> Type`,
-- and the effect of a callback rides the INDEX, not the method's arrow.  Every
-- arm STORES its callback under a thunk — an eager `Done (f a)` would perform
-- the callback's row at construction, from a call typed pure, and is rejected
-- (`T-EFFECT-INDEX-EAGER`).  Cost accepted with that ruling: a map/bind on an
-- already-`Done` value allocates one `Suspend` and pays one extra step.
export impl DeferredMappable Async where
  deferMap f (Done a) = Suspend (u => Done (f a))
  deferMap f (Suspend t) = Suspend (u => deferMap f (t u))
  deferMap f (Await ws t) = Await ws (u => deferMap f (t u))
  deferMap f (Spawn c t) = Spawn c (u => deferMap f (t u))

export impl DeferredApplicative Async where
  deferPure a = Done a
  deferAp mf ma = deferThen mf (f => deferMap f ma)

export impl DeferredThenable Async where
  deferThen (Done a) k = Suspend (u => k a)
  deferThen (Suspend t) k = Suspend (u => deferThen (t u) k)
  deferThen (Await ws t) k = Await ws (u => deferThen (t u) k)
  deferThen (Spawn c t) k = Spawn c (u => deferThen (t u) k)

{- | A task that calls `act` and finishes with its result.

   The call happens when the task runs, not when `liftIO` is applied, and
   the task takes its row from `act`: `liftIO (u => putStrLn "hi")` is an
   `Async <Stdout> Unit`, and a pure `act` gives an `Async <> a`. -}
export
liftIO : (Unit -> <e> a) -> Async e a
liftIO act = Suspend (u => Done (act u))

{- | Lets the other runnable tasks take a turn, then continues.

   With no other task to run, it does nothing. -}
export
yield : Async e Unit
yield = Suspend (_ => Done ())

{- | Parks the task for `d`, letting other tasks run meanwhile.

   It reads the clock, so the task's row includes `Clock`. -}
export
sleep : Duration -> Async <Clock | e> Unit
sleep d = Suspend (u => sleepFrom (Instant.now ()) d)

sleepFrom : Instant -> Duration -> Async <Clock | e> Unit
sleepFrom now d = Await [waitAt (Instant.shift d now)] (u => Done ())

{- | Starts `child` as a task of its own and continues at once.

   `run` returns only after every spawned task has finished. -}
export
spawn : Async e Unit -> Async e Unit
spawn child = Spawn child (u => Done ())

{- | Starts `act` as a task of its own and returns a handle to its value.

   Pass the handle to `await` to read the value once the task finishes. -}
export
spawnTask : Async e a -> Async e (Task a)
spawnTask act = Suspend (u => spawnWith (Ref False) (Ref None) act)

spawnWith : Ref Bool -> Ref (Option a) -> Async e a -> Async e (Task a)
spawnWith done cell act = Spawn (deferThen act (a => Suspend (u =>
  finish done cell a))) (u =>
  Done (Task done cell))

finish : Ref Bool -> Ref (Option a) -> a -> Async e Unit
finish done cell a =
  cell := Some a
  done := True
  Done ()

{- | Parks the task until any one of `waits` is satisfied.

   It does not say which one, and a task can wake with none of them
   satisfied, so check again after waking and park again when the work
   still cannot proceed. Waiting on a descriptor together with a deadline
   is how an operation gives up after a time limit. -}
export
awaitAny : List (Wait e) -> Async e Unit
awaitAny waits = Await waits (u => Done ())

{- | A wait for the descriptor `fd` to become readable, for `awaitAny`.

   Waiting reads nothing from `fd`. The wait is timed, so its row includes
   `Clock`. -}
export
waitRead : Int -> Wait <Clock | e>
waitRead fd = WaitRead fd systemPoller

{- | A wait for the descriptor `fd` to become writable, for `awaitAny`.

   Waiting writes nothing to `fd`. The wait is timed, so its row includes
   `Clock`. -}
export
waitWrite : Int -> Wait <Clock | e>
waitWrite fd = WaitWrite fd systemPoller

systemPoller : Poller <Clock | e>
systemPoller = Poller (fds interests timeout => ioPoll fds interests timeout)

{- | A wait for `flag` to become `True`, for `awaitAny`.

   Another task sets the flag by writing to it. The wait performs no effect
   of its own, so it fits any row. -}
export
waitFlag : Ref Bool -> Wait e
waitFlag flag = WaitFlags [flag]

{- | A wait for any one of `flags` to become `True`, for `awaitAny`.

   With no flags the wait is never satisfied. -}
export
waitAnyFlag : List (Ref Bool) -> Wait e
waitAnyFlag flags = WaitFlags flags

{- | A wait for the clock to reach `instant`, for `awaitAny`.

   It reads the clock, so its row includes `Clock`. A moment that has
   already passed is satisfied at once. -}
export
waitAt : Instant -> Wait <Clock | e>
waitAt instant =
  WaitUntil instant (Timer (u => Instant.now ()) (ms => sleepMs ms))

{- | The value of a spawned task, parking until the task has finished.

   Awaiting a task that has already finished continues at once. -}
export
await : Task a -> Async e a
await t = Await [waitFlag (taskDone t)] (u => awaitResume t)

taskDone : Task a -> Ref Bool
taskDone (Task done _) = done

{- | A wait for a spawned task to finish, for `awaitAny`.

   Use it to wait for a task together with something else, and read the
   value afterwards with `finished`. -}
export
waitTask : Task a -> Wait e
waitTask t = waitFlag (taskDone t)

{- | The value of a spawned task that has finished, or `None` while it is
   still running. It does not park. -}
export
finished : Task a -> Option a
finished (Task _ cell) = !cell

awaitResume : Task a -> Async e a
awaitResume (Task done cell) = match !cell
  Some a => Done a
  None => await (Task done cell)

{- | Runs every task in the list and collects their values in input order.

   The tasks take turns with each other, and the result arrives once all of
   them have finished. -}
export
concurrent : List (Async e a) -> Async e (List a)
concurrent asyncs = deferThen (spawnAll [] asyncs) (ts => awaitAll [] ts)

-- Both loops carry an accumulator and recurse in tail position, so a list of
-- N tasks costs N steps — a `deferMap` around each recursive call would nest N
-- deep and cost N steps per step.
spawnAll : List (Task a) -> List (Async e a) -> Async e (List (Task a))
spawnAll acc [] = Done (reverse acc)
spawnAll acc (a :: rest) =
  deferThen (spawnTask a) (t => spawnAll (t :: acc) rest)

awaitAll : List a -> List (Task a) -> Async e (List a)
awaitAll acc [] = Done (reverse acc)
awaitAll acc (t :: rest) = deferThen (await t) (a => awaitAll (a :: acc) rest)

{- | Runs the tasks in the list with at most `limit` of them running at
   once, and collects their values in input order.

   Tasks start in input order. The first `limit` start together, and each
   later task starts as soon as one that is running finishes. The result
   arrives once every task has finished, in the order of the list and not of
   finishing. A `limit` below 1 is taken as 1, so the tasks run one after
   another, and a `limit` at or above the length of the list runs them all
   together, as `concurrent` does. The empty list gives `[]` without
   starting anything.

   A task here holds its place from its start until it finishes, so tasks
   that wait for one another need a `Semaphore` instead. -}
export
concurrentAtMost : Int -> List (Async e a) -> Async e (List a)
concurrentAtMost _ [] = Done []
concurrentAtMost limit asyncs = Suspend (u => startPool limit asyncs)

-- The queue, the result cells and the workers are made when the program runs,
-- not when `concurrentAtMost` is applied, so one value run twice gets two
-- pools.  Each task has a result cell of its own, so reading the results back
-- in order needs no lookup.
startPool : Int -> List (Async e a) -> Async e (List a)
startPool limit asyncs =
  let (cells, jobs) = allotCells [] [] asyncs
  let queue = Ref jobs
  let workers = replicate (min (max 1 limit) (length asyncs)) (workerLoop queue)
  deferThen (concurrent workers) (_ => Done (readCells [] cells))

allotCells : List (Ref (Option a)) ->
  List (Async e a, Ref (Option a)) ->
  List (Async e a) ->
  (List (Ref (Option a)), List (Async e a, Ref (Option a)))
allotCells cells jobs [] = (reverse cells, reverse jobs)
allotCells cells jobs (t :: rest) =
  let cell = Ref None
  allotCells (cell :: cells) ((t, cell) :: jobs) rest

readCells : List a -> List (Ref (Option a)) -> List a
readCells acc [] = reverse acc
readCells acc (c :: rest) =
  readCells
    (optionOrPanic "async: a pooled task finished without a value" !c :: acc)
    rest

-- A worker takes the next job, runs it, stores its value and takes another,
-- until the queue is empty.  Each step returns to the scheduler, so a long
-- queue is a long loop and not a deep stack.
workerLoop : Ref (List (Async e a, Ref (Option a))) -> Async e Unit
workerLoop queue = Suspend (u => workerStep queue)

workerStep : Ref (List (Async e a, Ref (Option a))) -> Async e Unit
workerStep queue = match !queue
  [] => Done ()
  (task, cell) :: rest =>
    queue := rest
    deferThen task (a => Suspend (u => storeAndContinue queue cell a))

storeAndContinue : Ref (List (Async e a, Ref (Option a))) ->
  Ref (Option a) ->
  a ->
  Async e Unit
storeAndContinue queue cell a =
  cell := Some a
  workerLoop queue

{- | A count of permits that tasks take with `withPermit`.

   Build one with `newSemaphore`. The type is abstract: a semaphore is only
   made, shared among tasks, and passed to `withPermit`. -}
export data Semaphore = Semaphore (Ref Int) (Ref (D.Deque (Ref Bool)))

{- | A semaphore with `n` permits, made when the program runs.

   An `n` below 1 is taken as 1. One `Async` value run twice makes a new
   semaphore each time, so two runs do not share permits.

   > run (deferThen (newSemaphore 2) (sem => withPermit sem (deferPure "in")))
   "in" -}
export
newSemaphore : Int -> Async e Semaphore
newSemaphore n = Suspend (u => Done (freshSemaphore (max 1 n)))

freshSemaphore : Int -> Semaphore
freshSemaphore n = Semaphore (Ref n) (Ref (D.fromList []))

{- | Runs `task` once a permit of `sem` is free, and answers its value.

   The task waits until it holds a permit, so at most as many tasks as the
   semaphore has permits are inside `withPermit` at once. The permit goes
   back when `task` finishes. Tasks that wait are served in the order they
   began to wait, and a permit given back while tasks wait goes to the first
   of them, so a task arriving at that moment does not overtake it.

   A task that is waiting for another task cannot hold a permit while it
   waits: take the permit only around the work, after the awaits. Using
   `withPermit` on a semaphore of one permit inside a `withPermit` on the
   same semaphore never finishes.

   > run (deferThen (newSemaphore 2) (sem => concurrent (map (k => withPermit sem (deferPure (k * k))) [1, 2, 3, 4])))
   [1, 4, 9, 16]

   Counting the tasks inside in a `Ref` shows the limit holding; five tasks
   share two permits and never more than two are inside at once:

   > let inside = Ref 0 in let peak = Ref 0 in let enter = liftIO (u => let _ = (inside := !inside + 1) in peak := max !peak !inside) in let leave = liftIO (u => inside := !inside - 1) in let job = (k => deferThen enter (_ => deferThen yield (_ => leave))) in run (deferThen (newSemaphore 2) (sem => deferThen (concurrent (map (k => withPermit sem (job k)) [1..=5])) (_ => liftIO (u => !peak))))
   2 -}
export
withPermit : Semaphore -> Async e a -> Async e a
withPermit sem task = deferThen (acquirePermit
  sem) (_ => deferThen task (a => Suspend (u => releasePermit sem a)))

acquirePermit : Semaphore -> Async e Unit
acquirePermit sem = Suspend (u => takePermit sem)

-- With a permit free the task takes it and goes on.  Otherwise it queues a
-- flag of its own and parks on it; `releasePermit` sets the flag of the first
-- queued task and does not bump the count, so the permit passes to that task
-- and a newcomer finds the count still at zero.
takePermit : Semaphore -> Async e Unit
takePermit (Semaphore free waiting) =
  if !free > 0 then
    free := !free - 1
    Done ()
  else
    let flag = Ref False
    waiting := D.pushBack flag !waiting
    awaitFlag flag

awaitFlag : Ref Bool -> Async e Unit
awaitFlag flag =
  Await [waitFlag flag] (u => if !flag then Done () else awaitFlag flag)

releasePermit : Semaphore -> a -> Async e a
releasePermit (Semaphore free waiting) a = match D.popFront !waiting
  None =>
    free := !free + 1
    Done a
  Some (flag, rest) =>
    waiting := rest
    flag := True
    Done a

{- | Runs a task and every task it spawns, and returns its value. It
   performs exactly the row `e`.

   Runnable tasks take turns in a fixed order, so the same program
   interleaves the same way on every run. A parked task gets its turn once
   its deadline has passed, its descriptor is ready, or the task it awaits
   has finished, and a task that never parks cannot keep the others from
   running. When every task is parked, the program sleeps until the
   earliest deadline or the next descriptor event.

   Panics when the tasks that remain can never be woken. -}
export
run : Async e a -> <e> a
run prog =
  let cell = Ref None
  let front = Ref [deferThen prog (a => Suspend (u => storeResult cell a))]
  let back = Ref []
  let parked = Ref []
  schedule front back parked 1
  optionOrPanic "async: the program finished without producing a value" !cell

{- | `run` for a program whose value is `Unit`.

   A `main : Async e Unit` is run through this automatically, under
   `medaka run` and in a built program alike. -}
export
runMain : Async e Unit -> <e> Unit
runMain prog = run prog

storeResult : Ref (Option a) -> a -> Async e Unit
storeResult cell a =
  cell := Some a
  Done ()

-- The run queue is two lists: tasks are popped from `front` and pushed onto
-- `back` (newest first); when `front` runs dry, `back` is reversed into it.
popTask : Ref (List (Async e Unit)) ->
  Ref (List (Async e Unit)) ->
  Option (Async e Unit)
popTask front back = match !front
  t :: rest =>
    front := rest
    Some t
  [] => match reverse !back
    [] => None
    t :: rest =>
      front := rest
      back := []
      Some t

pushBack : Ref (List (Async e Unit)) -> Async e Unit -> Unit
pushBack back t = back := t :: !back

queueLength : Ref (List (Async e Unit)) -> Ref (List (Async e Unit)) -> Int
queueLength front back = length !front + length !back

-- One scheduler step, with `budget` tasks left in the current round.  A round
-- is one pass over the queue as it stood when the round began; at the end of
-- each round every parked task gets a non-blocking chance to wake, which is
-- what keeps a task that never parks from starving the rest.
schedule : Ref (List (Async e Unit)) ->
  Ref (List (Async e Unit)) ->
  Ref (List (List (Wait e), Unit -> <e> Async e Unit)) ->
  Int ->
  <e> Unit
schedule front back parked budget0 = go budget0
  where
    go budget =
      if budget <= 0 then
        wakeParked back parked False
        go (max 1 (queueLength front back))
      else match popTask front back
        Some t =>
          dispatch back parked (stepTask t)
          go (budget - 1)
        None => match !parked
          [] => ()
          _ =>
            wakeParked back parked True
            go (max 1 (queueLength front back))

stepTask : Async e Unit -> <e> Async e Unit
stepTask (Suspend k) = k ()
stepTask other = other

dispatch : Ref (List (Async e Unit)) ->
  Ref (List (List (Wait e), Unit -> <e> Async e Unit)) ->
  Async e Unit ->
  Unit
dispatch _ _ (Done _) = ()
dispatch back _ (Suspend k) = pushBack back (Suspend k)
dispatch _ parked (Await ws k) = parked := (ws, k) :: !parked
dispatch back _ (Spawn child k) =
  pushBack back child
  pushBack back (Suspend k)

-- Move every parked task whose wait is satisfied back to the queue, oldest
-- first.  When `block` is set nothing is runnable: sleep through the earliest
-- deadline or wait in the poller, and report a deadlock if neither can wake
-- anything.  When it is clear, or a deadline or a flag wakes a task, only a
-- zero-timeout poll is made.  The descriptors are asked about in every case: a
-- program whose timers or flags are ready each round would otherwise never
-- hear from one.
--
-- "Now" is read, and the poller called, only through a wait that is parked
-- right now: a park table holding nothing but task flags — or nothing at all —
-- costs no clock read and no poll, which is why driving a program that never
-- sleeps performs nothing the program does not perform itself.
wakeParked : Ref (List (Async e Unit)) ->
  Ref (List (List (Wait e), Unit -> <e> Async e Unit)) ->
  Bool ->
  <e> Unit
wakeParked back parked block =
  let soonest = earliestDeadline !parked
  let now = readNow soonest
  let idle = block && not (any (p => isReady now p) !parked)
  match fdWaitsOf !parked
    None =>
      let (ready, waiting) = partition (p => isReady now p) !parked
      parked := waiting
      requeue back ready
      if idle then sleepThrough now soonest
    Some (Poller poll, fdWaits) =>
      match (poll
        (fromList (map pollFd fdWaits))
        (fromList (map pollInterest fdWaits))
        (pollTimeout idle now soonest))
        Err e => panic ("async: poll failed: " ++ e)
        Ok readiness =>
          let (woke, still) = splitWoken now [] [] !parked (toList readiness)
          parked := still
          requeue back woke

-- The parked tasks to wake after a poll and those to leave, each in the order of
-- the table.  `readiness` holds a word for each descriptor wait of the table, in
-- order, so every task takes as many words as it has such waits.
splitWoken : Option Instant ->
  List (List (Wait e), Unit -> <e> Async e Unit) ->
  List (List (Wait e), Unit -> <e> Async e Unit) ->
  List (List (Wait e), Unit -> <e> Async e Unit) ->
  List Int ->
  (List (List (Wait e), Unit -> <e> Async e Unit), List (List (Wait e), Unit -> <e> Async e Unit))
splitWoken _ woke still [] _ = (reverse woke, reverse still)
splitWoken now woke still (p :: rest) readiness =
  let (own, others) = splitAt (count isFdWait (fst p)) readiness
  if isReady now p || any (/= 0) own then
    splitWoken now (p :: woke) still rest others
  else
    splitWoken now woke (p :: still) rest others

-- The clock a parked deadline carries is the scheduler's only source of "now".
readNow : Option (Instant, Timer e) -> <e> Option Instant
readNow None = None
readNow (Some (_, Timer now _)) = Some (now ())

-- Nothing is runnable and no descriptor is being watched: sleep through the
-- nearest deadline, or report the deadlock when there is no deadline either.
sleepThrough : Option Instant -> Option (Instant, Timer e) -> <e> Unit
sleepThrough (Some now) (Some (t, Timer _ sleepFor)) =
  sleepFor (millisUntil now t)
sleepThrough _ _ =
  panic
    "async: every remaining task is waiting on a task that can never finish (deadlock)"

-- A zero timeout while something is still runnable; otherwise wait for the
-- nearest deadline, or indefinitely when nothing parked is waiting on time.
pollTimeout : Bool -> Option Instant -> Option (Instant, Timer e) -> Int
pollTimeout False _ _ = 0
pollTimeout True (Some now) (Some (t, _)) = millisUntil now t
pollTimeout True _ _ = -1

-- A wait is cut to a day, and the scheduler looks at the clock again: a deadline
-- can be further off than a count of milliseconds can say.
millisUntil : Instant -> Instant -> Int
millisUntil now t =
  max 0 (toMillis (min (hours 24) (Instant.durationBetween now t)) + 1)

-- `parked` holds newest first; requeue oldest first so waking is FIFO.
requeue : Ref (List (Async e Unit)) ->
  List (List (Wait e), Unit -> <e> Async e Unit) ->
  Unit
requeue back ready = requeueOldestFirst back (reverse ready)

requeueOldestFirst : Ref (List (Async e Unit)) ->
  List (List (Wait e), Unit -> <e> Async e Unit) ->
  Unit
requeueOldestFirst _ [] = ()
requeueOldestFirst back ((_, k) :: rest) =
  pushBack back (Suspend k)
  requeueOldestFirst back rest

isReady : Option Instant -> (List (Wait e), Unit -> <e> Async e Unit) -> Bool
isReady now (ws, _) = any (w => waitReady now w) ws

waitReady : Option Instant -> Wait e -> Bool
waitReady (Some now) (WaitUntil t _) = t <= now
waitReady _ (WaitFlags flags) = any (flag => !flag) flags
waitReady _ _ = False

isFdWait : Wait e -> Bool
isFdWait (WaitRead _ _) = True
isFdWait (WaitWrite _ _) = True
isFdWait _ = False

-- The nearest deadline across the park table, with the clock that very wait
-- carries — so the reader of "now" is a capability the program already has.
earliestDeadline : List (List (Wait e), Unit -> <e> Async e Unit) ->
  Option (Instant, Timer e)
earliestDeadline [] = None
earliestDeadline ((ws, _) :: rest) =
  minDeadline (deadlinesOf ws) (earliestDeadline rest)

deadlinesOf : List (Wait e) -> Option (Instant, Timer e)
deadlinesOf [] = None
deadlinesOf ((WaitUntil t c) :: rest) =
  minDeadline (Some (t, c)) (deadlinesOf rest)
deadlinesOf (_ :: rest) = deadlinesOf rest

minDeadline : Option (Instant, Timer e) ->
  Option (Instant, Timer e) ->
  Option (Instant, Timer e)
minDeadline None b = b
minDeadline a None = a
minDeadline (Some (x, cx)) (Some (y, cy)) =
  if x <= y then Some (x, cx) else Some (y, cy)

-- Every descriptor wait across the park table, one poll entry each, under a
-- single poller; `None` when nothing is waiting on a descriptor at all. One
-- poller serves the whole set because `waitRead` and `waitWrite` are the only
-- builders of a descriptor wait and both carry `systemPoller`, so the first
-- one's poller is every one's.
fdWaitsOf : List (List (Wait e), Unit -> <e> Async e Unit) ->
  Option (Poller e, List (Wait e))
fdWaitsOf ps =
  let ws = fdWaitsIn ps
  map (p => (p, ws)) (pollerOf ws)

fdWaitsIn : List (List (Wait e), Unit -> <e> Async e Unit) -> List (Wait e)
fdWaitsIn [] = []
fdWaitsIn ((ws, _) :: rest) = filter isFdWait ws ++ fdWaitsIn rest

pollerOf : List (Wait e) -> Option (Poller e)
pollerOf [] = None
pollerOf ((WaitRead _ p) :: _) = Some p
pollerOf ((WaitWrite _ p) :: _) = Some p
pollerOf (_ :: rest) = pollerOf rest

pollFd : Wait e -> Int
pollFd (WaitRead fd _) = fd
pollFd (WaitWrite fd _) = fd
pollFd _ = -1

pollInterest : Wait e -> Int
pollInterest (WaitRead _ _) = 1
pollInterest (WaitWrite _ _) = 2
pollInterest _ = 0

{- Doctests.

   > run (deferPure 5)
   5

   > run (deferMap (x => x + 1) (deferPure 4))
   5

   > run (deferAp (deferPure (x => x * 2)) (deferPure 21))
   42

   > run (deferThen (deferPure 10) (x => deferPure (x + 5)))
   15

   > run (deferThen yield (_ => deferPure 99))
   99

   > run (liftIO (u => 21 + 21))
   42

   > run (concurrent [deferPure 1, deferPure 2, deferPure 3])
   [1, 2, 3]

   > run (concurrentAtMost 2 [deferPure 1, deferPure 2, deferPure 3, deferPure 4, deferPure 5])
   [1, 2, 3, 4, 5]

   > run (concurrentAtMost 2 [deferThen yield (_ => deferPure "slow"), deferPure "quick"])
   ["slow", "quick"]

   > run (concurrentAtMost 0 [deferPure 1, deferPure 2])
   [1, 2]

   > run (deferThen (spawnTask (deferPure 7)) await)
   7

   > run (deferThen (spawnTask (deferThen (sleep (millis 5)) (_ => deferPure 8))) await)
   8

   > run (deferMap length (concurrent [sleep (millis 5), sleep (millis 5), sleep (millis 5)]))
   3
-}
# DESUGAR
(DUse false (UseGroup ("array") ((mem "fromList" false))))
(DUse false (UseAlias ("deque") "D"))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "replicate" false) (mem "reverse" false) (mem "splitAt" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "hours" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Private "Timer" ("e") ((variant "Timer" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Instant"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Private "Poller" ("e") ((variant "Poller" (ConPos (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))))))) ())
(DData Abstract "Wait" ("e") ((variant "WaitRead" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitWrite" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitUntil" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (variant "WaitFlags" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Abstract "Async" ("e" "a") ((variant "Done" (ConPos (TyVar "a"))) (variant "Suspend" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Await" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Spawn" (ConPos (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))) ())
(DData Abstract "Task" ("a") ((variant "Task" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DImpl true "DeferredMappable" ((TyCon "Async")) () ((im "deferMap" ((PVar "f") (PCon "Done" (PVar "a"))) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "f") (EVar "a")))))) (im "deferMap" ((PVar "f") (PCon "Suspend" (PVar "t"))) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u")))))) (im "deferMap" ((PVar "f") (PCon "Await" (PVar "ws") (PVar "t"))) (EApp (EApp (EVar "Await") (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EVar "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u")))))) (im "deferMap" ((PVar "f") (PCon "Spawn" (PVar "c") (PVar "t"))) (EApp (EApp (EVar "Spawn") (EVar "c")) (ELam ((PVar "u")) (EApp (EApp (EVar "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u"))))))))
(DImpl true "DeferredApplicative" ((TyCon "Async")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "Done") (EVar "a"))) (im "deferAp" ((PVar "mf") (PVar "ma")) (EApp (EApp (EVar "deferThen") (EVar "mf")) (ELam ((PVar "f")) (EApp (EApp (EVar "deferMap") (EVar "f")) (EVar "ma")))))))
(DImpl true "DeferredThenable" ((TyCon "Async")) () ((im "deferThen" ((PCon "Done" (PVar "a")) (PVar "k")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "k") (EVar "a"))))) (im "deferThen" ((PCon "Suspend" (PVar "t")) (PVar "k")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k"))))) (im "deferThen" ((PCon "Await" (PVar "ws") (PVar "t")) (PVar "k")) (EApp (EApp (EVar "Await") (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EVar "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k"))))) (im "deferThen" ((PCon "Spawn" (PVar "c") (PVar "t")) (PVar "k")) (EApp (EApp (EVar "Spawn") (EVar "c")) (ELam ((PVar "u")) (EApp (EApp (EVar "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k")))))))
(DTypeSig true "liftIO" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "liftIO" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig true "yield" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "yield" () (EApp (EVar "Suspend") (ELam (PWild) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "sleepFrom") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "d")))))
(DTypeSig false "sleepFrom" (TyFun (TyCon "Instant") (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "sleepFrom" ((PVar "now") (PVar "d")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EVar "now"))))) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawn" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spawn" ((PVar "child")) (EApp (EApp (EVar "Spawn") (EVar "child")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawnTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))
(DFunDef false "spawnTask" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "spawnWith") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EVar "None"))) (EVar "act")))))
(DTypeSig false "spawnWith" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnWith" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "Spawn") (EApp (EApp (EVar "deferThen") (EVar "act")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "finish") (EVar "done")) (EVar "cell")) (EVar "a"))))))) (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig false "finish" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "finish" ((PVar "done") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitAny" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitAny" ((PVar "waits")) (EApp (EApp (EVar "Await") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "waitRead" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitRead" ((PVar "fd")) (EApp (EApp (EVar "WaitRead") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig true "waitWrite" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitWrite" ((PVar "fd")) (EApp (EApp (EVar "WaitWrite") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig false "systemPoller" (TyApp (TyCon "Poller") (TyRow ("Clock") (Some "e"))))
(DFunDef false "systemPoller" () (EApp (EVar "Poller") (ELam ((PVar "fds") (PVar "interests") (PVar "timeout")) (EApp (EApp (EApp (EVar "ioPoll") (EVar "fds")) (EVar "interests")) (EVar "timeout")))))
(DTypeSig true "waitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitFlag" ((PVar "flag")) (EApp (EVar "WaitFlags") (EListLit (EVar "flag"))))
(DTypeSig true "waitAnyFlag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitAnyFlag" ((PVar "flags")) (EApp (EVar "WaitFlags") (EVar "flags")))
(DTypeSig true "waitAt" (TyFun (TyCon "Instant") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitAt" ((PVar "instant")) (EApp (EApp (EVar "WaitUntil") (EVar "instant")) (EApp (EApp (EVar "Timer") (ELam ((PVar "u")) (EApp (EVar "Instant.now") (ELit LUnit)))) (ELam ((PVar "ms")) (EApp (EVar "sleepMs") (EVar "ms"))))))
(DTypeSig true "await" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "await" ((PVar "t")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitFlag") (EApp (EVar "taskDone") (EVar "t"))))) (ELam ((PVar "u")) (EApp (EVar "awaitResume") (EVar "t")))))
(DTypeSig false "taskDone" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Ref") (TyCon "Bool"))))
(DFunDef false "taskDone" ((PCon "Task" (PVar "done") PWild)) (EVar "done"))
(DTypeSig true "waitTask" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitTask" ((PVar "t")) (EApp (EVar "waitFlag") (EApp (EVar "taskDone") (EVar "t"))))
(DTypeSig true "finished" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "finished" ((PCon "Task" PWild (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DTypeSig false "awaitResume" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "awaitResume" ((PCon "Task" (PVar "done") (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "Done") (EVar "a"))) (arm (PCon "None") () (EApp (EVar "await") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig true "concurrent" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "concurrent" ((PVar "asyncs")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "spawnAll") (EListLit)) (EVar "asyncs"))) (ELam ((PVar "ts")) (EApp (EApp (EVar "awaitAll") (EListLit)) (EVar "ts")))))
(DTypeSig false "spawnAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "spawnAll" ((PVar "acc") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "spawnTask") (EVar "a"))) (ELam ((PVar "t")) (EApp (EApp (EVar "spawnAll") (EBinOp "::" (EVar "t") (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "awaitAll" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "awaitAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "awaitAll" ((PVar "acc") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "a")) (EApp (EApp (EVar "awaitAll") (EBinOp "::" (EVar "a") (EVar "acc"))) (EVar "rest")))))
(DTypeSig true "concurrentAtMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "concurrentAtMost" (PWild (PList)) (EApp (EVar "Done") (EListLit)))
(DFunDef false "concurrentAtMost" ((PVar "limit") (PVar "asyncs")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "startPool") (EVar "limit")) (EVar "asyncs")))))
(DTypeSig false "startPool" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "startPool" ((PVar "limit") (PVar "asyncs")) (EBlock (DoLet false false (PTuple (PVar "cells") (PVar "jobs")) (EApp (EApp (EApp (EVar "allotCells") (EListLit)) (EListLit)) (EVar "asyncs"))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EVar "jobs"))) (DoLet false false (PVar "workers") (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "min") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "limit"))) (EApp (EVar "length") (EVar "asyncs")))) (EApp (EVar "workerLoop") (EVar "queue")))) (DoExpr (EApp (EApp (EVar "deferThen") (EApp (EVar "concurrent") (EVar "workers"))) (ELam (PWild) (EApp (EVar "Done") (EApp (EApp (EVar "readCells") (EListLit)) (EVar "cells"))))))))
(DTypeSig false "allotCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PList)) (ETuple (EApp (EVar "reverse") (EVar "cells")) (EApp (EVar "reverse") (EVar "jobs"))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "allotCells") (EBinOp "::" (EVar "cell") (EVar "cells"))) (EBinOp "::" (ETuple (EVar "t") (EVar "cell")) (EVar "jobs"))) (EVar "rest")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "readCells" ((PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "readCells" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "readCells") (EBinOp "::" (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: a pooled task finished without a value"))) (EUnOp "!" (EVar "c"))) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "workerLoop" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerLoop" ((PVar "queue")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "workerStep") (EVar "queue")))))
(DTypeSig false "workerStep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerStep" ((PVar "queue")) (EMatch (EUnOp "!" (EVar "queue")) (arm (PList) () (EApp (EVar "Done") (ELit LUnit))) (arm (PCons (PTuple (PVar "task") (PVar "cell")) (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "storeAndContinue") (EVar "queue")) (EVar "cell")) (EVar "a")))))))))))
(DTypeSig false "storeAndContinue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "storeAndContinue" ((PVar "queue") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "workerLoop") (EVar "queue")))))
(DData Abstract "Semaphore" () ((variant "Semaphore" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyApp (TyCon "Ref") (TyCon "Bool"))))))) ())
(DTypeSig true "newSemaphore" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Semaphore"))))
(DFunDef false "newSemaphore" ((PVar "n")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "freshSemaphore") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "n")))))))
(DTypeSig false "freshSemaphore" (TyFun (TyCon "Int") (TyCon "Semaphore")))
(DFunDef false "freshSemaphore" ((PVar "n")) (EApp (EApp (EVar "Semaphore") (EApp (EVar "Ref") (EVar "n"))) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))))
(DTypeSig true "withPermit" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "withPermit" ((PVar "sem") (PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EVar "acquirePermit") (EVar "sem"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "releasePermit") (EVar "sem")) (EVar "a")))))))))
(DTypeSig false "acquirePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "acquirePermit" ((PVar "sem")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "takePermit") (EVar "sem")))))
(DTypeSig false "takePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "takePermit" ((PCon "Semaphore" (PVar "free") (PVar "waiting"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "free")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "-" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))) (EBlock (DoLet false false (PVar "flag") (EApp (EVar "Ref") (EVar "False"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "flag")) (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EVar "awaitFlag") (EVar "flag"))))))
(DTypeSig false "awaitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitFlag" ((PVar "flag")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitFlag") (EVar "flag")))) (ELam ((PVar "u")) (EIf (EUnOp "!" (EVar "flag")) (EApp (EVar "Done") (ELit LUnit)) (EApp (EVar "awaitFlag") (EVar "flag"))))))
(DTypeSig false "releasePermit" (TyFun (TyCon "Semaphore") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "releasePermit" ((PCon "Semaphore" (PVar "free") (PVar "waiting")) (PVar "a")) (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "+" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (EVar "a"))))) (arm (PCon "Some" (PTuple (PVar "flag") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))) (DoExpr (EApp (EVar "Done") (EVar "a")))))))
(DTypeSig true "run" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "run" ((PVar "prog")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "front") (EApp (EVar "Ref") (EListLit (EApp (EApp (EVar "deferThen") (EVar "prog")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "storeResult") (EVar "cell")) (EVar "a"))))))))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "parked") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "schedule") (EVar "front")) (EVar "back")) (EVar "parked")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: the program finished without producing a value"))) (EUnOp "!" (EVar "cell"))))))
(DTypeSig true "runMain" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "runMain" ((PVar "prog")) (EApp (EVar "run") (EVar "prog")))
(DTypeSig false "storeResult" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "storeResult" ((PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig false "popTask" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "popTask" ((PVar "front") (PVar "back")) (EMatch (EUnOp "!" (EVar "front")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "front")) (EVar "rest"))) (DoExpr (EApp (EVar "Some") (EVar "t"))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "back"))) (arm (PList) () (EVar "None")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "front")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EListLit))) (DoExpr (EApp (EVar "Some") (EVar "t")))))))))
(DTypeSig false "pushBack" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "pushBack" ((PVar "back") (PVar "t")) (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "::" (EVar "t") (EUnOp "!" (EVar "back")))))
(DTypeSig false "queueLength" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyCon "Int"))))
(DFunDef false "queueLength" ((PVar "front") (PVar "back")) (EBinOp "+" (EApp (EVar "length") (EUnOp "!" (EVar "front"))) (EApp (EVar "length") (EUnOp "!" (EVar "back")))))
(DTypeSig false "schedule" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "schedule" ((PVar "front") (PVar "back") (PVar "parked") (PVar "budget0")) (ELetGroup ((lgb "go" (clause ((PVar "budget")) (EIf (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wakeParked") (EVar "back")) (EVar "parked")) (EVar "False"))) (DoExpr (EApp (EVar "go") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "queueLength") (EVar "front")) (EVar "back")))))) (EMatch (EApp (EApp (EVar "popTask") (EVar "front")) (EVar "back")) (arm (PCon "Some" (PVar "t")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "dispatch") (EVar "back")) (EVar "parked")) (EApp (EVar "stepTask") (EVar "t")))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "budget") (ELit (LInt 1))))))) (arm (PCon "None") () (EMatch (EUnOp "!" (EVar "parked")) (arm (PList) () (ELit LUnit)) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wakeParked") (EVar "back")) (EVar "parked")) (EVar "True"))) (DoExpr (EApp (EVar "go") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "queueLength") (EVar "front")) (EVar "back")))))))))))))) (EApp (EVar "go") (EVar "budget0"))))
(DTypeSig false "stepTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "stepTask" ((PCon "Suspend" (PVar "k"))) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "stepTask" ((PVar "other")) (EVar "other"))
(DTypeSig false "dispatch" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "dispatch" (PWild PWild (PCon "Done" PWild)) (ELit LUnit))
(DFunDef false "dispatch" ((PVar "back") PWild (PCon "Suspend" (PVar "k"))) (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k"))))
(DFunDef false "dispatch" (PWild (PVar "parked") (PCon "Await" (PVar "ws") (PVar "k"))) (EApp (EApp (EVar "$setRef") (EVar "parked")) (EBinOp "::" (ETuple (EVar "ws") (EVar "k")) (EUnOp "!" (EVar "parked")))))
(DFunDef false "dispatch" ((PVar "back") PWild (PCon "Spawn" (PVar "child") (PVar "k"))) (EBlock (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EVar "child"))) (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k"))))))
(DTypeSig false "wakeParked" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "wakeParked" ((PVar "back") (PVar "parked") (PVar "block")) (EBlock (DoLet false false (PVar "soonest") (EApp (EVar "earliestDeadline") (EUnOp "!" (EVar "parked")))) (DoLet false false (PVar "now") (EApp (EVar "readNow") (EVar "soonest"))) (DoLet false false (PVar "idle") (EBinOp "&&" (EVar "block") (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")))) (EUnOp "!" (EVar "parked")))))) (DoExpr (EMatch (EApp (EVar "fdWaitsOf") (EUnOp "!" (EVar "parked"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ready") (PVar "waiting")) (EApp (EApp (EVar "partition") (ELam ((PVar "p")) (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")))) (EUnOp "!" (EVar "parked")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parked")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "back")) (EVar "ready"))) (DoExpr (EIf (EVar "idle") (EApp (EApp (EVar "sleepThrough") (EVar "now")) (EVar "soonest")) (ELit LUnit))))) (arm (PCon "Some" (PTuple (PCon "Poller" (PVar "poll")) (PVar "fdWaits"))) () (EMatch (EApp (EApp (EApp (EVar "poll") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (EVar "pollFd")) (EVar "fdWaits")))) (EApp (EVar "fromList") (EApp (EApp (EVar "map") (EVar "pollInterest")) (EVar "fdWaits")))) (EApp (EApp (EApp (EVar "pollTimeout") (EVar "idle")) (EVar "now")) (EVar "soonest"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "async: poll failed: ")) (EVar "e")))) (arm (PCon "Ok" (PVar "readiness")) () (EBlock (DoLet false false (PTuple (PVar "woke") (PVar "still")) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EListLit)) (EListLit)) (EUnOp "!" (EVar "parked"))) (EApp (EVar "toList") (EVar "readiness")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parked")) (EVar "still"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "back")) (EVar "woke")))))))))))
(DTypeSig false "splitWoken" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))))))
(DFunDef false "splitWoken" (PWild (PVar "woke") (PVar "still") (PList) PWild) (ETuple (EApp (EVar "reverse") (EVar "woke")) (EApp (EVar "reverse") (EVar "still"))))
(DFunDef false "splitWoken" ((PVar "now") (PVar "woke") (PVar "still") (PCons (PVar "p") (PVar "rest")) (PVar "readiness")) (EBlock (DoLet false false (PTuple (PVar "own") (PVar "others")) (EApp (EApp (EVar "splitAt") (EApp (EApp (EVar "count") (EVar "isFdWait")) (EApp (EVar "fst") (EVar "p")))) (EVar "readiness"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "own"))) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EBinOp "::" (EVar "p") (EVar "woke"))) (EVar "still")) (EVar "rest")) (EVar "others")) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EVar "woke")) (EBinOp "::" (EVar "p") (EVar "still"))) (EVar "rest")) (EVar "others"))))))
(DTypeSig false "readNow" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Instant")))))
(DFunDef false "readNow" ((PCon "None")) (EVar "None"))
(DFunDef false "readNow" ((PCon "Some" (PTuple PWild (PCon "Timer" (PVar "now") PWild)))) (EApp (EVar "Some") (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "sleepThrough" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sleepThrough" ((PCon "Some" (PVar "now")) (PCon "Some" (PTuple (PVar "t") (PCon "Timer" PWild (PVar "sleepFor"))))) (EApp (EVar "sleepFor") (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t"))))
(DFunDef false "sleepThrough" (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: every remaining task is waiting on a task that can never finish (deadlock)"))))
(DTypeSig false "pollTimeout" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyCon "Int")))))
(DFunDef false "pollTimeout" ((PCon "False") PWild PWild) (ELit (LInt 0)))
(DFunDef false "pollTimeout" ((PCon "True") (PCon "Some" (PVar "now")) (PCon "Some" (PTuple (PVar "t") PWild))) (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t")))
(DFunDef false "pollTimeout" ((PCon "True") PWild PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "millisUntil" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Int"))))
(DFunDef false "millisUntil" ((PVar "now") (PVar "t")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "+" (EApp (EVar "toMillis") (EApp (EApp (EVar "min") (EApp (EVar "hours") (ELit (LInt 24)))) (EApp (EApp (EVar "Instant.durationBetween") (EVar "now")) (EVar "t")))) (ELit (LInt 1)))))
(DTypeSig false "requeue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyCon "Unit"))))
(DFunDef false "requeue" ((PVar "back") (PVar "ready")) (EApp (EApp (EVar "requeueOldestFirst") (EVar "back")) (EApp (EVar "reverse") (EVar "ready"))))
(DTypeSig false "requeueOldestFirst" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyCon "Unit"))))
(DFunDef false "requeueOldestFirst" (PWild (PList)) (ELit LUnit))
(DFunDef false "requeueOldestFirst" ((PVar "back") (PCons (PTuple PWild (PVar "k")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k")))) (DoExpr (EApp (EApp (EVar "requeueOldestFirst") (EVar "back")) (EVar "rest")))))
(DTypeSig false "isReady" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyCon "Bool"))))
(DFunDef false "isReady" ((PVar "now") (PTuple (PVar "ws") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "w")) (EApp (EApp (EVar "waitReady") (EVar "now")) (EVar "w")))) (EVar "ws")))
(DTypeSig false "waitReady" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "waitReady" ((PCon "Some" (PVar "now")) (PCon "WaitUntil" (PVar "t") PWild)) (EBinOp "<=" (EVar "t") (EVar "now")))
(DFunDef false "waitReady" (PWild (PCon "WaitFlags" (PVar "flags"))) (EApp (EApp (EVar "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EVar "flags")))
(DFunDef false "waitReady" (PWild PWild) (EVar "False"))
(DTypeSig false "isFdWait" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isFdWait" ((PCon "WaitRead" PWild PWild)) (EVar "True"))
(DFunDef false "isFdWait" ((PCon "WaitWrite" PWild PWild)) (EVar "True"))
(DFunDef false "isFdWait" (PWild) (EVar "False"))
(DTypeSig false "earliestDeadline" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))))
(DFunDef false "earliestDeadline" ((PList)) (EVar "None"))
(DFunDef false "earliestDeadline" ((PCons (PTuple (PVar "ws") PWild) (PVar "rest"))) (EApp (EApp (EVar "minDeadline") (EApp (EVar "deadlinesOf") (EVar "ws"))) (EApp (EVar "earliestDeadline") (EVar "rest"))))
(DTypeSig false "deadlinesOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))))
(DFunDef false "deadlinesOf" ((PList)) (EVar "None"))
(DFunDef false "deadlinesOf" ((PCons (PCon "WaitUntil" (PVar "t") (PVar "c")) (PVar "rest"))) (EApp (EApp (EVar "minDeadline") (EApp (EVar "Some") (ETuple (EVar "t") (EVar "c")))) (EApp (EVar "deadlinesOf") (EVar "rest"))))
(DFunDef false "deadlinesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "deadlinesOf") (EVar "rest")))
(DTypeSig false "minDeadline" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))))))
(DFunDef false "minDeadline" ((PCon "None") (PVar "b")) (EVar "b"))
(DFunDef false "minDeadline" ((PVar "a") (PCon "None")) (EVar "a"))
(DFunDef false "minDeadline" ((PCon "Some" (PTuple (PVar "x") (PVar "cx"))) (PCon "Some" (PTuple (PVar "y") (PVar "cy")))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "cx"))) (EApp (EVar "Some") (ETuple (EVar "y") (EVar "cy")))))
(DTypeSig false "fdWaitsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Poller") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e")))))))
(DFunDef false "fdWaitsOf" ((PVar "ps")) (EBlock (DoLet false false (PVar "ws") (EApp (EVar "fdWaitsIn") (EVar "ps"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "ws")))) (EApp (EVar "pollerOf") (EVar "ws"))))))
(DTypeSig false "fdWaitsIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e")))))
(DFunDef false "fdWaitsIn" ((PList)) (EListLit))
(DFunDef false "fdWaitsIn" ((PCons (PTuple (PVar "ws") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isFdWait")) (EVar "ws")) (EApp (EVar "fdWaitsIn") (EVar "rest"))))
(DTypeSig false "pollerOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Poller") (TyVar "e")))))
(DFunDef false "pollerOf" ((PList)) (EVar "None"))
(DFunDef false "pollerOf" ((PCons (PCon "WaitRead" PWild (PVar "p")) PWild)) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "pollerOf" ((PCons (PCon "WaitWrite" PWild (PVar "p")) PWild)) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "pollerOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "pollerOf") (EVar "rest")))
(DTypeSig false "pollFd" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Int")))
(DFunDef false "pollFd" ((PCon "WaitRead" (PVar "fd") PWild)) (EVar "fd"))
(DFunDef false "pollFd" ((PCon "WaitWrite" (PVar "fd") PWild)) (EVar "fd"))
(DFunDef false "pollFd" (PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "pollInterest" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Int")))
(DFunDef false "pollInterest" ((PCon "WaitRead" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "pollInterest" ((PCon "WaitWrite" PWild PWild)) (ELit (LInt 2)))
(DFunDef false "pollInterest" (PWild) (ELit (LInt 0)))
# MARK
(DUse false (UseGroup ("array") ((mem "fromList" false))))
(DUse false (UseAlias ("deque") "D"))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "replicate" false) (mem "reverse" false) (mem "splitAt" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "hours" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Private "Timer" ("e") ((variant "Timer" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Instant"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Private "Poller" ("e") ((variant "Poller" (ConPos (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))))))) ())
(DData Abstract "Wait" ("e") ((variant "WaitRead" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitWrite" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitUntil" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (variant "WaitFlags" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Abstract "Async" ("e" "a") ((variant "Done" (ConPos (TyVar "a"))) (variant "Suspend" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Await" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Spawn" (ConPos (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))) ())
(DData Abstract "Task" ("a") ((variant "Task" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DImpl true "DeferredMappable" ((TyCon "Async")) () ((im "deferMap" ((PVar "f") (PCon "Done" (PVar "a"))) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "f") (EVar "a")))))) (im "deferMap" ((PVar "f") (PCon "Suspend" (PVar "t"))) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u")))))) (im "deferMap" ((PVar "f") (PCon "Await" (PVar "ws") (PVar "t"))) (EApp (EApp (EVar "Await") (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u")))))) (im "deferMap" ((PVar "f") (PCon "Spawn" (PVar "c") (PVar "t"))) (EApp (EApp (EVar "Spawn") (EVar "c")) (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferMap") (EVar "f")) (EApp (EVar "t") (EVar "u"))))))))
(DImpl true "DeferredApplicative" ((TyCon "Async")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "Done") (EVar "a"))) (im "deferAp" ((PVar "mf") (PVar "ma")) (EApp (EApp (EMethodRef "deferThen") (EVar "mf")) (ELam ((PVar "f")) (EApp (EApp (EMethodRef "deferMap") (EVar "f")) (EVar "ma")))))))
(DImpl true "DeferredThenable" ((TyCon "Async")) () ((im "deferThen" ((PCon "Done" (PVar "a")) (PVar "k")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "k") (EVar "a"))))) (im "deferThen" ((PCon "Suspend" (PVar "t")) (PVar "k")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k"))))) (im "deferThen" ((PCon "Await" (PVar "ws") (PVar "t")) (PVar "k")) (EApp (EApp (EVar "Await") (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k"))))) (im "deferThen" ((PCon "Spawn" (PVar "c") (PVar "t")) (PVar "k")) (EApp (EApp (EVar "Spawn") (EVar "c")) (ELam ((PVar "u")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "t") (EVar "u"))) (EVar "k")))))))
(DTypeSig true "liftIO" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "liftIO" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig true "yield" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "yield" () (EApp (EVar "Suspend") (ELam (PWild) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "sleepFrom") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "d")))))
(DTypeSig false "sleepFrom" (TyFun (TyCon "Instant") (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "sleepFrom" ((PVar "now") (PVar "d")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EVar "now"))))) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawn" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spawn" ((PVar "child")) (EApp (EApp (EVar "Spawn") (EVar "child")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawnTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))
(DFunDef false "spawnTask" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "spawnWith") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EVar "None"))) (EVar "act")))))
(DTypeSig false "spawnWith" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnWith" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "Spawn") (EApp (EApp (EMethodRef "deferThen") (EVar "act")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "finish") (EVar "done")) (EVar "cell")) (EVar "a"))))))) (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig false "finish" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "finish" ((PVar "done") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitAny" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitAny" ((PVar "waits")) (EApp (EApp (EVar "Await") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "waitRead" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitRead" ((PVar "fd")) (EApp (EApp (EVar "WaitRead") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig true "waitWrite" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitWrite" ((PVar "fd")) (EApp (EApp (EVar "WaitWrite") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig false "systemPoller" (TyApp (TyCon "Poller") (TyRow ("Clock") (Some "e"))))
(DFunDef false "systemPoller" () (EApp (EVar "Poller") (ELam ((PVar "fds") (PVar "interests") (PVar "timeout")) (EApp (EApp (EApp (EVar "ioPoll") (EVar "fds")) (EVar "interests")) (EVar "timeout")))))
(DTypeSig true "waitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitFlag" ((PVar "flag")) (EApp (EVar "WaitFlags") (EListLit (EVar "flag"))))
(DTypeSig true "waitAnyFlag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitAnyFlag" ((PVar "flags")) (EApp (EVar "WaitFlags") (EVar "flags")))
(DTypeSig true "waitAt" (TyFun (TyCon "Instant") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitAt" ((PVar "instant")) (EApp (EApp (EVar "WaitUntil") (EVar "instant")) (EApp (EApp (EVar "Timer") (ELam ((PVar "u")) (EApp (EVar "Instant.now") (ELit LUnit)))) (ELam ((PVar "ms")) (EApp (EVar "sleepMs") (EVar "ms"))))))
(DTypeSig true "await" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "await" ((PVar "t")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitFlag") (EApp (EVar "taskDone") (EVar "t"))))) (ELam ((PVar "u")) (EApp (EVar "awaitResume") (EVar "t")))))
(DTypeSig false "taskDone" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Ref") (TyCon "Bool"))))
(DFunDef false "taskDone" ((PCon "Task" (PVar "done") PWild)) (EVar "done"))
(DTypeSig true "waitTask" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitTask" ((PVar "t")) (EApp (EVar "waitFlag") (EApp (EVar "taskDone") (EVar "t"))))
(DTypeSig true "finished" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "finished" ((PCon "Task" PWild (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DTypeSig false "awaitResume" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "awaitResume" ((PCon "Task" (PVar "done") (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "Done") (EVar "a"))) (arm (PCon "None") () (EApp (EVar "await") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig true "concurrent" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "concurrent" ((PVar "asyncs")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "spawnAll") (EListLit)) (EVar "asyncs"))) (ELam ((PVar "ts")) (EApp (EApp (EVar "awaitAll") (EListLit)) (EVar "ts")))))
(DTypeSig false "spawnAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "spawnAll" ((PVar "acc") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawnTask") (EVar "a"))) (ELam ((PVar "t")) (EApp (EApp (EVar "spawnAll") (EBinOp "::" (EVar "t") (EVar "acc"))) (EVar "rest")))))
(DTypeSig false "awaitAll" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "awaitAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "awaitAll" ((PVar "acc") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "a")) (EApp (EApp (EVar "awaitAll") (EBinOp "::" (EVar "a") (EVar "acc"))) (EVar "rest")))))
(DTypeSig true "concurrentAtMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "concurrentAtMost" (PWild (PList)) (EApp (EVar "Done") (EListLit)))
(DFunDef false "concurrentAtMost" ((PVar "limit") (PVar "asyncs")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "startPool") (EVar "limit")) (EVar "asyncs")))))
(DTypeSig false "startPool" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "startPool" ((PVar "limit") (PVar "asyncs")) (EBlock (DoLet false false (PTuple (PVar "cells") (PVar "jobs")) (EApp (EApp (EApp (EVar "allotCells") (EListLit)) (EListLit)) (EVar "asyncs"))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EVar "jobs"))) (DoLet false false (PVar "workers") (EApp (EApp (EVar "replicate") (EApp (EApp (EMethodRef "min") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "limit"))) (EApp (EMethodRef "length") (EVar "asyncs")))) (EApp (EVar "workerLoop") (EVar "queue")))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "concurrent") (EVar "workers"))) (ELam (PWild) (EApp (EVar "Done") (EApp (EApp (EVar "readCells") (EListLit)) (EVar "cells"))))))))
(DTypeSig false "allotCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PList)) (ETuple (EApp (EVar "reverse") (EVar "cells")) (EApp (EVar "reverse") (EVar "jobs"))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "allotCells") (EBinOp "::" (EVar "cell") (EVar "cells"))) (EBinOp "::" (ETuple (EVar "t") (EVar "cell")) (EVar "jobs"))) (EVar "rest")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "readCells" ((PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "readCells" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "readCells") (EBinOp "::" (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: a pooled task finished without a value"))) (EUnOp "!" (EVar "c"))) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "workerLoop" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerLoop" ((PVar "queue")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "workerStep") (EVar "queue")))))
(DTypeSig false "workerStep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerStep" ((PVar "queue")) (EMatch (EUnOp "!" (EVar "queue")) (arm (PList) () (EApp (EVar "Done") (ELit LUnit))) (arm (PCons (PTuple (PVar "task") (PVar "cell")) (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EVar "rest"))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "storeAndContinue") (EVar "queue")) (EVar "cell")) (EVar "a")))))))))))
(DTypeSig false "storeAndContinue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "storeAndContinue" ((PVar "queue") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "workerLoop") (EVar "queue")))))
(DData Abstract "Semaphore" () ((variant "Semaphore" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyApp (TyCon "Ref") (TyCon "Bool"))))))) ())
(DTypeSig true "newSemaphore" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Semaphore"))))
(DFunDef false "newSemaphore" ((PVar "n")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "freshSemaphore") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "n")))))))
(DTypeSig false "freshSemaphore" (TyFun (TyCon "Int") (TyCon "Semaphore")))
(DFunDef false "freshSemaphore" ((PVar "n")) (EApp (EApp (EVar "Semaphore") (EApp (EVar "Ref") (EVar "n"))) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))))
(DTypeSig true "withPermit" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "withPermit" ((PVar "sem") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "acquirePermit") (EVar "sem"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "releasePermit") (EVar "sem")) (EVar "a")))))))))
(DTypeSig false "acquirePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "acquirePermit" ((PVar "sem")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "takePermit") (EVar "sem")))))
(DTypeSig false "takePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "takePermit" ((PCon "Semaphore" (PVar "free") (PVar "waiting"))) (EIf (EBinOp ">" (EUnOp "!" (EVar "free")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "-" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))) (EBlock (DoLet false false (PVar "flag") (EApp (EVar "Ref") (EVar "False"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "flag")) (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EVar "awaitFlag") (EVar "flag"))))))
(DTypeSig false "awaitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitFlag" ((PVar "flag")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitFlag") (EVar "flag")))) (ELam ((PVar "u")) (EIf (EUnOp "!" (EVar "flag")) (EApp (EVar "Done") (ELit LUnit)) (EApp (EVar "awaitFlag") (EVar "flag"))))))
(DTypeSig false "releasePermit" (TyFun (TyCon "Semaphore") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "releasePermit" ((PCon "Semaphore" (PVar "free") (PVar "waiting")) (PVar "a")) (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "+" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (EVar "a"))))) (arm (PCon "Some" (PTuple (PVar "flag") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "flag")) (EVar "True"))) (DoExpr (EApp (EVar "Done") (EVar "a")))))))
(DTypeSig true "run" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "run" ((PVar "prog")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "front") (EApp (EVar "Ref") (EListLit (EApp (EApp (EMethodRef "deferThen") (EVar "prog")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "storeResult") (EVar "cell")) (EVar "a"))))))))) (DoLet false false (PVar "back") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "parked") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "schedule") (EVar "front")) (EVar "back")) (EVar "parked")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: the program finished without producing a value"))) (EUnOp "!" (EVar "cell"))))))
(DTypeSig true "runMain" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "runMain" ((PVar "prog")) (EApp (EVar "run") (EVar "prog")))
(DTypeSig false "storeResult" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "storeResult" ((PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig false "popTask" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "popTask" ((PVar "front") (PVar "back")) (EMatch (EUnOp "!" (EVar "front")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "front")) (EVar "rest"))) (DoExpr (EApp (EVar "Some") (EVar "t"))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "back"))) (arm (PList) () (EVar "None")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "front")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "back")) (EListLit))) (DoExpr (EApp (EVar "Some") (EVar "t")))))))))
(DTypeSig false "pushBack" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "pushBack" ((PVar "back") (PVar "t")) (EApp (EApp (EVar "$setRef") (EVar "back")) (EBinOp "::" (EVar "t") (EUnOp "!" (EVar "back")))))
(DTypeSig false "queueLength" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyCon "Int"))))
(DFunDef false "queueLength" ((PVar "front") (PVar "back")) (EBinOp "+" (EApp (EMethodRef "length") (EUnOp "!" (EVar "front"))) (EApp (EMethodRef "length") (EUnOp "!" (EVar "back")))))
(DTypeSig false "schedule" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "schedule" ((PVar "front") (PVar "back") (PVar "parked") (PVar "budget0")) (ELetGroup ((lgb "go" (clause ((PVar "budget")) (EIf (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wakeParked") (EVar "back")) (EVar "parked")) (EVar "False"))) (DoExpr (EApp (EVar "go") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "queueLength") (EVar "front")) (EVar "back")))))) (EMatch (EApp (EApp (EVar "popTask") (EVar "front")) (EVar "back")) (arm (PCon "Some" (PVar "t")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "dispatch") (EVar "back")) (EVar "parked")) (EApp (EVar "stepTask") (EVar "t")))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "budget") (ELit (LInt 1))))))) (arm (PCon "None") () (EMatch (EUnOp "!" (EVar "parked")) (arm (PList) () (ELit LUnit)) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wakeParked") (EVar "back")) (EVar "parked")) (EVar "True"))) (DoExpr (EApp (EVar "go") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "queueLength") (EVar "front")) (EVar "back")))))))))))))) (EApp (EVar "go") (EVar "budget0"))))
(DTypeSig false "stepTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "stepTask" ((PCon "Suspend" (PVar "k"))) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "stepTask" ((PVar "other")) (EVar "other"))
(DTypeSig false "dispatch" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyCon "Unit")))))
(DFunDef false "dispatch" (PWild PWild (PCon "Done" PWild)) (ELit LUnit))
(DFunDef false "dispatch" ((PVar "back") PWild (PCon "Suspend" (PVar "k"))) (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k"))))
(DFunDef false "dispatch" (PWild (PVar "parked") (PCon "Await" (PVar "ws") (PVar "k"))) (EApp (EApp (EVar "$setRef") (EVar "parked")) (EBinOp "::" (ETuple (EVar "ws") (EVar "k")) (EUnOp "!" (EVar "parked")))))
(DFunDef false "dispatch" ((PVar "back") PWild (PCon "Spawn" (PVar "child") (PVar "k"))) (EBlock (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EVar "child"))) (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k"))))))
(DTypeSig false "wakeParked" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "wakeParked" ((PVar "back") (PVar "parked") (PVar "block")) (EBlock (DoLet false false (PVar "soonest") (EApp (EVar "earliestDeadline") (EUnOp "!" (EVar "parked")))) (DoLet false false (PVar "now") (EApp (EVar "readNow") (EVar "soonest"))) (DoLet false false (PVar "idle") (EBinOp "&&" (EVar "block") (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")))) (EUnOp "!" (EVar "parked")))))) (DoExpr (EMatch (EApp (EVar "fdWaitsOf") (EUnOp "!" (EVar "parked"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "ready") (PVar "waiting")) (EApp (EApp (EVar "partition") (ELam ((PVar "p")) (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")))) (EUnOp "!" (EVar "parked")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parked")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "back")) (EVar "ready"))) (DoExpr (EIf (EVar "idle") (EApp (EApp (EVar "sleepThrough") (EVar "now")) (EVar "soonest")) (ELit LUnit))))) (arm (PCon "Some" (PTuple (PCon "Poller" (PVar "poll")) (PVar "fdWaits"))) () (EMatch (EApp (EApp (EApp (EVar "poll") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (EVar "pollFd")) (EVar "fdWaits")))) (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (EVar "pollInterest")) (EVar "fdWaits")))) (EApp (EApp (EApp (EVar "pollTimeout") (EVar "idle")) (EVar "now")) (EVar "soonest"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "async: poll failed: ")) (EVar "e")))) (arm (PCon "Ok" (PVar "readiness")) () (EBlock (DoLet false false (PTuple (PVar "woke") (PVar "still")) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EListLit)) (EListLit)) (EUnOp "!" (EVar "parked"))) (EApp (EMethodRef "toList") (EVar "readiness")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "parked")) (EVar "still"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "back")) (EVar "woke")))))))))))
(DTypeSig false "splitWoken" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))))))
(DFunDef false "splitWoken" (PWild (PVar "woke") (PVar "still") (PList) PWild) (ETuple (EApp (EVar "reverse") (EVar "woke")) (EApp (EVar "reverse") (EVar "still"))))
(DFunDef false "splitWoken" ((PVar "now") (PVar "woke") (PVar "still") (PCons (PVar "p") (PVar "rest")) (PVar "readiness")) (EBlock (DoLet false false (PTuple (PVar "own") (PVar "others")) (EApp (EApp (EVar "splitAt") (EApp (EApp (EDictApp "count") (EVar "isFdWait")) (EApp (EVar "fst") (EVar "p")))) (EVar "readiness"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isReady") (EVar "now")) (EVar "p")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "own"))) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EBinOp "::" (EVar "p") (EVar "woke"))) (EVar "still")) (EVar "rest")) (EVar "others")) (EApp (EApp (EApp (EApp (EApp (EVar "splitWoken") (EVar "now")) (EVar "woke")) (EBinOp "::" (EVar "p") (EVar "still"))) (EVar "rest")) (EVar "others"))))))
(DTypeSig false "readNow" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Instant")))))
(DFunDef false "readNow" ((PCon "None")) (EVar "None"))
(DFunDef false "readNow" ((PCon "Some" (PTuple PWild (PCon "Timer" (PVar "now") PWild)))) (EApp (EVar "Some") (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "sleepThrough" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sleepThrough" ((PCon "Some" (PVar "now")) (PCon "Some" (PTuple (PVar "t") (PCon "Timer" PWild (PVar "sleepFor"))))) (EApp (EVar "sleepFor") (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t"))))
(DFunDef false "sleepThrough" (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: every remaining task is waiting on a task that can never finish (deadlock)"))))
(DTypeSig false "pollTimeout" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyCon "Int")))))
(DFunDef false "pollTimeout" ((PCon "False") PWild PWild) (ELit (LInt 0)))
(DFunDef false "pollTimeout" ((PCon "True") (PCon "Some" (PVar "now")) (PCon "Some" (PTuple (PVar "t") PWild))) (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t")))
(DFunDef false "pollTimeout" ((PCon "True") PWild PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "millisUntil" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Int"))))
(DFunDef false "millisUntil" ((PVar "now") (PVar "t")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "+" (EApp (EVar "toMillis") (EApp (EApp (EMethodRef "min") (EApp (EVar "hours") (ELit (LInt 24)))) (EApp (EApp (EVar "Instant.durationBetween") (EVar "now")) (EVar "t")))) (ELit (LInt 1)))))
(DTypeSig false "requeue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyCon "Unit"))))
(DFunDef false "requeue" ((PVar "back") (PVar "ready")) (EApp (EApp (EVar "requeueOldestFirst") (EVar "back")) (EApp (EVar "reverse") (EVar "ready"))))
(DTypeSig false "requeueOldestFirst" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyCon "Unit"))))
(DFunDef false "requeueOldestFirst" (PWild (PList)) (ELit LUnit))
(DFunDef false "requeueOldestFirst" ((PVar "back") (PCons (PTuple PWild (PVar "k")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "pushBack") (EVar "back")) (EApp (EVar "Suspend") (EVar "k")))) (DoExpr (EApp (EApp (EVar "requeueOldestFirst") (EVar "back")) (EVar "rest")))))
(DTypeSig false "isReady" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))) (TyCon "Bool"))))
(DFunDef false "isReady" ((PVar "now") (PTuple (PVar "ws") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "w")) (EApp (EApp (EVar "waitReady") (EVar "now")) (EVar "w")))) (EVar "ws")))
(DTypeSig false "waitReady" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "waitReady" ((PCon "Some" (PVar "now")) (PCon "WaitUntil" (PVar "t") PWild)) (EBinOp "<=" (EVar "t") (EVar "now")))
(DFunDef false "waitReady" (PWild (PCon "WaitFlags" (PVar "flags"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EVar "flags")))
(DFunDef false "waitReady" (PWild PWild) (EVar "False"))
(DTypeSig false "isFdWait" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isFdWait" ((PCon "WaitRead" PWild PWild)) (EVar "True"))
(DFunDef false "isFdWait" ((PCon "WaitWrite" PWild PWild)) (EVar "True"))
(DFunDef false "isFdWait" (PWild) (EVar "False"))
(DTypeSig false "earliestDeadline" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))))
(DFunDef false "earliestDeadline" ((PList)) (EVar "None"))
(DFunDef false "earliestDeadline" ((PCons (PTuple (PVar "ws") PWild) (PVar "rest"))) (EApp (EApp (EVar "minDeadline") (EApp (EVar "deadlinesOf") (EVar "ws"))) (EApp (EVar "earliestDeadline") (EVar "rest"))))
(DTypeSig false "deadlinesOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))))
(DFunDef false "deadlinesOf" ((PList)) (EVar "None"))
(DFunDef false "deadlinesOf" ((PCons (PCon "WaitUntil" (PVar "t") (PVar "c")) (PVar "rest"))) (EApp (EApp (EVar "minDeadline") (EApp (EVar "Some") (ETuple (EVar "t") (EVar "c")))) (EApp (EVar "deadlinesOf") (EVar "rest"))))
(DFunDef false "deadlinesOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "deadlinesOf") (EVar "rest")))
(DTypeSig false "minDeadline" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (TyApp (TyCon "Option") (TyTuple (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))))))
(DFunDef false "minDeadline" ((PCon "None") (PVar "b")) (EVar "b"))
(DFunDef false "minDeadline" ((PVar "a") (PCon "None")) (EVar "a"))
(DFunDef false "minDeadline" ((PCon "Some" (PTuple (PVar "x") (PVar "cx"))) (PCon "Some" (PTuple (PVar "y") (PVar "cy")))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "cx"))) (EApp (EVar "Some") (ETuple (EVar "y") (EVar "cy")))))
(DTypeSig false "fdWaitsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Poller") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e")))))))
(DFunDef false "fdWaitsOf" ((PVar "ps")) (EBlock (DoLet false false (PVar "ws") (EApp (EVar "fdWaitsIn") (EVar "ps"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EVar "ws")))) (EApp (EVar "pollerOf") (EVar "ws"))))))
(DTypeSig false "fdWaitsIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))) (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e")))))
(DFunDef false "fdWaitsIn" ((PList)) (EListLit))
(DFunDef false "fdWaitsIn" ((PCons (PTuple (PVar "ws") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isFdWait")) (EVar "ws")) (EApp (EVar "fdWaitsIn") (EVar "rest"))))
(DTypeSig false "pollerOf" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Poller") (TyVar "e")))))
(DFunDef false "pollerOf" ((PList)) (EVar "None"))
(DFunDef false "pollerOf" ((PCons (PCon "WaitRead" PWild (PVar "p")) PWild)) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "pollerOf" ((PCons (PCon "WaitWrite" PWild (PVar "p")) PWild)) (EApp (EVar "Some") (EVar "p")))
(DFunDef false "pollerOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "pollerOf") (EVar "rest")))
(DTypeSig false "pollFd" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Int")))
(DFunDef false "pollFd" ((PCon "WaitRead" (PVar "fd") PWild)) (EVar "fd"))
(DFunDef false "pollFd" ((PCon "WaitWrite" (PVar "fd") PWild)) (EVar "fd"))
(DFunDef false "pollFd" (PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "pollInterest" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Int")))
(DFunDef false "pollInterest" ((PCon "WaitRead" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "pollInterest" ((PCon "WaitWrite" PWild PWild)) (ELit (LInt 2)))
(DFunDef false "pollInterest" (PWild) (ELit (LInt 0)))
