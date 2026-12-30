# META
source_lines=1884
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

   `scope` owns the tasks started through its handle, with the operations
   of `async.scope`: it ends only when they have, and cancelling it cancels
   them. `race` runs several tasks for the value of the first to finish.

   `timeout` runs a task for at most a duration, and `until` runs one
   until a wait is satisfied. A task they end early is cancelled, and with
   it the tasks of the scopes it opened and those it started with `spawn`:
   each stops where it next waits or yields, and the code after that point
   does not run. `bracket` and `finally` hold
   what has to happen either way, such as closing a connection, and
   `onCancel` what has to be undone only then. A task cannot tell that it
   is being cancelled, and cannot go on afterwards: one that should be
   asked to stop and decide for itself takes a token of
   `async.cancel_token` instead.

   `run` returns once the program and every task it spawned have
   finished, and performs the program's own row `e` and nothing wider. A
   program with a `main : Async e Unit` is run through `runMain`
   automatically. The `net_async`, `process_async` and `stdio_async`
   modules do input and output on top of this one, and `async.deadline`,
   `async.cancel_token`, `async.channel` and `async.task` hold deadlines,
   tokens that ask a task to stop, channels between tasks, and waits for a
   spawned task. -}

-- async.mdk — Medaka's cooperative-concurrency layer: the `Async` type, its
-- deferred instances, and the scheduler that drives them.
--
-- ASYNC-DESIGN.md (archive/design) locked the type and the contract:
-- `Async e a` is a value-level description of deferred work; tasks interleave
-- between their steps, on one OS thread, with no observable parallelism.
-- Errors ride `Result` inside `Async`; there is no rejected-promise channel and
-- `panic` still aborts the process.  docs/design/ASYNC-RUNTIME-DESIGN.md adds
-- the runtime behind that contract: a single-threaded scheduler with a run
-- queue and a park table, driven by `run`.  Its amendment M5 is the contract
-- of cancellation: a cancelled task ends at its next wait, its finalizers
-- run, and nothing inside it catches the cancellation.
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
import heap as H
import list.{replicate, reverse, sortBy}
import time.duration.{Duration, hours, millis, toMillis}
import time.instant.{Instant}

-- Reading "now" and sleeping for a number of milliseconds, both performed in
-- the row of the code that built the deadline.
data Timer (e : Effect) = Timer (Unit -> <e> Instant) (Int -> <e> Unit)

-- Waiting for readiness over a set of descriptors that the runtime holds, and
-- ending such a set, both performed in the row of the code that built the
-- descriptor wait.  `ioWatch` in `stdlib/runtime.mdk` describes the first.
data Poller (e : Effect) =
  Poller (Int -> Array Int -> Int -> <e> Result String (Array Int)) (Int -> <e> Unit)

-- A descriptor or deadline wait carries the capability its builder already
-- performs.  That is what keeps the driver's row down to the program's own:
-- the clock read, the sleep and the poll all happen through a parked wait,
-- never through an extern the scheduler names itself.

{- | Something a parked task waits for: a descriptor becoming readable or
   writable, a moment passing, or an event or a flag being set.

   Build one with `waitRead`, `waitWrite`, `waitAt`, `waitEvent`, `waitFlag`
   or `waitAnyFlag`, and park on a list of them with `awaitAny`. The row `e`
   holds the effects the wait itself needs, which is `Clock` for a
   descriptor or a moment and nothing for an event or a flag. -}
export data Wait (e : Effect) =
  | WaitRead Int (Poller e)
  | WaitWrite Int (Poller e)
  | WaitUntil Instant (Timer e)
  | WaitFlags (List (Ref Bool))
  | WaitEvent Event

{- | A flag that is set once, for tasks to park on with `waitEvent`.

   An event starts unset, and once `setEventInPlace` has set it, it stays
   set. The scheduler looks at a `waitFlag` in every round, whether or not
   the flag has changed. It does not look at an event again until the event
   is set, so any number of tasks can park on events while others run.

   `childEvent` makes an event that is also set when its parent is. -}
export data Event = Event (Ref Bool) (Ref Watching) Lineage

-- What hears of an event: a parked task, with whether it is still parked and
-- what to do when the event is set, or a child event.
data Watcher = WatchTask (Ref Bool) (Unit -> Unit) | WatchChild Event

-- The watchers of an event, and how many more may join before those that wait
-- no longer are dropped.  A task that wakes for another reason is not taken off
-- the list at once, so a long-lived event would otherwise gather every task
-- that ever parked on it.
data Watching = Watching Int (List Watcher)

-- A child holds its parent, and whether the parent's watchers name it.  They do
-- only while a task waits on the child or a descendant of it, so an event that
-- lives as long as the program does not grow with each child made from it.  A
-- parent whose watchers name a child is itself named by its own parent, so an
-- event that is named needs no look at its ancestors.
data Lineage = Root | ChildOf Event (Ref Bool)

{- | A task: work that produces an `a` and performs `<e>` when it is run.

   A value of this type does nothing by being built. `run` runs it, and
   a `defer` block or `deferThen` sequences one after another. -}
export data Async (e : Effect) a =
  | Done a
  | Suspend (Unit -> <e> Async e a)
  | Await (List (Wait e)) (Unit -> <e> Async e a)
  | Spawn (Async e Unit) (Unit -> <e> Async e a)
  | Then (Ctx e -> (a -> <e> Step e) -> <e> Step e)

-- What a task does next, together with everything after it.  A `Next` is one
-- step, and other tasks run between two of them.
data Step (e : Effect) =
  | Stop
  | Next (Unit -> <e> Step e)
  | Park (List (Wait e)) (Unit -> <e> Step e)
  | Fork (Step e) (Unit -> <e> Step e)

-- What a task is handed as it runs.
--
-- - `stop`: what cancels the task, or `None` for a task nothing can cancel: the
--   program itself, and a finalizer.
-- - `region`: where the tasks it spawns belong, or `None` outside every region.
-- - `abort`: what the task does in place of waiting once it is cancelled.  Each
--   `bracket` and each region puts its own in front of the one it found, so
--   calling it unwinds them innermost first.
data Ctx (e : Effect) = {
  stop : Option Event,
  region : Option Region,
  abort : Unit -> <e> Step e,
}

-- The tasks spawned inside a `timeout` or an `until`: the event that cancels
-- them, how many are still running, the event their owner waits on for that
-- number to reach zero, made when it starts to wait, and whether one of them
-- was cancelled before it finished.  Those spawned under `shield` or by a
-- finalizer are counted with the rest and have no event: the region waits for
-- them and does not cancel them.
data Region = Region (Option Event) (Ref Int) (Ref (Option Event)) (Ref Bool)

-- The steps of `task`, continued by `next` on its value.  A `Then` is given its
-- continuation instead of being wrapped in it, so a step costs the same however
-- many binds surround it.
--
-- Every call is made while the program runs, from `run` or from a step, never
-- where a task is built: `forked` reads and writes the state of the run it is
-- called in, and `next` may take the first step of a finalizer, which is why
-- it performs the task's row and does not only answer a step.
steps : Async e a -> Ctx e -> (a -> <e> Step e) -> <e> Step e
-- The context and the continuation are arguments and not closed over: a
-- where-local loop builds a closure at every bind, which cost a loop of 8
-- million binds 14% more instructions (5.05 to 5.74 billion).
-- lint-disable-next-line rule-threaded-invariant
steps (Done a) _ next = next a
steps (Then task) ctx next = task ctx next
steps (Suspend t) ctx next = Next (u => steps (t u) ctx next)
steps (Await ws t) ctx next = parkIn ctx ws (u => steps (t u) ctx next)
steps (Spawn c t) ctx next = Fork (forked ctx c) (u => steps (t u) ctx next)

-- The context of a task nothing can cancel.
freeCtx : Unit -> Ctx e
freeCtx _ = Ctx { stop = None, region = None, abort = _ => Stop }

-- `ctx` for a finalizer or a shielded task: it runs to its end whatever was
-- cancelled, and so do the tasks it spawns, which it may be waiting for.
calm : Ctx e -> Ctx e
calm ctx =
  Ctx { stop = None, region = map unstoppable ctx.region, abort = _ => Stop }

unstoppable : Region -> Region
unstoppable (Region _ live idle cut) = Region None live idle cut

isCancelled : Ctx e -> Bool
isCancelled ctx = match ctx.stop
  None => False
  Some stop => isEventSet stop

-- A wait.  The task parks on the cancelling event as on any other of its
-- waits, and decides when it wakes: a task already cancelled parks all the
-- same, and wakes with the next look.
--
-- A cancelled task ends at its wake whatever else woke it.  A wait of its own
-- that is satisfied does not let it through: what satisfied it may be another
-- cancelled task that closed a channel or ended, which hands over nothing,
-- and a task let through would take that for the ordinary end of its wait.
-- An operation that another task serves by handing it something waits with
-- `awaitHandOff`, which knows whether that happened.
parkIn : Ctx e -> List (Wait e) -> (Unit -> <e> Step e) -> Step e
parkIn ctx ws k = match ctx.stop
  None => Park ws k
  Some stop => Park (WaitEvent stop :: ws) (u =>
    if isEventSet stop then ctx.abort () else k u)

-- `Suspend t` for a task that has not been cancelled by the time `t` is
-- called.  The test is made in the step that calls `t`, not in the one
-- before it: the other tasks take a turn between the two, and one of them
-- may be a finalizer of the same cancellation.  A task that looked at what
-- it waits for after that turn would take what the cancellation did, a
-- channel closed or a token cancelled, for the answer to its operation.
-- It takes the steps of `Suspend t`, whether or not the task is cancelled.
unlessCancelled : (Unit -> <e> Async e a) -> Async e a
unlessCancelled t = Then (ctx next => Next (u =>
  if isCancelled ctx then ctx.abort () else steps (t u) ctx next))

-- The first steps of a spawned task.  Inside a region the task is counted, and
-- is cancelled with the region; outside every region nothing cancels it.
forked : Ctx e -> Async e Unit -> <e> Step e
forked ctx task = match ctx.region
  None => steps task (freeCtx ()) (_ => Stop)
  Some region => forkedIn region (Some region) task

-- The first steps of a task of `region`: it is counted, and is cancelled by
-- the region's event.  The tasks it starts with `spawn` belong to `inner`.
forkedIn : Region -> Option Region -> Async e Unit -> <e> Step e
forkedIn region inner task =
  let (Region stop live _ _) = region
  live := !live + 1
  steps
    task
    Ctx { stop = stop, region = inner, abort = _ => cutShort region }
    (_ => left region)

-- A task of a region is over: its owner, if it waits for the last, wakes.
left : Region -> Step e
left (Region _ live idle _) =
  live := !live - 1
  if !live == 0 then wakeIdle idle
  Stop

-- A task of a region was cancelled before it finished, so the region did not
-- do all it was asked and has no value to answer.
cutShort : Region -> Step e
cutShort region =
  let (Region _ _ _ cut) = region
  cut := True
  left region

wasCut : Region -> Bool
wasCut (Region _ _ _ cut) = !cut

wakeIdle : Ref (Option Event) -> Unit
wakeIdle idle = match !idle
  None => ()
  Some drained => setEventInPlace drained

-- How many tasks of the region are still running.
running : Region -> Int
running (Region _ live _ _) = !live

-- | A handle to a task started with `spawnTask`. `await` reads its value.
export data Task a = Task Event (Ref (Option a))

-- The interface instances are the DEFERRED family (core.mdk `Deferred*`):
-- the instance head is the bare constructor `Async : Effect -> Type -> Type`,
-- and the effect of a callback rides the INDEX, not the method's arrow.  Every
-- arm STORES its callback under a thunk — an eager `Done (f a)` would perform
-- the callback's row at construction, from a call typed pure, and is rejected
-- (`T-EFFECT-INDEX-EAGER`).  So a map or a bind is a step of its own, even on a
-- value that is `Done`, and the order in which tasks interleave rests on that.
export impl DeferredMappable Async where
  deferMap f task =
    Then (ctx next => steps task ctx (a => Next (u => next (f a))))

export impl DeferredApplicative Async where
  deferPure a = Done a
  deferAp mf ma = deferThen mf (f => deferMap f ma)

export impl DeferredThenable Async where
  deferThen task k =
    Then (ctx next => steps task ctx (a => Next (u => steps (k a) ctx next)))

{- | A task that calls `act` and finishes with its result.

   The call happens when the task runs, not when `liftIO` is applied, and
   the task takes its row from `act`: `liftIO (u => putStrLn "hi")` is an
   `Async <Stdout> Unit`, and a pure `act` gives an `Async <> a`. -}
export
liftIO : (Unit -> <e> a) -> Async e a
liftIO act = Suspend (u => Done (act u))

{- | Lets the other runnable tasks take a turn, then continues.

   With no other task to run, it does nothing. A task that has been
   cancelled ends here, as it does where it waits. -}
export
yield : Async e Unit
yield = Then (ctx next => Next (u =>
  if isCancelled ctx then ctx.abort () else next ()))

{- | Parks the task for `d`, letting other tasks run meanwhile.

   It reads the clock, so the task's row includes `Clock`. -}
export
sleep : Duration -> Async <Clock | e> Unit
sleep d = Suspend (u => sleepFrom (Instant.now ()) d)

sleepFrom : Instant -> Duration -> Async <Clock | e> Unit
sleepFrom now d = Await [waitAt (Instant.shift d now)] (u => Done ())

{- | Starts `child` as a task of its own and continues at once.

   `run` returns only after every spawned task has finished. A task
   spawned inside a `timeout` or an `until` belongs to it: it is cancelled
   with it, and the `timeout` or `until` answers only after the task has
   ended. -}
export
spawn : Async e Unit -> Async e Unit
spawn child = Spawn child (u => Done ())

{- | Starts `act` as a task of its own and returns a handle to its value.

   Pass the handle to `await` to read the value once the task finishes. The
   task belongs to the `timeout` or `until` it is spawned inside, as one
   started with `spawn` does. -}
export
spawnTask : Async e a -> Async e (Task a)
spawnTask act = Suspend (u => spawnWith (newEvent ()) (Ref None) act)

spawnWith : Event -> Ref (Option a) -> Async e a -> Async e (Task a)
spawnWith done cell act =
  Spawn (tracked done cell act) (u => Done (Task done cell))

-- `act` as the task behind a `Task`: its value goes to `cell`, and `done` is
-- set when it has finished or been cancelled.
tracked : Event -> Ref (Option a) -> Async e a -> Async e Unit
tracked done cell act =
  undoing
    (_ => setEventInPlace done)
    (deferThen act (a => Suspend (u => finish done cell a)))

finish : Event -> Ref (Option a) -> a -> Async e Unit
finish done cell a =
  cell := Some a
  setEventInPlace done
  Done ()

{- | Parks the task until any one of `waits` is satisfied.

   It does not say which one, and a task can wake with none of them
   satisfied, so check again after waking and park again when the work
   still cannot proceed. Waiting on a descriptor together with a deadline
   is how an operation gives up after a time limit.

   A cancelled task ends here, whether or not one of `waits` is satisfied
   by then. Look at what the task waited for with `attempt` after the wake,
   not with `liftIO`: the other tasks take a turn between the wake and the
   look. An operation that another task completes by handing it something
   waits with `awaitHandOff` instead. -}
export
awaitAny : List (Wait e) -> Async e Unit
awaitAny waits = Await waits (u => Done ())

{- | Parks the task until any one of `waits` is satisfied and then calls
   `settle`, for an operation that another task completes by handing it
   something that is lost unless the task goes on, such as a value put in
   its slot.

   `served` says whether that has happened, and `settle` gives what the
   operation knows once it has woken. A cancelled task that has not been
   served ends at the wake, or before `settle` is called if it is cancelled
   between the two. One that has been served goes on: its operation has
   taken place, whoever served it has gone on as if it had, and so the task
   answers, to end where its next operation begins. A wait that ended for
   any other reason, such as a deadline or a closed channel, does not let a
   cancelled task go on.

   Make the first look of the operation with `attempt`, so that a cancelled
   task does not join the line at all, and leave the line with `onCancel`.
   What the task can give back, as a permit can be passed to the next task
   that waits, needs no such wait: wait with `awaitAny` and give it back in
   `onCancel`.

   > let slot = Ref (Some 7) in let turn = newEvent () in let _ = setEventInPlace turn in run (awaitHandOff (_ => isSome !slot) [waitEvent turn] (_ => !slot))
   Some 7 -}
export
awaitHandOff : (Unit -> Bool) -> List (Wait e) -> (Unit -> <e> a) -> Async e a
awaitHandOff served waits settle = deferThen (handOffWake
  served
  waits) (_ => Then (ctx next => Next (u =>
  if unserved ctx served then ctx.abort () else next (settle u))))

-- The wait of a hand-off: a cancelled task ends at the wake unless it has
-- been served.
handOffWake : (Unit -> Bool) -> List (Wait e) -> Async e Unit
handOffWake served waits = Then (ctx next => match ctx.stop
  None => Park waits (u => next ())
  Some stop => Park (WaitEvent stop :: waits) (u =>
    if unserved ctx served then ctx.abort () else next ()))

unserved : Ctx e -> (Unit -> Bool) -> Bool
unserved ctx served = isCancelled ctx && not (served ())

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
systemPoller =
  Poller
    (set changes timeout => ioWatch set changes timeout)
    (set => ioWatchEnd set)

{- | A wait for `flag` to become `True`, for `awaitAny`.

   Another task sets the flag by writing to it. The wait performs no effect
   of its own, so it fits any row. The scheduler reads the flag in every
   round until the task wakes: with many tasks parked, wait for an `Event`
   instead. -}
export
waitFlag : Ref Bool -> Wait e
waitFlag flag = WaitFlags [flag]

{- | A wait for any one of `flags` to become `True`, for `awaitAny`.

   With no flags the wait is never satisfied. -}
export
waitAnyFlag : List (Ref Bool) -> Wait e
waitAnyFlag flags = WaitFlags flags

-- # Events

{- | A new event, not set.

   > isEventSet (newEvent ())
   False -}
export
newEvent : Unit -> Event
newEvent _ = Event (Ref False) (Ref (Watching watchersKept [])) Root

{- | A new event that is set when `parent` is set, or on its own.

   Setting the child leaves the parent as it was.

   > let parent = newEvent () in let child = childEvent parent in let _ = setEventInPlace child in (isEventSet parent, isEventSet child)
   (False, True)
   > let parent = newEvent () in let child = childEvent parent in let _ = setEventInPlace parent in (isEventSet parent, isEventSet child)
   (True, True) -}
export
childEvent : Event -> Event
childEvent parent =
  Event
    (Ref False)
    (Ref (Watching watchersKept []))
    (ChildOf parent (Ref False))

{- | Whether the event has been set, as of when the call is evaluated. -}
export
isEventSet : Event -> Bool
isEventSet (Event set _ Root) = !set
isEventSet (Event set _ (ChildOf parent named)) =
  !set || not !named && isEventSet parent

{- | Sets the event, and with it every child made from it.

   Every task parked on one of them wakes. Setting an event that is set
   does nothing. -}
export
setEventInPlace : Event -> Unit
setEventInPlace event = setEach [event]

-- Sets the events of the list and those below them.  The children still to set
-- are a list and not a recursion, since a chain of them can be long.
setEach : List Event -> Unit
setEach [] = ()
setEach ((Event set watching _) :: rest) =
  if !set then
    setEach rest
  else
    let (Watching _ watchers) = !watching
    set := True
    watching := Watching watchersKept []
    setEach (tell rest watchers)

-- Tells the parked tasks of a list of watchers, and puts the child events in
-- front of `events`.
tell : List Event -> List Watcher -> List Event
tell events [] = events
tell events ((WatchTask live wake) :: rest) =
  let _ = if !live then wake ()
  tell events rest
tell events ((WatchChild child) :: rest) = tell (child :: events) rest

{- | A wait for `event` to be set, for `awaitAny`.

   The wait performs no effect of its own, so it fits any row.

   > let event = newEvent () in run (deferThen (spawn (liftIO (_ => setEventInPlace event))) (_ => deferThen (awaitAny [waitEvent event]) (_ => liftIO (_ => isEventSet event))))
   True -}
export
waitEvent : Event -> Wait e
waitEvent event = WaitEvent event

-- The least number of watchers an event keeps without looking for those that
-- wait no longer.
watchersKept : Int
watchersKept = 8

-- Adds a watcher to an event that is not set, naming the event to its parent
-- when no other watcher had.
watch : Event -> Watcher -> Unit
watch event watcher =
  let (Event _ watching lineage) = event
  watching := joined !watching watcher
  match lineage
    ChildOf parent named if not !named =>
      named := True
      watch parent (WatchChild event)
    _ => ()

joined : Watching -> Watcher -> Watching
joined (Watching room watchers) watcher =
  if room > 0 then
    Watching (room - 1) (watcher :: watchers)
  else
    let kept = filter stillWaits watchers
    Watching (max watchersKept (length kept)) (watcher :: kept)

stillWaits : Watcher -> Bool
stillWaits (WatchTask live _) = !live
stillWaits (WatchChild child) = anyWaits [child]

-- Whether a task waits on the first event of `path` or below it.  The rest of
-- the path leads from there up to the event asked about, each the first watcher
-- of the next.  An event found to have no such task is taken off its parent's
-- watchers, so that a list is walked once for each watcher that joined it.
anyWaits : List Event -> Bool
anyWaits [] = False
anyWaits (path@((Event _ watching lineage) :: above)) = match !watching
  Watching _ [] =>
    forget lineage
    dropFirst above
    anyWaits above
  Watching room (first :: rest) => match first
    WatchChild child => anyWaits (child :: path)
    WatchTask live _ =>
      if !live then
        True
      else
        watching := Watching room rest
        anyWaits path

forget : Lineage -> Unit
forget Root = ()
forget (ChildOf _ named) = named := False

dropFirst : List Event -> Unit
dropFirst [] = ()
dropFirst ((Event _ watching _) :: _) = match !watching
  Watching _ [] => ()
  Watching room (_ :: rest) => watching := Watching room rest

{- | A wait for the clock to reach `instant`, for `awaitAny`.

   It reads the clock, so its row includes `Clock`. A moment that has
   already passed is satisfied at once. -}
export
waitAt : Instant -> Wait <Clock | e>
waitAt instant =
  WaitUntil instant (Timer (u => Instant.now ()) (ms => sleepMs ms))

{- | The value of a spawned task, parking until the task has finished.

   Awaiting a task that has already finished continues at once. A task that
   was cancelled has no value: awaiting one is a mistake in the program and
   panics. A task cancelled with the one it awaits does not get that far: it
   ends here, as at any other wait. Code under `shield` or in a finalizer
   is not cancelled, so there `await` panics on a task that was. `Task.join`
   of `async.task` answers `None` for a cancelled task instead. -}
export
await : Task a -> Async e a
await t = checkpoint (Await [waitTask t] (u => awaitResume t))

taskDone : Task a -> Event
taskDone (Task done _) = done

{- | A wait for a spawned task to finish, for `awaitAny`.

   Use it to wait for a task together with something else, and read the
   value afterwards with `finished`. -}
export
waitTask : Task a -> Wait e
waitTask t = waitEvent (taskDone t)

{- | The value of a spawned task that has finished, or `None` while it is
   still running. It does not park. -}
export
finished : Task a -> Option a
finished (Task _ cell) = !cell

awaitResume : Task a -> Async e a
awaitResume (Task done cell) = match !cell
  Some a => Done a
  None => if isEventSet done then awaitedCancelled else await (Task done cell)

-- The awaited task was cancelled, and the task that awaits it was not: one
-- cancelled with it ended at its wait (`parkIn`).
awaitedCancelled : Async e a
awaitedCancelled = Then (_ _ =>
  panic
    "async: `await` on a task that was cancelled; `Task.join` answers `None` for such a task")

{- | Whether the task was cancelled before it finished.

   A task is cancelled when the scope it belongs to is, or, for one
   started with `spawnTask`, the `timeout` or `until` around it. `finished`
   answers `None` for such a task, as it does for one still
   running. -}
export
wasCancelled : Task a -> Bool
wasCancelled (Task done cell) = isEventSet done && isNone !cell

{- | Runs every task in the list and collects their values in input order.

   The tasks take turns with each other, and the result arrives once all of
   them have finished. -}
export
concurrent : List (Async e a) -> Async e (List a)
concurrent asyncs =
  scope (owner => deferThen (spawnAll owner asyncs) (ts => awaitAll [] ts))

-- Both loops carry an accumulator and recurse in tail position, so a list of
-- N tasks costs N steps — a `deferMap` around each recursive call would nest N
-- deep and cost N steps per step.
spawnAll : Scope -> List (Async e a) -> Async e (List (Task a))
spawnAll owner asyncs = go [] asyncs
  where
    go acc [] = Done (reverse acc)
    go acc (a :: rest) =
      deferThen (spawnTaskIn owner a) (t => go (t :: acc) rest)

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
concurrentAtMost _ [] = checkpoint (Done [])
concurrentAtMost limit asyncs =
  checkpoint (Suspend (u => startPool limit asyncs))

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
-- queue is a long loop and not a deep stack.  A cancelled worker takes no
-- other job: one whose job was shielded, or never waited, would otherwise go
-- through the rest of the queue.
workerLoop : Ref (List (Async e a, Ref (Option a))) -> Async e Unit
workerLoop queue = unlessCancelled (u => workerStep queue)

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
export data Semaphore = Semaphore (Ref Int) (Ref (D.Deque Event)) (Ref Int)

{- | A semaphore with `n` permits, made when the program runs.

   An `n` below 1 is taken as 1. One `Async` value run twice makes a new
   semaphore each time, so two runs do not share permits.

   > run (deferThen (newSemaphore 2) (sem => withPermit sem (deferPure "in")))
   "in" -}
export
newSemaphore : Int -> Async e Semaphore
newSemaphore n = Suspend (u => Done (freshSemaphore (max 1 n)))

freshSemaphore : Int -> Semaphore
freshSemaphore n = Semaphore (Ref n) (Ref (D.fromList [])) (Ref 0)

{- | Runs `task` once a permit of `sem` is free, and answers its value.

   The task waits until it holds a permit, so at most as many tasks as the
   semaphore has permits are inside `withPermit` at once. The permit goes
   back when `task` finishes. Tasks that wait are served in the order they
   began to wait, and a permit given back while tasks wait goes to the first
   of them, so a task arriving at that moment does not overtake it.

   A task cancelled while it waits takes no permit: one passed to it as
   it is cancelled goes on to the next task that waits.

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
withPermit sem task = deferThen (acquirePermit sem) (_ => deferThen (undoing
  (_ => givePermit sem)
  task) (a => Suspend (u => releasePermit sem a)))

acquirePermit : Semaphore -> Async e Unit
acquirePermit sem = unlessCancelled (u => takePermit sem)

-- With a permit free the task takes it and goes on.  Otherwise it queues an
-- event of its own and parks on it; `givePermit` sets the event of the first
-- queued task and does not bump the count, so the permit passes to that task
-- and a newcomer finds the count still at zero.
--
-- A task cancelled while it is queued ends at its wake, and `giveUpTurn`
-- settles its place in the line.
takePermit : Semaphore -> Async e Unit
takePermit sem =
  let (Semaphore free waiting _) = sem
  if !free > 0 then
    free := !free - 1
    Done ()
  else
    let turn = newEvent ()
    waiting := D.pushBack turn !waiting
    undoing (_ => giveUpTurn sem turn) (awaitAny [waitEvent turn])

-- The task queued with `turn` was cancelled.  If no giver has set its event
-- the task sets it, which is how `givePermit` knows to pass it over.  If one
-- has, the permit is the task's, and goes on to the next in the line: a
-- permit is not lost by that, as a value handed to a receiver would be, and
-- a task let through with it would begin the work the permit guards after it
-- was cancelled.
giveUpTurn : Semaphore -> Event -> Unit
giveUpTurn sem turn =
  if isEventSet turn then givePermit sem else leaveLine sem turn

-- Marks the task with `turn` as no longer waiting, and rebuilds the line once
-- half of it has given up: a permit held for long would otherwise keep every
-- task that stopped waiting for it.
leaveLine : Semaphore -> Event -> Unit
leaveLine (Semaphore _ waiting gaveUp) turn =
  setEventInPlace turn
  gaveUp := !gaveUp + 1
  if !gaveUp * 2 > D.size !waiting then
    waiting := D.fromList (filter (t => not (isEventSet t)) (toList !waiting))
    gaveUp := 0

releasePermit : Semaphore -> a -> Async e a
releasePermit sem a =
  givePermit sem
  Done a

-- Passes a permit to the first queued task that still waits, or back to the
-- count.
givePermit : Semaphore -> Unit
givePermit sem =
  let (Semaphore free waiting gaveUp) = sem
  match D.popFront !waiting
    None => free := !free + 1
    Some (turn, rest) =>
      waiting := rest
      if isEventSet turn then
        gaveUp := max 0 (!gaveUp - 1)
        givePermit sem
      else
        setEventInPlace turn

-- # Cancelling

{- | Ends the task here if it has been cancelled, and otherwise is `task`.

   Every operation of this module and of the modules built on it that can
   wait ends a cancelled task where it begins, whether or not it has to
   wait this time: with this, or with `attempt` when it begins by looking
   at what it waits for. Put a `checkpoint` in a loop that would otherwise
   reach no such operation, as a loop whose every wait is under `shield` or
   in a finalizer does not. It adds no step, and inside `shield` or a
   finalizer it does nothing.

   > run (checkpoint (deferPure 7))
   7 -}
export
checkpoint : Async e a -> Async e a
checkpoint task = Then (ctx next =>
  if isCancelled ctx then ctx.abort () else steps task ctx next)

{- | A task that calls `act` and finishes with its result, unless the task
   has been cancelled: then it ends here, and `act` is not called.

   It is `liftIO` for the call with which an operation looks at what it
   waits for: a queue, a socket, a flag that another task sets. The test of
   cancellation and the call are one step, so no other task runs between
   them. After `checkpoint`, a `liftIO` is called a turn of the scheduler
   later, and in that turn a finalizer of the same cancellation may close a
   channel or cancel a token. The task would take what its own cancellation
   did for the answer to its operation, and go on with it.

   Make each look of an operation that can wait with it: the first, and
   the one after every wake. It takes the steps of `liftIO`, and inside
   `shield` or a finalizer it is `liftIO`.

   > run (attempt (_ => 7))
   7 -}
export
attempt : (Unit -> <e> a) -> Async e a
attempt act = unlessCancelled (u => Done (act u))

-- `task` with `undo` run at once if the task is cancelled inside it.  It adds
-- no step, so wrapping a task in it leaves the order of the program's steps as
-- it was.
undoing : (Unit -> <e> Unit) -> Async e a -> Async e a
undoing undo task = Then (ctx next =>
  steps task { ctx | abort = _ => undoThen undo ctx.abort } next)

undoThen : (Unit -> <e> Unit) -> (Unit -> <e> Step e) -> <e> Step e
undoThen undo abort =
  undo ()
  abort ()

{- | Runs `task` until `trigger` is satisfied.

   Once the trigger is satisfied, the task is cancelled, and with it the
   tasks of the scopes opened inside and those started inside with `spawn`.
   The answer is `None` when one of them was cut short by that, and comes
   after the last of them has ended. It is `Some` with the task's value
   when all of them ran to their end. A task that a scope inside cancelled
   itself, with `Scope.cancel` or as the loser of a `race`, does not make
   the answer `None`. A task started inside through a `Scope` from outside
   belongs to that scope, and not to the `until`.

   A cancelled task ends at the next operation that can wait: a `sleep`, an
   `await`, a `withPermit`, a `concurrent`, a `timeout` or an `until`, a
   channel or socket operation, or at a `yield`. It ends there whether or
   not the operation has to wait this time, and the code after that point
   does not run. A task that is running when it is cancelled goes on until
   then. A task cancelled while it waits inside such an operation ends when
   it wakes, and the operation has not happened. There is one exception. A
   send on a channel whose value a receiver took and a receive that a
   sender handed a value have happened, though the task has not woken yet:
   such an operation completes, and the task ends at the next one. So a
   value that another task hands over is not lost, and a send that is cut
   short has not sent. A permit passed to a task that was cancelled while
   it waited for one is not kept: it goes on to the next task that waits.
   Nothing else lets a cancelled task past a wait: not a channel that
   closed, nor a task it awaits that ended. What has to happen either way
   belongs in `bracket` or `finally`. Nothing in the task can observe the
   cancellation or go on after it.

   An `until` that has its value answers it, though the task around it was
   cancelled meanwhile; that task then ends at its next operation.

   The cancellation arrives a turn of the scheduler after the trigger is
   satisfied. A task that is running then may begin one more operation
   first, and so may the task of an `until` whose trigger was satisfied
   before it began.

   > let stop = newEvent () in run (until (waitEvent stop) (deferPure 7))
   Some 7
   > let stop = newEvent () in let never = newEvent () in run (deferThen (liftIO (_ => setEventInPlace stop)) (_ => until (waitEvent stop) (deferThen (awaitAny [waitEvent never]) (_ => deferPure 7))))
   None -}
export
until : Wait e -> Async e a -> Async e (Option a)
until trigger task = Then (ctx next =>
  if isCancelled ctx then ctx.abort () else enterRegion trigger task ctx next)

{- | Runs `task` for at most `d`.

   The answer is `None` when the time ran out first; the task has then
   been cancelled, and with it what `until` says is cancelled with a task.

   > run (timeout (millis 50) (deferPure 7))
   Some 7
   > run (timeout (millis 5) (deferThen (sleep (hours 1)) (_ => deferPure 7)))
   None -}
export
timeout : Duration -> Async <Clock | e> a -> Async <Clock | e> (Option a)
timeout d task =
  Suspend (u => until (waitAt (Instant.shift d (Instant.now ()))) task)

-- A region as the task that opened it holds it: the context around it, the
-- event that cancels it, the event that tells its watcher it has ended, the
-- tasks spawned inside, and what follows its answer.
data Open (e : Effect) a = {
  around : Ctx e,
  stop : Event,
  over : Event,
  tasks : Region,
  next : Option a -> <e> Step e,
}

-- A region is a watcher and a body.  The watcher parks on the trigger and on
-- `over`, and cancels the region when it wakes with the region still open: the
-- scheduler wakes a task only for a wait of its own that is satisfied.  The
-- body runs under the region's event, which is a child of the event that
-- cancels the task around it, so cancelling that one cancels this one too.
enterRegion : Wait e ->
  Async e a ->
  Ctx e ->
  (Option a -> <e> Step e) ->
  <e> Step e
enterRegion trigger task ctx next =
  let stop = eventUnder ctx
  let tasks = Region (Some stop) (Ref 0) (Ref None) (Ref False)
  let region = Open {
    around = ctx,
    stop = stop,
    over = newEvent (),
    tasks = tasks,
    next = next,
  }
  let inner = Ctx {
    stop = Some stop,
    region = Some tasks,
    abort = _ => leaveRegion region,
  }
  Fork (Park
    [trigger, WaitEvent region.over]
    (u => cancelUnlessOver region)) (u => steps task inner (a => Next (u2 =>
    endRegion region a)))

-- A new event that is set when the task of `ctx` is cancelled, or on its own.
eventUnder : Ctx e -> Event
eventUnder ctx = match ctx.stop
  None => newEvent ()
  Some parent => childEvent parent

cancelUnlessOver : Open e a -> Step e
cancelUnlessOver region =
  if isEventSet region.over then () else setEventInPlace region.stop
  Stop

-- The body has its value.  The region answers once the tasks spawned inside
-- have ended too: with the value when each of them finished, and as a
-- cancelled region when one was cut short.  The wait for them is not a place
-- where the task is cancelled: a region that is cancelled meanwhile cancels
-- them, which ends the wait.
endRegion : Open e a -> a -> <e> Step e
endRegion region a =
  if running region.tasks == 0 then
    answerRegion region a
  else
    Park [WaitEvent (drained region.tasks)] (u => answerRegion region a)

answerRegion : Open e a -> a -> <e> Step e
answerRegion region a =
  if wasCut region.tasks then
    closeRegion region
  else
    setEventInPlace region.over
    region.next (Some a)

-- Leaves a cancelled region: once the tasks spawned inside have ended, the
-- region answers `None`, or the task goes on unwinding when the task around
-- the region is cancelled too.  The wait for those tasks is not itself
-- cancelled.  It ends when they do: each is cancelled, or is shielded and runs
-- to its end.
leaveRegion : Open e a -> <e> Step e
leaveRegion region =
  if running region.tasks == 0 then
    closeRegion region
  else
    Park [WaitEvent (drained region.tasks)] (u => closeRegion region)

closeRegion : Open e a -> <e> Step e
closeRegion region =
  setEventInPlace region.over
  if isCancelled region.around then region.around.abort () else region.next None

-- The event set when the last task of the region ends, made on first use.
-- One that is set already was for the last task of an earlier time, and a new
-- one takes its place.
drained : Region -> Event
drained (Region _ _ idle _) = match !idle
  Some event if not (isEventSet event) => event
  _ =>
    let event = newEvent ()
    idle := Some event
    event

-- # Scopes

{- | The owner of the tasks spawned through it. `scope` makes one and hands
   it to its body.

   The operations on it are in `async.scope`: `Scope.spawn`,
   `Scope.spawnTask`, `Scope.cancel` and `Scope.join`. -}
export data Scope = Scope Region (Option Region) (Ref Bool) (Ref Bool)

{- | Runs `body` with a scope, and answers its value once every task spawned
   through the scope has ended.

   A task started with `Scope.spawn` or `Scope.spawnTask` of `async.scope`
   belongs to the scope. It is cancelled when the task that opened the scope
   is, or by `Scope.cancel`, and the scope does not end before it has. The
   body is not cancelled by `Scope.cancel`, and a body that has finished
   waits for the tasks that are still running. A scope is an operation that
   can wait, so a cancelled task ends where one begins.

   When the task that opened the scope is cancelled after the body has its
   value, while the scope waits for its tasks, the scope still answers the
   value if every task ran to its end or was cancelled by the scope itself.
   It does not answer if that cancellation cut one of them short.

   A task that a task of the scope starts with the bare `spawn` is not the
   scope's. It belongs where one started by the opener of the scope would,
   and may still be running when the scope has answered.

   Spawning through a scope that has ended is a mistake in the program and
   panics.

   > run (scope (owner => deferThen (spawnTaskIn owner (deferPure 7)) await))
   7 -}
export
scope : (Scope -> Async e a) -> Async e a
scope body = Then (ctx next =>
  if isCancelled ctx then ctx.abort () else openScope body ctx next)

-- The body runs as the task that opened the scope, under the context it
-- found: nothing a scope does cancels its body.  The tasks of the scope run
-- under an event of their own, a child of the one that cancels the body.
openScope : (Scope -> Async e a) -> Ctx e -> (a -> <e> Step e) -> <e> Step e
openScope body ctx next =
  let tasks = Region (Some (eventUnder ctx)) (Ref 0) (Ref None) (Ref False)
  let owner = Scope tasks ctx.region (Ref True) (Ref False)
  steps
    (body owner)
    { ctx | abort = _ => leaveScope owner ctx }
    (a => whenEmpty owner (_ => endScope owner ctx next a))

-- The body has its value and the tasks have ended.  Tasks that the scope
-- cancelled itself are its own affair, whatever becomes of the opener while
-- they unwind: the scope did what its body asked.  Tasks cut short by the
-- cancellation of the opener mean it did not, and the opener, which is
-- cancelled, ends here.
endScope : Scope -> Ctx e -> (a -> <e> Step e) -> a -> <e> Step e
endScope (Scope tasks _ _ dismissed) ctx next a =
  if isCancelled ctx && wasCut tasks && not !dismissed then
    ctx.abort ()
  else
    next a

-- The body was cancelled, and its tasks with it: their event is a child of
-- the one that cancels the body.  The task goes on unwinding when they have
-- ended.
leaveScope : Scope -> Ctx e -> <e> Step e
leaveScope owner ctx = whenEmpty owner ctx.abort

-- Goes on with `k` once no task of the scope is running, and closes the scope
-- then.  The wait is not a place where the task is cancelled: the tasks of a
-- scope whose opener is cancelled are cancelled with it, which ends the wait.
whenEmpty : Scope -> (Unit -> <e> Step e) -> <e> Step e
whenEmpty (Scope tasks _ open _) k = go ()
  where
    go _ =
      if running tasks == 0 then
        open := False
        k ()
      else
        Park [WaitEvent (drained tasks)] go

-- Cancels the tasks of the scope.  When nothing had cancelled them yet, the
-- scope has dismissed them itself, which `endScope` asks about: tasks that the
-- cancellation of the opener reached first were cut short by that.
stopTasks : Scope -> Unit
stopTasks (Scope (Region stop _ _ _) _ _ dismissed) = match stop
  Some event =>
    if not (isEventSet event) then dismissed := True
    setEventInPlace event
  None => ()

-- The first steps of a task of the scope.  Only what is spawned through the
-- scope is its own: a task that one of its tasks starts with `spawn` belongs
-- where one started by the scope's opener would.
enrolled : Scope -> Async e Unit -> <e> Step e
enrolled (Scope tasks around open _) task =
  if !open then
    forkedIn tasks around task
  else
    panic "async: a task was spawned through a scope that has ended"

{- | Starts `child` as a task of the scope and continues at once.

   It is `Scope.spawn` of `async.scope`, which says what belonging to a
   scope means. -}
export
spawnIn : Scope -> Async e Unit -> Async e Unit
spawnIn owner child =
  Then (_ next => Fork (enrolled owner child) (u => next ()))

{- | Starts `act` as a task of the scope and returns a handle to its value.

   It is `Scope.spawnTask` of `async.scope`. -}
export
spawnTaskIn : Scope -> Async e a -> Async e (Task a)
spawnTaskIn owner act = Then (_ next => Next (u => startTask owner act next))

startTask : Scope -> Async e a -> (Task a -> <e> Step e) -> <e> Step e
startTask owner act next =
  let done = newEvent ()
  let cell = Ref None
  Fork (enrolled owner (tracked done cell act)) (u => next (Task done cell))

{- | Cancels the tasks of the scope, and not its body.

   It is `Scope.cancel` of `async.scope`. -}
export
cancelScope : Scope -> Async e Unit
cancelScope owner = Suspend (u => Done (stopTasks owner))

{- | Waits until no task of the scope is running.

   It is `Scope.join` of `async.scope`. -}
export
joinScope : Scope -> Async e Unit
joinScope owner = deferThen (attempt (_ =>
  stillRunning owner)) (waiting => match waiting
  None => Done ()
  Some idle => deferThen (awaitAny [waitEvent idle]) (_ => joinScope owner))

-- What to wait on while a task of the scope is running.
stillRunning : Scope -> Option Event
stillRunning (Scope tasks _ _ _) =
  if running tasks == 0 then None else Some (drained tasks)

{- | Runs every task in the list and answers the value of the first to
   finish. The rest are cancelled.

   The answer comes after the cancelled tasks have ended. A task that
   finishes in the turns before its cancellation arrives has run to its
   end, and its value is dropped. Once a race has its first value and has
   cancelled the others, it answers though the task that began it is
   cancelled while they end. Cancelled in the turns before that, it does
   not answer, and the value is lost. What a task of the list starts with the bare `spawn` is not the
   race's and is not cancelled with the others: such a task starts its
   helpers through a scope it opens. The empty list gives `None` without
   starting anything.

   > run (race [deferPure 7])
   Some 7
   > run (race ([] : List (Async <> Int)))
   None -}
export
race : List (Async e a) -> Async e (Option a)
race [] = checkpoint (Done None)
race tasks =
  scope (owner => Suspend (u => startRace owner (Ref None) (newEvent ()) tasks))

-- The winner's cell and the event it sets are made when the race runs, so one
-- value run twice is two races.
startRace : Scope ->
  Ref (Option a) ->
  Event ->
  List (Async e a) ->
  Async e (Option a)
startRace owner won first tasks = deferThen (enter
  tasks) (_ => deferThen (awaitAny [
  waitEvent first,
]) (_ => deferThen (cancelScope owner) (_ => Suspend (u => Done !won))))
  where
    enter [] = Done ()
    enter (task :: rest) =
      deferThen (spawnIn owner (racer won first task)) (_ => enter rest)

racer : Ref (Option a) -> Event -> Async e a -> Async e Unit
racer won first task =
  deferThen task (a => Suspend (u => Done (claim won first a)))

-- The first to finish has the race; a later one finds it taken.
claim : Ref (Option a) -> Event -> a -> Unit
claim won first a =
  if isNone !won then
    won := Some a
    setEventInPlace first

{- | Runs `use` on what `acquire` answers, and `release` on it afterwards.

   `release` runs once: after `use` has finished, or when the task is
   cancelled inside `use`. It is not cancelled itself, nor are the tasks of
   a scope it opens or those it starts with `spawn`, and it may wait. A task
   it starts through a `Scope` from outside is that scope's, and is
   cancelled when that scope is. When the task is cancelled, the first step of
   `release` runs in that same turn, with no other task in between, so a
   release that only has to undo a registration does it in one `liftIO`
   step; a release around this one starts in the turn this one ends. A
   release that should not wait for long takes a `timeout` of its own.

   A task that `use` started with `spawnTask`, or through a scope it
   opened, is cancelled with it, so a `release` that waits for such a task
   reads it with `async.task.join`: `await` panics on a task that was
   cancelled.

   `acquire` can be cancelled like any other task, and `release` then does
   not run: an `acquire` that holds something across a wait releases it
   itself. No task runs between the end of `acquire` and the start of `use`.

   > let log = Ref [] in let note = (s => liftIO (_ => log := s :: !log)) in let _ = run (bracket (note "open") (_ => note "close") (_ => note "use")) in !log
   ["close", "use", "open"] -}
export
bracket : Async e r -> (r -> Async e Unit) -> (r -> Async e a) -> Async e a
bracket acquire release use = Then (ctx next => steps acquire ctx (r =>
  held ctx next (_ => release r) (use r)))

-- `release` is applied when it runs and not before `use` does: one that reads
-- what `use` wrote must see it.
held : Ctx e ->
  (a -> <e> Step e) ->
  (Unit -> Async e Unit) ->
  Async e a ->
  <e> Step e
held ctx next release use =
  steps
    use
    { ctx | abort = _ => unwind ctx (release ()) }
    (a => steps (release ()) (calm ctx) (_ => next a))

-- Runs a finalizer and goes on unwinding.  Its first step is taken here, not
-- handed back to the scheduler, so it runs before any other task does, and the
-- finalizer around it starts in the step this one ends in.
unwind : Ctx e -> Async e Unit -> <e> Step e
unwind ctx cleanup = stepTask (steps cleanup (calm ctx) (_ => ctx.abort ()))

{- | Runs `task`, and `cleanup` after it whether the task finished or was
   cancelled.

   `cleanup` runs as the release of a `bracket` does.

   > let log = Ref [] in let note = (s => liftIO (_ => log := s :: !log)) in let _ = run (finally (note "work") (note "cleanup")) in !log
   ["cleanup", "work"] -}
export
finally : Async e a -> Async e Unit -> Async e a
finally task cleanup = bracket (Done ()) (_ => cleanup) (_ => task)

{- | Runs `task`, and `cleanup` only if the task is cancelled before it
   finishes.

   `cleanup` runs as the release of a `bracket` does. Use it for what a
   task has set up and would have undone itself further on. -}
export
onCancel : Async e a -> Async e Unit -> Async e a
onCancel task cleanup =
  Then (ctx next => steps task { ctx | abort = _ => unwind ctx cleanup } next)

{- | Runs `task` to its end even if the task around it is cancelled
   meanwhile.

   The cancellation takes effect at the first operation that can wait
   after `task` has finished, and not at the end of `task` itself, so what
   follows a shielded step can use its value. A loop that does nothing but
   shielded work reaches no such operation and is never cancelled: give it
   a `checkpoint`. The tasks of a scope opened inside are shielded with it,
   and so are tasks started inside with `spawn`; a task started inside
   through a `Scope` from outside is that scope's, and is not. A shielded
   task that waits for long holds up the `timeout` or `until` that is
   trying to end, so shield only what must not be cut in two.

   A task spawned outside the shield may be cancelled while the shielded
   one runs, so read it with `async.task.join`: `await` panics on a task
   that was cancelled. -}
export
shield : Async e a -> Async e a
shield task = Then (ctx next => steps task (calm ctx) next)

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
  let main = steps (deferThen prog (a => Suspend (u =>
    storeResult cell a))) (freeCtx ()) (_ =>
    Stop)
  let sched = newScheduler main
  drive sched 1
  endWatching sched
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

-- A parked task: its place in the order tasks parked, whether it still is
-- parked, the user flags it waits for, the earliest moment it waits for, its
-- place among the tasks waiting on descriptors, or -1, and how it goes on.
data Parked (e : Effect) = {
  order : Int,
  live : Ref Bool,
  flags : List (Ref Bool),
  due : Option (Due e),
  slot : Ref Int,
  resume : Unit -> <e> Step e,
}

-- A moment some wait names, and the clock that wait carries.
data Due (e : Effect) = Due Instant (Timer e)

-- An entry of the timer heap.
data Alarm (e : Effect) = Alarm Instant (Timer e) (Parked e)

{- The state of one `run`.

   - `front`, `back` and `queued`: the run queue.  Tasks are popped from `front`
     and pushed onto `back`, newest first; when `front` runs dry, `back` is
     reversed into it.  `queued` is the length of both.
   - `parkings` counts every parking so far, and `parked` the tasks parked now.
   - `woken`: the tasks an event has woken since the last look, in any order.
   - `alarms`: the tasks that wait for a moment, soonest first.  A task woken by
     something else stays there until it is on top or `stale`, the number of
     those, is half of the heap.
   - `polled`: the tasks that wait on a `Ref`, newest first.  Nothing tells the
     scheduler that a `Ref` was written, so each round reads these.
   - `slots`, `spare` and `watching`: the tasks that wait on a descriptor, each
     in a slot whose number names it to the runtime, the free slots, and the
     number of taken ones.
   - `watchSet`, `poller` and `changes`: the runtime's set of watched
     descriptors, 0 before there is one, how to ask it, and the waits to add to
     it or take from it with the next question, newest first.  `unsent` is their
     number. -}
data Scheduler (e : Effect) = {
  front : Ref (List (Step e)),
  back : Ref (List (Step e)),
  queued : Ref Int,
  parkings : Ref Int,
  parked : Ref Int,
  woken : Ref (List (Parked e)),
  alarms : Ref (H.Heap (Alarm e)),
  stale : Ref Int,
  polled : Ref (List (Parked e)),
  slots : Ref (Array (Option (Parked e))),
  spare : Ref (List Int),
  watching : Ref Int,
  watchSet : Ref Int,
  poller : Ref (Option (Poller e)),
  changes : Ref (List Change),
  unsent : Ref Int,
}

-- A wait on a descriptor to add for a slot, or that the slot's waits are over.
data Change = Watch Int Int Int | Unwatch Int

newScheduler : Step e -> Scheduler e
newScheduler main = Scheduler {
  front = Ref [main],
  back = Ref [],
  queued = Ref 1,
  parkings = Ref 0,
  parked = Ref 0,
  woken = Ref [],
  alarms = Ref (H.emptyBy soonerAlarm),
  stale = Ref 0,
  polled = Ref [],
  slots = Ref (fromList []),
  spare = Ref [],
  watching = Ref 0,
  watchSet = Ref 0,
  poller = Ref None,
  changes = Ref [],
  unsent = Ref 0,
}

soonerAlarm : Alarm e -> Alarm e -> Ordering
soonerAlarm (Alarm a _ _) (Alarm b _ _) = compare a b

popTask : Scheduler e -> Option (Step e)
popTask sched = match !sched.front
  t :: rest =>
    sched.front := rest
    sched.queued := !sched.queued - 1
    Some t
  [] => match !sched.back
    [] => None
    tasks =>
      sched.front := reverse tasks
      sched.back := []
      popTask sched

pushTask : Scheduler e -> Step e -> Unit
pushTask sched t =
  sched.back := t :: !sched.back
  sched.queued := !sched.queued + 1

-- One scheduler step after another, with `budget` tasks left in the current
-- round.  A round is one pass over the queue as it stood when the round began;
-- at the end of each round every parked task gets a non-blocking chance to
-- wake, which is what keeps a task that never parks from starving the rest.
drive : Scheduler e -> Int -> <e> Unit
drive sched budget =
  if budget <= 0 && !sched.queued > 0 then
    wake sched False
    drive sched !sched.queued
  else match popTask sched
    Some t =>
      dispatch sched (stepTask t)
      drive sched (budget - 1)
    None =>
      if !sched.parked == 0 && isEmpty !sched.woken then
        ()
      else
        wake sched True
        drive sched !sched.queued

stepTask : Step e -> <e> Step e
stepTask (Next k) = k ()
stepTask other = other

dispatch : Scheduler e -> Step e -> Unit
dispatch _ Stop = ()
dispatch sched (Next k) = pushTask sched (Next k)
dispatch sched (Park ws k) = park sched ws k
dispatch sched (Fork child k) =
  pushTask sched child
  pushTask sched (Next k)

-- Parks a task under every wait of `ws`.  One that waits on an event already
-- set wakes with the next look, whatever else it waits for.
park : Scheduler e -> List (Wait e) -> (Unit -> <e> Step e) -> Unit
park sched ws k =
  let ready = any eventIsSet ws
  let task = Parked {
    order = !sched.parkings,
    live = Ref (not ready),
    flags = flatMap flagsOf ws,
    due = earliest ws,
    slot = Ref (-1),
    resume = k,
  }
  sched.parkings := !sched.parkings + 1
  if ready then
    sched.woken := task :: !sched.woken
  else
    sched.parked := !sched.parked + 1
    enrol sched task ws

eventIsSet : Wait e -> Bool
eventIsSet (WaitEvent event) = isEventSet event
eventIsSet _ = False

flagsOf : Wait e -> List (Ref Bool)
flagsOf (WaitFlags flags) = flags
flagsOf _ = []

earliest : List (Wait e) -> Option (Due e)
earliest [] = None
earliest ((WaitUntil t timer) :: rest) = match earliest rest
  Some (Due other clock) if other < t => Some (Due other clock)
  _ => Some (Due t timer)
earliest (_ :: rest) = earliest rest

-- Puts a parked task wherever something can wake it.
enrol : Scheduler e -> Parked e -> List (Wait e) -> Unit
enrol sched task ws =
  let _ = match task.due
    Some (Due t timer) =>
      sched.alarms := H.push (Alarm t timer task) !sched.alarms
    None => ()
  let _ =
    if isEmpty task.flags then () else sched.polled := task :: !sched.polled
  each (enrolWait sched task) ws

enrolWait : Scheduler e -> Parked e -> Wait e -> Unit
enrolWait sched task (WaitEvent event) =
  watch event (WatchTask task.live (_ => wakeNow sched task))
enrolWait sched task (WaitRead fd poller) =
  watchDescriptor sched task fd 1 poller
enrolWait sched task (WaitWrite fd poller) =
  watchDescriptor sched task fd 2 poller
enrolWait _ _ _ = ()

-- Wakes a parked task whose event is set.
wakeNow : Scheduler e -> Parked e -> Unit
wakeNow sched task =
  unpark sched task
  sched.woken := task :: !sched.woken

-- The waits of a task on descriptors share one slot.
watchDescriptor : Scheduler e -> Parked e -> Int -> Int -> Poller e -> Unit
watchDescriptor sched task fd interest poller =
  let _ = if !task.slot < 0 then task.slot := takeSlot sched task
  sched.poller := Some poller
  tellPoller sched (Watch !task.slot fd interest)

-- Keeps a change for the next question to the poller.
tellPoller : Scheduler e -> Change -> Unit
tellPoller sched change =
  sched.changes := change :: !sched.changes
  sched.unsent := !sched.unsent + 1

takeSlot : Scheduler e -> Parked e -> Int
takeSlot sched task =
  let (slot, rest) = match !sched.spare
    slot :: rest => (slot, rest)
    [] => growSlots sched
  sched.spare := rest
  sched.watching := !sched.watching + 1
  arraySetUnsafe slot (Some task) !sched.slots
  slot

-- Doubles the slots, and answers the first new one and the others.
growSlots : Scheduler e -> (Int, List Int)
growSlots sched =
  let old = !sched.slots
  let size = arrayLength old
  let grown = arrayMake (max 8 (size * 2)) None
  arrayBlit old 0 grown 0 size
  sched.slots := grown
  (size, [size + 1..=arrayLength grown - 1])

freeSlot : Scheduler e -> Int -> Unit
freeSlot sched slot =
  arraySetUnsafe slot None !sched.slots
  sched.spare := slot :: !sched.spare
  sched.watching := !sched.watching - 1

-- Marks a task as parked no longer.  An alarm of it that is still in the heap
-- is stale from here on.
settle : Scheduler e -> Parked e -> Unit
settle sched task =
  task.live := False
  sched.parked := !sched.parked - 1
  match task.due
    Some _ => sched.stale := !sched.stale + 1
    None => ()

-- `settle` for a task the runtime did not report, which is told that the waits
-- of its slot are over.
unpark : Scheduler e -> Parked e -> Unit
unpark sched task =
  settle sched task
  if !task.slot >= 0 then
    tellPoller sched (Unwatch !task.slot)
    freeSlot sched !task.slot

-- Moves every parked task whose wait is satisfied back to the queue, oldest
-- first.  When `block` is set nothing is runnable: sleep through the earliest
-- deadline or wait in the poller, and report a deadlock if neither can wake
-- anything.  When it is clear, or a deadline, a flag or an event wakes a task,
-- the poller is asked with a zero timeout.  It is asked in every case: a program
-- whose timers or flags are ready each round would otherwise never hear from a
-- descriptor.
--
-- "Now" is read, and the poller called, only through a wait that is parked
-- right now: a scheduler whose parked tasks wait for events and flags alone
-- reads no clock and makes no poll, which is why driving a program that never
-- sleeps performs nothing the program does not perform itself.
wake : Scheduler e -> Bool -> <e> Unit
wake sched block =
  let soonest = nextAlarm sched
  let now = readNow soonest
  let fired = !sched.woken
  sched.woken := []
  let ready = takePolled sched (takeDue sched now fired)
  let idle = block && isEmpty ready
  let _ = if !sched.watching == 0 && !sched.unsent > 64 then sendChanges sched
  if !sched.watching > 0 then
    let limit = pollTimeout idle now soonest
    let alsoReady = askPoller sched limit ready
    requeue sched alsoReady
  else if idle then
    sleepThrough now soonest
  else
    requeue sched ready

-- Hands the changes over while no task waits on a descriptor.  Without this a
-- program whose every such wait ends by a deadline in the round it began would
-- collect them for as long as it runs.
sendChanges : Scheduler e -> <e> Unit
sendChanges sched =
  let _ = askPoller sched 0 []
  ()

-- The earliest alarm of a task that is still parked.
nextAlarm : Scheduler e -> Option (Due e)
nextAlarm sched = match H.peek !sched.alarms
  None => None
  Some (Alarm t timer task) =>
    if !task.live then
      dropStale sched
      Some (Due t timer)
    else
      sched.stale := !sched.stale - 1
      sched.alarms := restOf !sched.alarms
      nextAlarm sched

restOf : H.Heap a -> H.Heap a
restOf heap = match H.pop heap
  Some (_, rest) => rest
  None => heap

-- Rebuilds the heap of alarms without the stale ones once they are half of it,
-- so a task that parks with a far deadline and wakes early, over and over, does
-- not fill the heap.
dropStale : Scheduler e -> Unit
dropStale sched =
  if !sched.stale > 32 && !sched.stale * 2 > H.size !sched.alarms then
    sched.alarms :=
      H.fromListBy soonerAlarm (filter alarmIsLive (toList !sched.alarms))
    sched.stale := 0

alarmIsLive : Alarm e -> Bool
alarmIsLive (Alarm _ _ task) = !task.live

-- `ready` with every task whose alarm is due put in front.
takeDue : Scheduler e -> Option Instant -> List (Parked e) -> List (Parked e)
takeDue _ None ready = ready
takeDue sched (Some now) ready = go ready
  where
    go taken = match H.peek !sched.alarms
      Some (Alarm t _ task) if t <= now || not !task.live =>
        let wasLive = !task.live
        sched.alarms := restOf !sched.alarms
        let _ = if wasLive then unpark sched task
        sched.stale := !sched.stale - 1
        go (if wasLive then task :: taken else taken)
      _ => taken

-- `ready` with every task whose flag is set put in front.
takePolled : Scheduler e -> List (Parked e) -> List (Parked e)
takePolled sched ready = match !sched.polled
  tasks if any flagStirs tasks => splitPolled sched ready [] tasks
  _ => ready

-- Whether `splitPolled` has anything to do with a task: most rounds change
-- nothing, and then the list is read and not rebuilt.
flagStirs : Parked e -> Bool
flagStirs task = not !task.live || any (flag => !flag) task.flags

splitPolled : Scheduler e ->
  List (Parked e) ->
  List (Parked e) ->
  List (Parked e) ->
  List (Parked e)
splitPolled sched ready kept [] =
  sched.polled := reverse kept
  ready
splitPolled sched ready kept (task :: rest)
  | not !task.live = splitPolled sched ready kept rest
  | any (flag => !flag) task.flags =
    unpark sched task
    splitPolled sched (task :: ready) kept rest
  | otherwise = splitPolled sched ready (task :: kept) rest

-- The clock a parked deadline carries is the scheduler's only source of "now".
readNow : Option (Due e) -> <e> Option Instant
readNow None = None
readNow (Some (Due _ (Timer now _))) = Some (now ())

-- Nothing is runnable and no descriptor is being watched: sleep through the
-- nearest deadline, or report the deadlock when there is no deadline either.
sleepThrough : Option Instant -> Option (Due e) -> <e> Unit
sleepThrough (Some now) (Some (Due t (Timer _ sleepFor))) =
  sleepFor (millisUntil now t)
sleepThrough _ _ =
  panic
    "async: every remaining task is waiting on a task that can never finish (deadlock)"

-- A zero timeout while something is still runnable; otherwise wait for the
-- nearest deadline, or indefinitely when nothing parked is waiting on time.
pollTimeout : Bool -> Option Instant -> Option (Due e) -> Int
pollTimeout False _ _ = 0
pollTimeout True (Some now) (Some (Due t _)) = millisUntil now t
pollTimeout True _ _ = -1

-- A wait is cut to a day, and the scheduler looks at the clock again: a deadline
-- can be further off than a count of milliseconds can say.
millisUntil : Instant -> Instant -> Int
millisUntil now t =
  max 0 (toMillis (min (hours 24) (Instant.durationBetween now t)) + 1)

-- `ready` with every task whose descriptor the runtime reports put in front.
-- One poller serves all of them, because `waitRead` and `waitWrite` are the only
-- builders of a descriptor wait and both carry `systemPoller`.
askPoller : Scheduler e -> Int -> List (Parked e) -> <e> List (Parked e)
askPoller sched limit ready = match !sched.poller
  None => ready
  Some (Poller ask _) =>
    let changes = fromList (changeWords [] !sched.changes)
    sched.changes := []
    sched.unsent := 0
    match ask !sched.watchSet changes limit
      Err e => panic ("async: poll failed: " ++ e)
      Ok answer =>
        sched.watchSet := arrayGetUnsafe 0 answer
        takeReported sched answer 1 ready

-- Three words for each change, oldest first: the slot, the descriptor and the
-- interest, which is 0 for a slot whose waits are over.
changeWords : List Int -> List Change -> List Int
changeWords words [] = words
changeWords words ((Watch slot fd interest) :: rest) =
  changeWords (slot :: fd :: interest :: words) rest
changeWords words ((Unwatch slot) :: rest) =
  changeWords (slot :: 0 :: 0 :: words) rest

-- The runtime has dropped the waits of each slot it reports.
takeReported : Scheduler e ->
  Array Int ->
  Int ->
  List (Parked e) ->
  List (Parked e)
takeReported sched answer first ready = go first ready
  where
    go i taken =
      if i >= arrayLength answer then
        taken
      else
        let slot = arrayGetUnsafe i answer
        match arrayGetUnsafe slot !sched.slots
          None => go (i + 1) taken
          Some task =>
            settle sched task
            freeSlot sched slot
            go (i + 1) (task :: taken)

-- Puts woken tasks back in the queue in the order in which they parked.
requeue : Scheduler e -> List (Parked e) -> Unit
requeue sched tasks =
  pushEach sched (sortBy (a b => compare a.order b.order) tasks)

pushEach : Scheduler e -> List (Parked e) -> Unit
pushEach _ [] = ()
pushEach sched (task :: rest) =
  pushTask sched (Next task.resume)
  pushEach sched rest

-- Gives the runtime's set of watched descriptors back once the program is over.
endWatching : Scheduler e -> <e> Unit
endWatching sched = match !sched.poller
  Some (Poller _ end) if !sched.watchSet /= 0 => end !sched.watchSet
  _ => ()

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
(DUse false (UseAlias ("heap") "H"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false) (mem "sortBy" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "hours" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Private "Timer" ("e") ((variant "Timer" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Instant"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Private "Poller" ("e") ((variant "Poller" (ConPos (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Abstract "Wait" ("e") ((variant "WaitRead" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitWrite" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitUntil" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (variant "WaitFlags" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))))) (variant "WaitEvent" (ConPos (TyCon "Event")))) ())
(DData Abstract "Event" () ((variant "Event" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyCon "Watching")) (TyCon "Lineage")))) ())
(DData Private "Watcher" () ((variant "WatchTask" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyCon "Unit") (TyCon "Unit")))) (variant "WatchChild" (ConPos (TyCon "Event")))) ())
(DData Private "Watching" () ((variant "Watching" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Watcher"))))) ())
(DData Private "Lineage" () ((variant "Root" (ConPos)) (variant "ChildOf" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DData Abstract "Async" ("e" "a") ((variant "Done" (ConPos (TyVar "a"))) (variant "Suspend" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Await" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Spawn" (ConPos (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Then" (ConPos (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Step" ("e") ((variant "Stop" (ConPos)) (variant "Next" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))) (variant "Park" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))) (variant "Fork" (ConPos (TyApp (TyCon "Step") (TyVar "e")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))) ())
(DData Private "Ctx" ("e") ((variant "Ctx" (ConNamed (field "stop" (TyApp (TyCon "Option") (TyCon "Event"))) (field "region" (TyApp (TyCon "Option") (TyCon "Region"))) (field "abort" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Region" () ((variant "Region" (ConPos (TyApp (TyCon "Option") (TyCon "Event")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Event"))) (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DTypeSig false "steps" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "steps" ((PCon "Done" (PVar "a")) PWild (PVar "next")) (EApp (EVar "next") (EVar "a")))
(DFunDef false "steps" ((PCon "Then" (PVar "task")) (PVar "ctx") (PVar "next")) (EApp (EApp (EVar "task") (EVar "ctx")) (EVar "next")))
(DFunDef false "steps" ((PCon "Suspend" (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DFunDef false "steps" ((PCon "Await" (PVar "ws") (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "parkIn") (EVar "ctx")) (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DFunDef false "steps" ((PCon "Spawn" (PVar "c") (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "forked") (EVar "ctx")) (EVar "c"))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DTypeSig false "freeCtx" (TyFun (TyCon "Unit") (TyApp (TyCon "Ctx") (TyVar "e"))))
(DFunDef false "freeCtx" (PWild) (ERecordCreate "Ctx" ((fa "stop" (EVar "None")) (fa "region" (EVar "None")) (fa "abort" (ELam (PWild) (EVar "Stop"))))))
(DTypeSig false "calm" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyApp (TyCon "Ctx") (TyVar "e"))))
(DFunDef false "calm" ((PVar "ctx")) (ERecordCreate "Ctx" ((fa "stop" (EVar "None")) (fa "region" (EApp (EApp (EVar "map") (EVar "unstoppable")) (EFieldAccess (EVar "ctx") "region"))) (fa "abort" (ELam (PWild) (EVar "Stop"))))))
(DTypeSig false "unstoppable" (TyFun (TyCon "Region") (TyCon "Region")))
(DFunDef false "unstoppable" ((PCon "Region" PWild (PVar "live") (PVar "idle") (PVar "cut"))) (EApp (EApp (EApp (EApp (EVar "Region") (EVar "None")) (EVar "live")) (EVar "idle")) (EVar "cut")))
(DTypeSig false "isCancelled" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isCancelled" ((PVar "ctx")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "stop")) () (EApp (EVar "isEventSet") (EVar "stop")))))
(DTypeSig false "parkIn" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "parkIn" ((PVar "ctx") (PVar "ws") (PVar "k")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EApp (EVar "Park") (EVar "ws")) (EVar "k"))) (arm (PCon "Some" (PVar "stop")) () (EApp (EApp (EVar "Park") (EBinOp "::" (EApp (EVar "WaitEvent") (EVar "stop")) (EVar "ws"))) (ELam ((PVar "u")) (EIf (EApp (EVar "isEventSet") (EVar "stop")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "k") (EVar "u"))))))))
(DTypeSig false "unlessCancelled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "unlessCancelled" ((PVar "t")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next"))))))))
(DTypeSig false "forked" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "forked" ((PVar "ctx") (PVar "task")) (EMatch (EFieldAccess (EVar "ctx") "region") (arm (PCon "None") () (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop")))) (arm (PCon "Some" (PVar "region")) () (EApp (EApp (EApp (EVar "forkedIn") (EVar "region")) (EApp (EVar "Some") (EVar "region"))) (EVar "task")))))
(DTypeSig false "forkedIn" (TyFun (TyCon "Region") (TyFun (TyApp (TyCon "Option") (TyCon "Region")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "forkedIn" ((PVar "region") (PVar "inner") (PVar "task")) (EBlock (DoLet false false (PCon "Region" (PVar "stop") (PVar "live") PWild PWild) (EVar "region")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "live")) (EBinOp "+" (EUnOp "!" (EVar "live")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordCreate "Ctx" ((fa "stop" (EVar "stop")) (fa "region" (EVar "inner")) (fa "abort" (ELam (PWild) (EApp (EVar "cutShort") (EVar "region"))))))) (ELam (PWild) (EApp (EVar "left") (EVar "region")))))))
(DTypeSig false "left" (TyFun (TyCon "Region") (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "left" ((PCon "Region" PWild (PVar "live") (PVar "idle") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "live")) (EBinOp "-" (EUnOp "!" (EVar "live")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "live")) (ELit (LInt 0))) (EApp (EVar "wakeIdle") (EVar "idle")) (ELit LUnit))) (DoExpr (EVar "Stop"))))
(DTypeSig false "cutShort" (TyFun (TyCon "Region") (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "cutShort" ((PVar "region")) (EBlock (DoLet false false (PCon "Region" PWild PWild PWild (PVar "cut")) (EVar "region")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cut")) (EVar "True"))) (DoExpr (EApp (EVar "left") (EVar "region")))))
(DTypeSig false "wasCut" (TyFun (TyCon "Region") (TyCon "Bool")))
(DFunDef false "wasCut" ((PCon "Region" PWild PWild PWild (PVar "cut"))) (EUnOp "!" (EVar "cut")))
(DTypeSig false "wakeIdle" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Event"))) (TyCon "Unit")))
(DFunDef false "wakeIdle" ((PVar "idle")) (EMatch (EUnOp "!" (EVar "idle")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "drained")) () (EApp (EVar "setEventInPlace") (EVar "drained")))))
(DTypeSig false "running" (TyFun (TyCon "Region") (TyCon "Int")))
(DFunDef false "running" ((PCon "Region" PWild (PVar "live") PWild PWild)) (EUnOp "!" (EVar "live")))
(DData Abstract "Task" ("a") ((variant "Task" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DImpl true "DeferredMappable" ((TyCon "Async")) () ((im "deferMap" ((PVar "f") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EVar "next") (EApp (EVar "f") (EVar "a"))))))))))))
(DImpl true "DeferredApplicative" ((TyCon "Async")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "Done") (EVar "a"))) (im "deferAp" ((PVar "mf") (PVar "ma")) (EApp (EApp (EVar "deferThen") (EVar "mf")) (ELam ((PVar "f")) (EApp (EApp (EVar "deferMap") (EVar "f")) (EVar "ma")))))))
(DImpl true "DeferredThenable" ((TyCon "Async")) () ((im "deferThen" ((PVar "task") (PVar "k")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "k") (EVar "a"))) (EVar "ctx")) (EVar "next")))))))))))
(DTypeSig true "liftIO" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "liftIO" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig true "yield" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "yield" () (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (ELit LUnit))))))))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "sleepFrom") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "d")))))
(DTypeSig false "sleepFrom" (TyFun (TyCon "Instant") (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "sleepFrom" ((PVar "now") (PVar "d")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EVar "now"))))) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawn" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spawn" ((PVar "child")) (EApp (EApp (EVar "Spawn") (EVar "child")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawnTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))
(DFunDef false "spawnTask" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "spawnWith") (EApp (EVar "newEvent") (ELit LUnit))) (EApp (EVar "Ref") (EVar "None"))) (EVar "act")))))
(DTypeSig false "spawnWith" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnWith" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "Spawn") (EApp (EApp (EApp (EVar "tracked") (EVar "done")) (EVar "cell")) (EVar "act"))) (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig false "tracked" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "tracked" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "done")))) (EApp (EApp (EVar "deferThen") (EVar "act")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "finish") (EVar "done")) (EVar "cell")) (EVar "a"))))))))
(DTypeSig false "finish" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "finish" ((PVar "done") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "done"))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitAny" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitAny" ((PVar "waits")) (EApp (EApp (EVar "Await") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitHandOff" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "awaitHandOff" ((PVar "served") (PVar "waits") (PVar "settle")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "handOffWake") (EVar "served")) (EVar "waits"))) (ELam (PWild) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EApp (EVar "unserved") (EVar "ctx")) (EVar "served")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (EApp (EVar "settle") (EVar "u")))))))))))
(DTypeSig false "handOffWake" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "handOffWake" ((PVar "served") (PVar "waits")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EApp (EVar "Park") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "next") (ELit LUnit))))) (arm (PCon "Some" (PVar "stop")) () (EApp (EApp (EVar "Park") (EBinOp "::" (EApp (EVar "WaitEvent") (EVar "stop")) (EVar "waits"))) (ELam ((PVar "u")) (EIf (EApp (EApp (EVar "unserved") (EVar "ctx")) (EVar "served")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (ELit LUnit))))))))))
(DTypeSig false "unserved" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyCon "Bool"))))
(DFunDef false "unserved" ((PVar "ctx") (PVar "served")) (EBinOp "&&" (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EVar "not") (EApp (EVar "served") (ELit LUnit)))))
(DTypeSig true "waitRead" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitRead" ((PVar "fd")) (EApp (EApp (EVar "WaitRead") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig true "waitWrite" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitWrite" ((PVar "fd")) (EApp (EApp (EVar "WaitWrite") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig false "systemPoller" (TyApp (TyCon "Poller") (TyRow ("Clock") (Some "e"))))
(DFunDef false "systemPoller" () (EApp (EApp (EVar "Poller") (ELam ((PVar "set") (PVar "changes") (PVar "timeout")) (EApp (EApp (EApp (EVar "ioWatch") (EVar "set")) (EVar "changes")) (EVar "timeout")))) (ELam ((PVar "set")) (EApp (EVar "ioWatchEnd") (EVar "set")))))
(DTypeSig true "waitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitFlag" ((PVar "flag")) (EApp (EVar "WaitFlags") (EListLit (EVar "flag"))))
(DTypeSig true "waitAnyFlag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitAnyFlag" ((PVar "flags")) (EApp (EVar "WaitFlags") (EVar "flags")))
(DTypeSig true "newEvent" (TyFun (TyCon "Unit") (TyCon "Event")))
(DFunDef false "newEvent" (PWild) (EApp (EApp (EApp (EVar "Event") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (EVar "Root")))
(DTypeSig true "childEvent" (TyFun (TyCon "Event") (TyCon "Event")))
(DFunDef false "childEvent" ((PVar "parent")) (EApp (EApp (EApp (EVar "Event") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (EApp (EApp (EVar "ChildOf") (EVar "parent")) (EApp (EVar "Ref") (EVar "False")))))
(DTypeSig true "isEventSet" (TyFun (TyCon "Event") (TyCon "Bool")))
(DFunDef false "isEventSet" ((PCon "Event" (PVar "set") PWild (PCon "Root"))) (EUnOp "!" (EVar "set")))
(DFunDef false "isEventSet" ((PCon "Event" (PVar "set") PWild (PCon "ChildOf" (PVar "parent") (PVar "named")))) (EBinOp "||" (EUnOp "!" (EVar "set")) (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "named"))) (EApp (EVar "isEventSet") (EVar "parent")))))
(DTypeSig true "setEventInPlace" (TyFun (TyCon "Event") (TyCon "Unit")))
(DFunDef false "setEventInPlace" ((PVar "event")) (EApp (EVar "setEach") (EListLit (EVar "event"))))
(DTypeSig false "setEach" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Unit")))
(DFunDef false "setEach" ((PList)) (ELit LUnit))
(DFunDef false "setEach" ((PCons (PCon "Event" (PVar "set") (PVar "watching") PWild) (PVar "rest"))) (EIf (EUnOp "!" (EVar "set")) (EApp (EVar "setEach") (EVar "rest")) (EBlock (DoLet false false (PCon "Watching" PWild (PVar "watchers")) (EUnOp "!" (EVar "watching"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "set")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (DoExpr (EApp (EVar "setEach") (EApp (EApp (EVar "tell") (EVar "rest")) (EVar "watchers")))))))
(DTypeSig false "tell" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyFun (TyApp (TyCon "List") (TyCon "Watcher")) (TyApp (TyCon "List") (TyCon "Event")))))
(DFunDef false "tell" ((PVar "events") (PList)) (EVar "events"))
(DFunDef false "tell" ((PVar "events") (PCons (PCon "WatchTask" (PVar "live") (PVar "wake")) (PVar "rest"))) (EBlock (DoLet false false PWild (EIf (EUnOp "!" (EVar "live")) (EApp (EVar "wake") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "tell") (EVar "events")) (EVar "rest")))))
(DFunDef false "tell" ((PVar "events") (PCons (PCon "WatchChild" (PVar "child")) (PVar "rest"))) (EApp (EApp (EVar "tell") (EBinOp "::" (EVar "child") (EVar "events"))) (EVar "rest")))
(DTypeSig true "waitEvent" (TyFun (TyCon "Event") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitEvent" ((PVar "event")) (EApp (EVar "WaitEvent") (EVar "event")))
(DTypeSig false "watchersKept" (TyCon "Int"))
(DFunDef false "watchersKept" () (ELit (LInt 8)))
(DTypeSig false "watch" (TyFun (TyCon "Event") (TyFun (TyCon "Watcher") (TyCon "Unit"))))
(DFunDef false "watch" ((PVar "event") (PVar "watcher")) (EBlock (DoLet false false (PCon "Event" PWild (PVar "watching") (PVar "lineage")) (EVar "event")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "watching"))) (EVar "watcher")))) (DoExpr (EMatch (EVar "lineage") (arm (PCon "ChildOf" (PVar "parent") (PVar "named")) ((GBool (EApp (EVar "not") (EUnOp "!" (EVar "named"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "named")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "watch") (EVar "parent")) (EApp (EVar "WatchChild") (EVar "event")))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "joined" (TyFun (TyCon "Watching") (TyFun (TyCon "Watcher") (TyCon "Watching"))))
(DFunDef false "joined" ((PCon "Watching" (PVar "room") (PVar "watchers")) (PVar "watcher")) (EIf (EBinOp ">" (EVar "room") (ELit (LInt 0))) (EApp (EApp (EVar "Watching") (EBinOp "-" (EVar "room") (ELit (LInt 1)))) (EBinOp "::" (EVar "watcher") (EVar "watchers"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (EVar "stillWaits")) (EVar "watchers"))) (DoExpr (EApp (EApp (EVar "Watching") (EApp (EApp (EVar "max") (EVar "watchersKept")) (EApp (EVar "length") (EVar "kept")))) (EBinOp "::" (EVar "watcher") (EVar "kept")))))))
(DTypeSig false "stillWaits" (TyFun (TyCon "Watcher") (TyCon "Bool")))
(DFunDef false "stillWaits" ((PCon "WatchTask" (PVar "live") PWild)) (EUnOp "!" (EVar "live")))
(DFunDef false "stillWaits" ((PCon "WatchChild" (PVar "child"))) (EApp (EVar "anyWaits") (EListLit (EVar "child"))))
(DTypeSig false "anyWaits" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Bool")))
(DFunDef false "anyWaits" ((PList)) (EVar "False"))
(DFunDef false "anyWaits" ((PAs "path" (PCons (PCon "Event" PWild (PVar "watching") (PVar "lineage")) (PVar "above")))) (EMatch (EUnOp "!" (EVar "watching")) (arm (PCon "Watching" PWild (PList)) () (EBlock (DoExpr (EApp (EVar "forget") (EVar "lineage"))) (DoExpr (EApp (EVar "dropFirst") (EVar "above"))) (DoExpr (EApp (EVar "anyWaits") (EVar "above"))))) (arm (PCon "Watching" (PVar "room") (PCons (PVar "first") (PVar "rest"))) () (EMatch (EVar "first") (arm (PCon "WatchChild" (PVar "child")) () (EApp (EVar "anyWaits") (EBinOp "::" (EVar "child") (EVar "path")))) (arm (PCon "WatchTask" (PVar "live") PWild) () (EIf (EUnOp "!" (EVar "live")) (EVar "True") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "room")) (EVar "rest")))) (DoExpr (EApp (EVar "anyWaits") (EVar "path"))))))))))
(DTypeSig false "forget" (TyFun (TyCon "Lineage") (TyCon "Unit")))
(DFunDef false "forget" ((PCon "Root")) (ELit LUnit))
(DFunDef false "forget" ((PCon "ChildOf" PWild (PVar "named"))) (EApp (EApp (EVar "$setRef") (EVar "named")) (EVar "False")))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Unit")))
(DFunDef false "dropFirst" ((PList)) (ELit LUnit))
(DFunDef false "dropFirst" ((PCons (PCon "Event" PWild (PVar "watching") PWild) PWild)) (EMatch (EUnOp "!" (EVar "watching")) (arm (PCon "Watching" PWild (PList)) () (ELit LUnit)) (arm (PCon "Watching" (PVar "room") (PCons PWild (PVar "rest"))) () (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "room")) (EVar "rest"))))))
(DTypeSig true "waitAt" (TyFun (TyCon "Instant") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitAt" ((PVar "instant")) (EApp (EApp (EVar "WaitUntil") (EVar "instant")) (EApp (EApp (EVar "Timer") (ELam ((PVar "u")) (EApp (EVar "Instant.now") (ELit LUnit)))) (ELam ((PVar "ms")) (EApp (EVar "sleepMs") (EVar "ms"))))))
(DTypeSig true "await" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "await" ((PVar "t")) (EApp (EVar "checkpoint") (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitTask") (EVar "t")))) (ELam ((PVar "u")) (EApp (EVar "awaitResume") (EVar "t"))))))
(DTypeSig false "taskDone" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyCon "Event")))
(DFunDef false "taskDone" ((PCon "Task" (PVar "done") PWild)) (EVar "done"))
(DTypeSig true "waitTask" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitTask" ((PVar "t")) (EApp (EVar "waitEvent") (EApp (EVar "taskDone") (EVar "t"))))
(DTypeSig true "finished" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "finished" ((PCon "Task" PWild (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DTypeSig false "awaitResume" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "awaitResume" ((PCon "Task" (PVar "done") (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "Done") (EVar "a"))) (arm (PCon "None") () (EIf (EApp (EVar "isEventSet") (EVar "done")) (EVar "awaitedCancelled") (EApp (EVar "await") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell")))))))
(DTypeSig false "awaitedCancelled" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))
(DFunDef false "awaitedCancelled" () (EApp (EVar "Then") (ELam (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: `await` on a task that was cancelled; `Task.join` answers `None` for such a task"))))))
(DTypeSig true "wasCancelled" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "wasCancelled" ((PCon "Task" (PVar "done") (PVar "cell"))) (EBinOp "&&" (EApp (EVar "isEventSet") (EVar "done")) (EApp (EVar "isNone") (EUnOp "!" (EVar "cell")))))
(DTypeSig true "concurrent" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "concurrent" ((PVar "asyncs")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "spawnAll") (EVar "owner")) (EVar "asyncs"))) (ELam ((PVar "ts")) (EApp (EApp (EVar "awaitAll") (EListLit)) (EVar "ts")))))))
(DTypeSig false "spawnAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnAll" ((PVar "owner") (PVar "asyncs")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PVar "acc") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "spawnTaskIn") (EVar "owner")) (EVar "a"))) (ELam ((PVar "t")) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "t") (EVar "acc"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "asyncs"))))
(DTypeSig false "awaitAll" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "awaitAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "awaitAll" ((PVar "acc") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "a")) (EApp (EApp (EVar "awaitAll") (EBinOp "::" (EVar "a") (EVar "acc"))) (EVar "rest")))))
(DTypeSig true "concurrentAtMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "concurrentAtMost" (PWild (PList)) (EApp (EVar "checkpoint") (EApp (EVar "Done") (EListLit))))
(DFunDef false "concurrentAtMost" ((PVar "limit") (PVar "asyncs")) (EApp (EVar "checkpoint") (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "startPool") (EVar "limit")) (EVar "asyncs"))))))
(DTypeSig false "startPool" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "startPool" ((PVar "limit") (PVar "asyncs")) (EBlock (DoLet false false (PTuple (PVar "cells") (PVar "jobs")) (EApp (EApp (EApp (EVar "allotCells") (EListLit)) (EListLit)) (EVar "asyncs"))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EVar "jobs"))) (DoLet false false (PVar "workers") (EApp (EApp (EVar "replicate") (EApp (EApp (EVar "min") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "limit"))) (EApp (EVar "length") (EVar "asyncs")))) (EApp (EVar "workerLoop") (EVar "queue")))) (DoExpr (EApp (EApp (EVar "deferThen") (EApp (EVar "concurrent") (EVar "workers"))) (ELam (PWild) (EApp (EVar "Done") (EApp (EApp (EVar "readCells") (EListLit)) (EVar "cells"))))))))
(DTypeSig false "allotCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PList)) (ETuple (EApp (EVar "reverse") (EVar "cells")) (EApp (EVar "reverse") (EVar "jobs"))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "allotCells") (EBinOp "::" (EVar "cell") (EVar "cells"))) (EBinOp "::" (ETuple (EVar "t") (EVar "cell")) (EVar "jobs"))) (EVar "rest")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "readCells" ((PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "readCells" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "readCells") (EBinOp "::" (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: a pooled task finished without a value"))) (EUnOp "!" (EVar "c"))) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "workerLoop" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerLoop" ((PVar "queue")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "workerStep") (EVar "queue")))))
(DTypeSig false "workerStep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerStep" ((PVar "queue")) (EMatch (EUnOp "!" (EVar "queue")) (arm (PList) () (EApp (EVar "Done") (ELit LUnit))) (arm (PCons (PTuple (PVar "task") (PVar "cell")) (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "storeAndContinue") (EVar "queue")) (EVar "cell")) (EVar "a")))))))))))
(DTypeSig false "storeAndContinue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "storeAndContinue" ((PVar "queue") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "workerLoop") (EVar "queue")))))
(DData Abstract "Semaphore" () ((variant "Semaphore" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyCon "Event"))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "newSemaphore" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Semaphore"))))
(DFunDef false "newSemaphore" ((PVar "n")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "freshSemaphore") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "n")))))))
(DTypeSig false "freshSemaphore" (TyFun (TyCon "Int") (TyCon "Semaphore")))
(DFunDef false "freshSemaphore" ((PVar "n")) (EApp (EApp (EApp (EVar "Semaphore") (EApp (EVar "Ref") (EVar "n"))) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "withPermit" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "withPermit" ((PVar "sem") (PVar "task")) (EApp (EApp (EVar "deferThen") (EApp (EVar "acquirePermit") (EVar "sem"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EVar "givePermit") (EVar "sem")))) (EVar "task"))) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "releasePermit") (EVar "sem")) (EVar "a")))))))))
(DTypeSig false "acquirePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "acquirePermit" ((PVar "sem")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "takePermit") (EVar "sem")))))
(DTypeSig false "takePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "takePermit" ((PVar "sem")) (EBlock (DoLet false false (PCon "Semaphore" (PVar "free") (PVar "waiting") PWild) (EVar "sem")) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EVar "free")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "-" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))) (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "turn")) (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EApp (EVar "giveUpTurn") (EVar "sem")) (EVar "turn")))) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "turn")))))))))))
(DTypeSig false "giveUpTurn" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "giveUpTurn" ((PVar "sem") (PVar "turn")) (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EApp (EVar "givePermit") (EVar "sem")) (EApp (EApp (EVar "leaveLine") (EVar "sem")) (EVar "turn"))))
(DTypeSig false "leaveLine" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leaveLine" ((PCon "Semaphore" PWild (PVar "waiting") (PVar "gaveUp")) (PVar "turn")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "+" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 2))) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "t"))))) (EApp (EVar "toList") (EUnOp "!" (EVar "waiting"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))) (ELit LUnit)))))
(DTypeSig false "releasePermit" (TyFun (TyCon "Semaphore") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "releasePermit" ((PVar "sem") (PVar "a")) (EBlock (DoExpr (EApp (EVar "givePermit") (EVar "sem"))) (DoExpr (EApp (EVar "Done") (EVar "a")))))
(DTypeSig false "givePermit" (TyFun (TyCon "Semaphore") (TyCon "Unit")))
(DFunDef false "givePermit" ((PVar "sem")) (EBlock (DoLet false false (PCon "Semaphore" (PVar "free") (PVar "waiting") (PVar "gaveUp")) (EVar "sem")) (DoExpr (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "+" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (arm (PCon "Some" (PTuple (PVar "turn") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1)))))) (DoExpr (EApp (EVar "givePermit") (EVar "sem")))) (EApp (EVar "setEventInPlace") (EVar "turn"))))))))))
(DTypeSig true "checkpoint" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "checkpoint" ((PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig true "attempt" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "attempt" ((PVar "act")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig false "undoing" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "undoing" ((PVar "undo") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "undoThen") (EVar "undo")) (EFieldAccess (EVar "ctx") "abort"))))))) (EVar "next")))))
(DTypeSig false "undoThen" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "undoThen" ((PVar "undo") (PVar "abort")) (EBlock (DoExpr (EApp (EVar "undo") (ELit LUnit))) (DoExpr (EApp (EVar "abort") (ELit LUnit)))))
(DTypeSig true "until" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "until" ((PVar "trigger") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EApp (EVar "enterRegion") (EVar "trigger")) (EVar "task")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig true "timeout" (TyFun (TyCon "Duration") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "timeout" ((PVar "d") (PVar "task")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "until") (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EApp (EVar "Instant.now") (ELit LUnit))))) (EVar "task")))))
(DData Private "Open" ("e" "a") ((variant "Open" (ConNamed (field "around" (TyApp (TyCon "Ctx") (TyVar "e"))) (field "stop" (TyCon "Event")) (field "over" (TyCon "Event")) (field "tasks" (TyCon "Region")) (field "next" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DTypeSig false "enterRegion" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "enterRegion" ((PVar "trigger") (PVar "task") (PVar "ctx") (PVar "next")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "eventUnder") (EVar "ctx"))) (DoLet false false (PVar "tasks") (EApp (EApp (EApp (EApp (EVar "Region") (EApp (EVar "Some") (EVar "stop"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "False")))) (DoLet false false (PVar "region") (ERecordCreate "Open" ((fa "around" (EVar "ctx")) (fa "stop" (EVar "stop")) (fa "over" (EApp (EVar "newEvent") (ELit LUnit))) (fa "tasks" (EVar "tasks")) (fa "next" (EVar "next"))))) (DoLet false false (PVar "inner") (ERecordCreate "Ctx" ((fa "stop" (EApp (EVar "Some") (EVar "stop"))) (fa "region" (EApp (EVar "Some") (EVar "tasks"))) (fa "abort" (ELam (PWild) (EApp (EVar "leaveRegion") (EVar "region"))))))) (DoExpr (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "Park") (EListLit (EVar "trigger") (EApp (EVar "WaitEvent") (EFieldAccess (EVar "region") "over")))) (ELam ((PVar "u")) (EApp (EVar "cancelUnlessOver") (EVar "region"))))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "inner")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u2")) (EApp (EApp (EVar "endRegion") (EVar "region")) (EVar "a")))))))))))
(DTypeSig false "eventUnder" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyCon "Event")))
(DFunDef false "eventUnder" ((PVar "ctx")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EVar "newEvent") (ELit LUnit))) (arm (PCon "Some" (PVar "parent")) () (EApp (EVar "childEvent") (EVar "parent")))))
(DTypeSig false "cancelUnlessOver" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "cancelUnlessOver" ((PVar "region")) (EBlock (DoExpr (EIf (EApp (EVar "isEventSet") (EFieldAccess (EVar "region") "over")) (ELit LUnit) (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "stop")))) (DoExpr (EVar "Stop"))))
(DTypeSig false "endRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "endRegion" ((PVar "region") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "running") (EFieldAccess (EVar "region") "tasks")) (ELit (LInt 0))) (EApp (EApp (EVar "answerRegion") (EVar "region")) (EVar "a")) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EFieldAccess (EVar "region") "tasks"))))) (ELam ((PVar "u")) (EApp (EApp (EVar "answerRegion") (EVar "region")) (EVar "a"))))))
(DTypeSig false "answerRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "answerRegion" ((PVar "region") (PVar "a")) (EIf (EApp (EVar "wasCut") (EFieldAccess (EVar "region") "tasks")) (EApp (EVar "closeRegion") (EVar "region")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "over"))) (DoExpr (EApp (EFieldAccess (EVar "region") "next") (EApp (EVar "Some") (EVar "a")))))))
(DTypeSig false "leaveRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "leaveRegion" ((PVar "region")) (EIf (EBinOp "==" (EApp (EVar "running") (EFieldAccess (EVar "region") "tasks")) (ELit (LInt 0))) (EApp (EVar "closeRegion") (EVar "region")) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EFieldAccess (EVar "region") "tasks"))))) (ELam ((PVar "u")) (EApp (EVar "closeRegion") (EVar "region"))))))
(DTypeSig false "closeRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "closeRegion" ((PVar "region")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "over"))) (DoExpr (EIf (EApp (EVar "isCancelled") (EFieldAccess (EVar "region") "around")) (EApp (EFieldAccess (EFieldAccess (EVar "region") "around") "abort") (ELit LUnit)) (EApp (EFieldAccess (EVar "region") "next") (EVar "None"))))))
(DTypeSig false "drained" (TyFun (TyCon "Region") (TyCon "Event")))
(DFunDef false "drained" ((PCon "Region" PWild PWild (PVar "idle") PWild)) (EMatch (EUnOp "!" (EVar "idle")) (arm (PCon "Some" (PVar "event")) ((GBool (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "event"))))) (EVar "event")) (arm PWild () (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "idle")) (EApp (EVar "Some") (EVar "event")))) (DoExpr (EVar "event"))))))
(DData Abstract "Scope" () ((variant "Scope" (ConPos (TyCon "Region") (TyApp (TyCon "Option") (TyCon "Region")) (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DTypeSig true "scope" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "scope" ((PVar "body")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "openScope") (EVar "body")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig false "openScope" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "openScope" ((PVar "body") (PVar "ctx") (PVar "next")) (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EApp (EApp (EVar "Region") (EApp (EVar "Some") (EApp (EVar "eventUnder") (EVar "ctx")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "False")))) (DoLet false false (PVar "owner") (EApp (EApp (EApp (EApp (EVar "Scope") (EVar "tasks")) (EFieldAccess (EVar "ctx") "region")) (EApp (EVar "Ref") (EVar "True"))) (EApp (EVar "Ref") (EVar "False")))) (DoExpr (EApp (EApp (EApp (EVar "steps") (EApp (EVar "body") (EVar "owner"))) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "leaveScope") (EVar "owner")) (EVar "ctx"))))))) (ELam ((PVar "a")) (EApp (EApp (EVar "whenEmpty") (EVar "owner")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "endScope") (EVar "owner")) (EVar "ctx")) (EVar "next")) (EVar "a")))))))))
(DTypeSig false "endScope" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "endScope" ((PCon "Scope" (PVar "tasks") PWild PWild (PVar "dismissed")) (PVar "ctx") (PVar "next") (PVar "a")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EVar "wasCut") (EVar "tasks"))) (EApp (EVar "not") (EUnOp "!" (EVar "dismissed")))) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (EVar "a"))))
(DTypeSig false "leaveScope" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "leaveScope" ((PVar "owner") (PVar "ctx")) (EApp (EApp (EVar "whenEmpty") (EVar "owner")) (EFieldAccess (EVar "ctx") "abort")))
(DTypeSig false "whenEmpty" (TyFun (TyCon "Scope") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "whenEmpty" ((PCon "Scope" (PVar "tasks") PWild (PVar "open") PWild) (PVar "k")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp "==" (EApp (EVar "running") (EVar "tasks")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "open")) (EVar "False"))) (DoExpr (EApp (EVar "k") (ELit LUnit)))) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EVar "tasks"))))) (EVar "go")))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "stopTasks" (TyFun (TyCon "Scope") (TyCon "Unit")))
(DFunDef false "stopTasks" ((PCon "Scope" (PCon "Region" (PVar "stop") PWild PWild PWild) PWild PWild (PVar "dismissed"))) (EMatch (EVar "stop") (arm (PCon "Some" (PVar "event")) () (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "event"))) (EApp (EApp (EVar "$setRef") (EVar "dismissed")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "event"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "enrolled" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "enrolled" ((PCon "Scope" (PVar "tasks") (PVar "around") (PVar "open") PWild) (PVar "task")) (EIf (EUnOp "!" (EVar "open")) (EApp (EApp (EApp (EVar "forkedIn") (EVar "tasks")) (EVar "around")) (EVar "task")) (EApp (EVar "panic") (ELit (LString "async: a task was spawned through a scope that has ended")))))
(DTypeSig true "spawnIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "spawnIn" ((PVar "owner") (PVar "child")) (EApp (EVar "Then") (ELam (PWild (PVar "next")) (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "enrolled") (EVar "owner")) (EVar "child"))) (ELam ((PVar "u")) (EApp (EVar "next") (ELit LUnit)))))))
(DTypeSig true "spawnTaskIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a"))))))
(DFunDef false "spawnTaskIn" ((PVar "owner") (PVar "act")) (EApp (EVar "Then") (ELam (PWild (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "startTask") (EVar "owner")) (EVar "act")) (EVar "next")))))))
(DTypeSig false "startTask" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "startTask" ((PVar "owner") (PVar "act") (PVar "next")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "enrolled") (EVar "owner")) (EApp (EApp (EApp (EVar "tracked") (EVar "done")) (EVar "cell")) (EVar "act")))) (ELam ((PVar "u")) (EApp (EVar "next") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))))
(DTypeSig true "cancelScope" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancelScope" ((PVar "owner")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "stopTasks") (EVar "owner"))))))
(DTypeSig true "joinScope" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "joinScope" ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "stillRunning") (EVar "owner"))))) (ELam ((PVar "waiting")) (EMatch (EVar "waiting") (arm (PCon "None") () (EApp (EVar "Done") (ELit LUnit))) (arm (PCon "Some" (PVar "idle")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "idle"))))) (ELam (PWild) (EApp (EVar "joinScope") (EVar "owner")))))))))
(DTypeSig false "stillRunning" (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "Event"))))
(DFunDef false "stillRunning" ((PCon "Scope" (PVar "tasks") PWild PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "running") (EVar "tasks")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "drained") (EVar "tasks")))))
(DTypeSig true "race" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "race" ((PList)) (EApp (EVar "checkpoint") (EApp (EVar "Done") (EVar "None"))))
(DFunDef false "race" ((PVar "tasks")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "startRace") (EVar "owner")) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "newEvent") (ELit LUnit))) (EVar "tasks")))))))
(DTypeSig false "startRace" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "startRace" ((PVar "owner") (PVar "won") (PVar "first") (PVar "tasks")) (ELetGroup ((lgb "enter" (clause ((PList)) (EApp (EVar "Done") (ELit LUnit))) (clause ((PCons (PVar "task") (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "spawnIn") (EVar "owner")) (EApp (EApp (EApp (EVar "racer") (EVar "won")) (EVar "first")) (EVar "task")))) (ELam (PWild) (EApp (EVar "enter") (EVar "rest"))))))) (EApp (EApp (EVar "deferThen") (EApp (EVar "enter") (EVar "tasks"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "first"))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "cancelScope") (EVar "owner"))) (ELam (PWild) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EUnOp "!" (EVar "won")))))))))))))
(DTypeSig false "racer" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "racer" ((PVar "won") (PVar "first") (PVar "task")) (EApp (EApp (EVar "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EApp (EVar "claim") (EVar "won")) (EVar "first")) (EVar "a"))))))))
(DTypeSig false "claim" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "claim" ((PVar "won") (PVar "first") (PVar "a")) (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "won"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "won")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "first")))) (ELit LUnit)))
(DTypeSig true "bracket" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "r")) (TyFun (TyFun (TyVar "r") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyFun (TyFun (TyVar "r") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "bracket" ((PVar "acquire") (PVar "release") (PVar "use")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "acquire")) (EVar "ctx")) (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "held") (EVar "ctx")) (EVar "next")) (ELam (PWild) (EApp (EVar "release") (EVar "r")))) (EApp (EVar "use") (EVar "r"))))))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "held" ((PVar "ctx") (PVar "next") (PVar "release") (PVar "use")) (EApp (EApp (EApp (EVar "steps") (EVar "use")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "unwind") (EVar "ctx")) (EApp (EVar "release") (ELit LUnit)))))))) (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "release") (ELit LUnit))) (EApp (EVar "calm") (EVar "ctx"))) (ELam (PWild) (EApp (EVar "next") (EVar "a")))))))
(DTypeSig false "unwind" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "unwind" ((PVar "ctx") (PVar "cleanup")) (EApp (EVar "stepTask") (EApp (EApp (EApp (EVar "steps") (EVar "cleanup")) (EApp (EVar "calm") (EVar "ctx"))) (ELam (PWild) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit))))))
(DTypeSig true "finally" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "finally" ((PVar "task") (PVar "cleanup")) (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "Done") (ELit LUnit))) (ELam (PWild) (EVar "cleanup"))) (ELam (PWild) (EVar "task"))))
(DTypeSig true "onCancel" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "onCancel" ((PVar "task") (PVar "cleanup")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "unwind") (EVar "ctx")) (EVar "cleanup"))))))) (EVar "next")))))
(DTypeSig true "shield" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "shield" ((PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EApp (EVar "calm") (EVar "ctx"))) (EVar "next")))))
(DTypeSig true "run" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "run" ((PVar "prog")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "main") (EApp (EApp (EApp (EVar "steps") (EApp (EApp (EVar "deferThen") (EVar "prog")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "storeResult") (EVar "cell")) (EVar "a"))))))) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop")))) (DoLet false false (PVar "sched") (EApp (EVar "newScheduler") (EVar "main"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "endWatching") (EVar "sched"))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: the program finished without producing a value"))) (EUnOp "!" (EVar "cell"))))))
(DTypeSig true "runMain" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "runMain" ((PVar "prog")) (EApp (EVar "run") (EVar "prog")))
(DTypeSig false "storeResult" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "storeResult" ((PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DData Private "Parked" ("e") ((variant "Parked" (ConNamed (field "order" (TyCon "Int")) (field "live" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "flags" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))) (field "due" (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))) (field "slot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resume" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Due" ("e") ((variant "Due" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))) ())
(DData Private "Alarm" ("e") ((variant "Alarm" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")) (TyApp (TyCon "Parked") (TyVar "e"))))) ())
(DData Private "Scheduler" ("e") ((variant "Scheduler" (ConNamed (field "front" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Step") (TyVar "e"))))) (field "back" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Step") (TyVar "e"))))) (field "queued" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parkings" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parked" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "woken" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))) (field "alarms" (TyApp (TyCon "Ref") (TyApp (TyCon "H.Heap") (TyApp (TyCon "Alarm") (TyVar "e"))))) (field "stale" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "polled" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))) (field "slots" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyApp (TyCon "Parked") (TyVar "e")))))) (field "spare" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "watching" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "watchSet" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "poller" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Poller") (TyVar "e"))))) (field "changes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Change")))) (field "unsent" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Private "Change" () ((variant "Watch" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "Unwatch" (ConPos (TyCon "Int")))) ())
(DTypeSig false "newScheduler" (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyApp (TyCon "Scheduler") (TyVar "e"))))
(DFunDef false "newScheduler" ((PVar "main")) (ERecordCreate "Scheduler" ((fa "front" (EApp (EVar "Ref") (EListLit (EVar "main")))) (fa "back" (EApp (EVar "Ref") (EListLit))) (fa "queued" (EApp (EVar "Ref") (ELit (LInt 1)))) (fa "parkings" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "parked" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "woken" (EApp (EVar "Ref") (EListLit))) (fa "alarms" (EApp (EVar "Ref") (EApp (EVar "H.emptyBy") (EVar "soonerAlarm")))) (fa "stale" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "polled" (EApp (EVar "Ref") (EListLit))) (fa "slots" (EApp (EVar "Ref") (EApp (EVar "fromList") (EListLit)))) (fa "spare" (EApp (EVar "Ref") (EListLit))) (fa "watching" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "watchSet" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "poller" (EApp (EVar "Ref") (EVar "None"))) (fa "changes" (EApp (EVar "Ref") (EListLit))) (fa "unsent" (EApp (EVar "Ref") (ELit (LInt 0)))))))
(DTypeSig false "soonerAlarm" (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyCon "Ordering"))))
(DFunDef false "soonerAlarm" ((PCon "Alarm" (PVar "a") PWild PWild) (PCon "Alarm" (PVar "b") PWild PWild)) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))
(DTypeSig false "popTask" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "popTask" ((PVar "sched")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "front")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "front")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "queued")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (EVar "t"))))) (arm (PList) () (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "back")) (arm (PList) () (EVar "None")) (arm (PVar "tasks") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "front")) (EApp (EVar "reverse") (EVar "tasks")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "back")) (EListLit))) (DoExpr (EApp (EVar "popTask") (EVar "sched")))))))))
(DTypeSig false "pushTask" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "pushTask" ((PVar "sched") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "back")) (EBinOp "::" (EVar "t") (EUnOp "!" (EFieldAccess (EVar "sched") "back"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "queued")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 1)))))))
(DTypeSig false "drive" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "drive" ((PVar "sched") (PVar "budget")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EApp (EVar "wake") (EVar "sched")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "sched") "queued"))))) (EMatch (EApp (EVar "popTask") (EVar "sched")) (arm (PCon "Some" (PVar "t")) () (EBlock (DoExpr (EApp (EApp (EVar "dispatch") (EVar "sched")) (EApp (EVar "stepTask") (EVar "t")))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 0))) (EApp (EVar "isEmpty") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "wake") (EVar "sched")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "sched") "queued"))))))))))
(DTypeSig false "stepTask" (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "stepTask" ((PCon "Next" (PVar "k"))) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "stepTask" ((PVar "other")) (EVar "other"))
(DTypeSig false "dispatch" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "dispatch" (PWild (PCon "Stop")) (ELit LUnit))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Next" (PVar "k"))) (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EVar "k"))))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Park" (PVar "ws") (PVar "k"))) (EApp (EApp (EApp (EVar "park") (EVar "sched")) (EVar "ws")) (EVar "k")))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Fork" (PVar "child") (PVar "k"))) (EBlock (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EVar "child"))) (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EVar "k"))))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyCon "Unit")))))
(DFunDef false "park" ((PVar "sched") (PVar "ws") (PVar "k")) (EBlock (DoLet false false (PVar "ready") (EApp (EApp (EVar "any") (EVar "eventIsSet")) (EVar "ws"))) (DoLet false false (PVar "task") (ERecordCreate "Parked" ((fa "order" (EUnOp "!" (EFieldAccess (EVar "sched") "parkings"))) (fa "live" (EApp (EVar "Ref") (EApp (EVar "not") (EVar "ready")))) (fa "flags" (EApp (EApp (EVar "flatMap") (EVar "flagsOf")) (EVar "ws"))) (fa "due" (EApp (EVar "earliest") (EVar "ws"))) (fa "slot" (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))) (fa "resume" (EVar "k"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parkings")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "parkings")) (ELit (LInt 1))))) (DoExpr (EIf (EVar "ready") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parked")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "enrol") (EVar "sched")) (EVar "task")) (EVar "ws"))))))))
(DTypeSig false "eventIsSet" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "eventIsSet" ((PCon "WaitEvent" (PVar "event"))) (EApp (EVar "isEventSet") (EVar "event")))
(DFunDef false "eventIsSet" (PWild) (EVar "False"))
(DTypeSig false "flagsOf" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))
(DFunDef false "flagsOf" ((PCon "WaitFlags" (PVar "flags"))) (EVar "flags"))
(DFunDef false "flagsOf" (PWild) (EListLit))
(DTypeSig false "earliest" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))))
(DFunDef false "earliest" ((PList)) (EVar "None"))
(DFunDef false "earliest" ((PCons (PCon "WaitUntil" (PVar "t") (PVar "timer")) (PVar "rest"))) (EMatch (EApp (EVar "earliest") (EVar "rest")) (arm (PCon "Some" (PCon "Due" (PVar "other") (PVar "clock"))) ((GBool (EBinOp "<" (EVar "other") (EVar "t")))) (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "other")) (EVar "clock")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "t")) (EVar "timer"))))))
(DFunDef false "earliest" ((PCons PWild (PVar "rest"))) (EApp (EVar "earliest") (EVar "rest")))
(DTypeSig false "enrol" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyCon "Unit")))))
(DFunDef false "enrol" ((PVar "sched") (PVar "task") (PVar "ws")) (EBlock (DoLet false false PWild (EMatch (EFieldAccess (EVar "task") "due") (arm (PCon "Some" (PCon "Due" (PVar "t") (PVar "timer"))) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EApp (EVar "H.push") (EApp (EApp (EApp (EVar "Alarm") (EVar "t")) (EVar "timer")) (EVar "task"))) (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "task") "flags")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "polled")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "polled")))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EVar "enrolWait") (EVar "sched")) (EVar "task"))) (EVar "ws")))))
(DTypeSig false "enrolWait" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitEvent" (PVar "event"))) (EApp (EApp (EVar "watch") (EVar "event")) (EApp (EApp (EVar "WatchTask") (EFieldAccess (EVar "task") "live")) (ELam (PWild) (EApp (EApp (EVar "wakeNow") (EVar "sched")) (EVar "task"))))))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitRead" (PVar "fd") (PVar "poller"))) (EApp (EApp (EApp (EApp (EApp (EVar "watchDescriptor") (EVar "sched")) (EVar "task")) (EVar "fd")) (ELit (LInt 1))) (EVar "poller")))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitWrite" (PVar "fd") (PVar "poller"))) (EApp (EApp (EApp (EApp (EApp (EVar "watchDescriptor") (EVar "sched")) (EVar "task")) (EVar "fd")) (ELit (LInt 2))) (EVar "poller")))
(DFunDef false "enrolWait" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "wakeNow" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "wakeNow" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))))))
(DTypeSig false "watchDescriptor" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Poller") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "watchDescriptor" ((PVar "sched") (PVar "task") (PVar "fd") (PVar "interest") (PVar "poller")) (EBlock (DoLet false false PWild (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "task") "slot")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "task") "slot")) (EApp (EApp (EVar "takeSlot") (EVar "sched")) (EVar "task"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "poller")) (EApp (EVar "Some") (EVar "poller")))) (DoExpr (EApp (EApp (EVar "tellPoller") (EVar "sched")) (EApp (EApp (EApp (EVar "Watch") (EUnOp "!" (EFieldAccess (EVar "task") "slot"))) (EVar "fd")) (EVar "interest"))))))
(DTypeSig false "tellPoller" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Change") (TyCon "Unit"))))
(DFunDef false "tellPoller" ((PVar "sched") (PVar "change")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "changes")) (EBinOp "::" (EVar "change") (EUnOp "!" (EFieldAccess (EVar "sched") "changes"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "unsent")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 1)))))))
(DTypeSig false "takeSlot" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "takeSlot" ((PVar "sched") (PVar "task")) (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "rest")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "spare")) (arm (PCons (PVar "slot") (PVar "rest")) () (ETuple (EVar "slot") (EVar "rest"))) (arm (PList) () (EApp (EVar "growSlots") (EVar "sched"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "spare")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watching")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EApp (EVar "Some") (EVar "task"))) (EUnOp "!" (EFieldAccess (EVar "sched") "slots")))) (DoExpr (EVar "slot"))))
(DTypeSig false "growSlots" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "growSlots" ((PVar "sched")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EFieldAccess (EVar "sched") "slots"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "old"))) (DoLet false false (PVar "grown") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EVar "max") (ELit (LInt 8))) (EBinOp "*" (EVar "size") (ELit (LInt 2))))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "old")) (ELit (LInt 0))) (EVar "grown")) (ELit (LInt 0))) (EVar "size"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "slots")) (EVar "grown"))) (DoExpr (ETuple (EVar "size") (ERangeList (EBinOp "+" (EVar "size") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "grown")) (ELit (LInt 1))) true)))))
(DTypeSig false "freeSlot" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "freeSlot" ((PVar "sched") (PVar "slot")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EVar "None")) (EUnOp "!" (EFieldAccess (EVar "sched") "slots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "spare")) (EBinOp "::" (EVar "slot") (EUnOp "!" (EFieldAccess (EVar "sched") "spare"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watching")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 1)))))))
(DTypeSig false "settle" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "settle" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "task") "live")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parked")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 1))))) (DoExpr (EMatch (EFieldAccess (EVar "task") "due") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "unpark" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "unpark" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "settle") (EVar "sched")) (EVar "task"))) (DoExpr (EIf (EBinOp ">=" (EUnOp "!" (EFieldAccess (EVar "task") "slot")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "tellPoller") (EVar "sched")) (EApp (EVar "Unwatch") (EUnOp "!" (EFieldAccess (EVar "task") "slot"))))) (DoExpr (EApp (EApp (EVar "freeSlot") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "task") "slot"))))) (ELit LUnit)))))
(DTypeSig false "wake" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "wake" ((PVar "sched") (PVar "block")) (EBlock (DoLet false false (PVar "soonest") (EApp (EVar "nextAlarm") (EVar "sched"))) (DoLet false false (PVar "now") (EApp (EVar "readNow") (EVar "soonest"))) (DoLet false false (PVar "fired") (EUnOp "!" (EFieldAccess (EVar "sched") "woken"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EListLit))) (DoLet false false (PVar "ready") (EApp (EApp (EVar "takePolled") (EVar "sched")) (EApp (EApp (EApp (EVar "takeDue") (EVar "sched")) (EVar "now")) (EVar "fired")))) (DoLet false false (PVar "idle") (EBinOp "&&" (EVar "block") (EApp (EVar "isEmpty") (EVar "ready")))) (DoLet false false PWild (EIf (EBinOp "&&" (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 0))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 64)))) (EApp (EVar "sendChanges") (EVar "sched")) (ELit LUnit))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EApp (EVar "pollTimeout") (EVar "idle")) (EVar "now")) (EVar "soonest"))) (DoLet false false (PVar "alsoReady") (EApp (EApp (EApp (EVar "askPoller") (EVar "sched")) (EVar "limit")) (EVar "ready"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "sched")) (EVar "alsoReady")))) (EIf (EVar "idle") (EApp (EApp (EVar "sleepThrough") (EVar "now")) (EVar "soonest")) (EApp (EApp (EVar "requeue") (EVar "sched")) (EVar "ready")))))))
(DTypeSig false "sendChanges" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "sendChanges" ((PVar "sched")) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "askPoller") (EVar "sched")) (ELit (LInt 0))) (EListLit))) (DoExpr (ELit LUnit))))
(DTypeSig false "nextAlarm" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))))
(DFunDef false "nextAlarm" ((PVar "sched")) (EMatch (EApp (EVar "H.peek") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PCon "Alarm" (PVar "t") (PVar "timer") (PVar "task"))) () (EIf (EUnOp "!" (EFieldAccess (EVar "task") "live")) (EBlock (DoExpr (EApp (EVar "dropStale") (EVar "sched"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "t")) (EVar "timer"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EVar "restOf") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (DoExpr (EApp (EVar "nextAlarm") (EVar "sched"))))))))
(DTypeSig false "restOf" (TyFun (TyApp (TyCon "H.Heap") (TyVar "a")) (TyApp (TyCon "H.Heap") (TyVar "a"))))
(DFunDef false "restOf" ((PVar "heap")) (EMatch (EApp (EVar "H.pop") (EVar "heap")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EVar "rest")) (arm (PCon "None") () (EVar "heap"))))
(DTypeSig false "dropStale" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "dropStale" ((PVar "sched")) (EIf (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 32))) (EBinOp ">" (EBinOp "*" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 2))) (EApp (EVar "H.size") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EApp (EVar "H.fromListBy") (EVar "soonerAlarm")) (EApp (EApp (EVar "filter") (EVar "alarmIsLive")) (EApp (EVar "toList") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 0))))) (ELit LUnit)))
(DTypeSig false "alarmIsLive" (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "alarmIsLive" ((PCon "Alarm" PWild PWild (PVar "task"))) (EUnOp "!" (EFieldAccess (EVar "task") "live")))
(DTypeSig false "takeDue" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e")))))))
(DFunDef false "takeDue" (PWild (PCon "None") (PVar "ready")) (EVar "ready"))
(DFunDef false "takeDue" ((PVar "sched") (PCon "Some" (PVar "now")) (PVar "ready")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EMatch (EApp (EVar "H.peek") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))) (arm (PCon "Some" (PCon "Alarm" (PVar "t") PWild (PVar "task"))) ((GBool (EBinOp "||" (EBinOp "<=" (EVar "t") (EVar "now")) (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live")))))) (EBlock (DoLet false false (PVar "wasLive") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EVar "restOf") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (DoLet false false PWild (EIf (EVar "wasLive") (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EIf (EVar "wasLive") (EBinOp "::" (EVar "task") (EVar "taken")) (EVar "taken")))))) (arm PWild () (EVar "taken")))))) (EApp (EVar "go") (EVar "ready"))))
(DTypeSig false "takePolled" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))
(DFunDef false "takePolled" ((PVar "sched") (PVar "ready")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "polled")) (arm (PVar "tasks") ((GBool (EApp (EApp (EVar "any") (EVar "flagStirs")) (EVar "tasks")))) (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EListLit)) (EVar "tasks"))) (arm PWild () (EVar "ready"))))
(DTypeSig false "flagStirs" (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "flagStirs" ((PVar "task")) (EBinOp "||" (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (EApp (EApp (EVar "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EFieldAccess (EVar "task") "flags"))))
(DTypeSig false "splitPolled" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "splitPolled" ((PVar "sched") (PVar "ready") (PVar "kept") (PList)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "polled")) (EApp (EVar "reverse") (EVar "kept")))) (DoExpr (EVar "ready"))))
(DFunDef false "splitPolled" ((PVar "sched") (PVar "ready") (PVar "kept") (PCons (PVar "task") (PVar "rest"))) (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EVar "kept")) (EVar "rest")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EFieldAccess (EVar "task") "flags")) (EBlock (DoExpr (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EBinOp "::" (EVar "task") (EVar "ready"))) (EVar "kept")) (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EBinOp "::" (EVar "task") (EVar "kept"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readNow" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Instant")))))
(DFunDef false "readNow" ((PCon "None")) (EVar "None"))
(DFunDef false "readNow" ((PCon "Some" (PCon "Due" PWild (PCon "Timer" (PVar "now") PWild)))) (EApp (EVar "Some") (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "sleepThrough" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sleepThrough" ((PCon "Some" (PVar "now")) (PCon "Some" (PCon "Due" (PVar "t") (PCon "Timer" PWild (PVar "sleepFor"))))) (EApp (EVar "sleepFor") (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t"))))
(DFunDef false "sleepThrough" (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: every remaining task is waiting on a task that can never finish (deadlock)"))))
(DTypeSig false "pollTimeout" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyCon "Int")))))
(DFunDef false "pollTimeout" ((PCon "False") PWild PWild) (ELit (LInt 0)))
(DFunDef false "pollTimeout" ((PCon "True") (PCon "Some" (PVar "now")) (PCon "Some" (PCon "Due" (PVar "t") PWild))) (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t")))
(DFunDef false "pollTimeout" ((PCon "True") PWild PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "millisUntil" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Int"))))
(DFunDef false "millisUntil" ((PVar "now") (PVar "t")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "+" (EApp (EVar "toMillis") (EApp (EApp (EVar "min") (EApp (EVar "hours") (ELit (LInt 24)))) (EApp (EApp (EVar "Instant.durationBetween") (EVar "now")) (EVar "t")))) (ELit (LInt 1)))))
(DTypeSig false "askPoller" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "askPoller" ((PVar "sched") (PVar "limit") (PVar "ready")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "poller")) (arm (PCon "None") () (EVar "ready")) (arm (PCon "Some" (PCon "Poller" (PVar "ask") PWild)) () (EBlock (DoLet false false (PVar "changes") (EApp (EVar "fromList") (EApp (EApp (EVar "changeWords") (EListLit)) (EUnOp "!" (EFieldAccess (EVar "sched") "changes"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "changes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ask") (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet"))) (EVar "changes")) (EVar "limit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "async: poll failed: ")) (EVar "e")))) (arm (PCon "Ok" (PVar "answer")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watchSet")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "answer")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "takeReported") (EVar "sched")) (EVar "answer")) (ELit (LInt 1))) (EVar "ready")))))))))))
(DTypeSig false "changeWords" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Change")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "changeWords" ((PVar "words") (PList)) (EVar "words"))
(DFunDef false "changeWords" ((PVar "words") (PCons (PCon "Watch" (PVar "slot") (PVar "fd") (PVar "interest")) (PVar "rest"))) (EApp (EApp (EVar "changeWords") (EBinOp "::" (EVar "slot") (EBinOp "::" (EVar "fd") (EBinOp "::" (EVar "interest") (EVar "words"))))) (EVar "rest")))
(DFunDef false "changeWords" ((PVar "words") (PCons (PCon "Unwatch" (PVar "slot")) (PVar "rest"))) (EApp (EApp (EVar "changeWords") (EBinOp "::" (EVar "slot") (EBinOp "::" (ELit (LInt 0)) (EBinOp "::" (ELit (LInt 0)) (EVar "words"))))) (EVar "rest")))
(DTypeSig false "takeReported" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "takeReported" ((PVar "sched") (PVar "answer") (PVar "first") (PVar "ready")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "taken")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "answer"))) (EVar "taken") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "answer"))) (DoExpr (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EUnOp "!" (EFieldAccess (EVar "sched") "slots"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "taken"))) (arm (PCon "Some" (PVar "task")) () (EBlock (DoExpr (EApp (EApp (EVar "settle") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EVar "freeSlot") (EVar "sched")) (EVar "slot"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "task") (EVar "taken"))))))))))))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "ready"))))
(DTypeSig false "requeue" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "requeue" ((PVar "sched") (PVar "tasks")) (EApp (EApp (EVar "pushEach") (EVar "sched")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "a") "order")) (EFieldAccess (EVar "b") "order")))) (EVar "tasks"))))
(DTypeSig false "pushEach" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "pushEach" (PWild (PList)) (ELit LUnit))
(DFunDef false "pushEach" ((PVar "sched") (PCons (PVar "task") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EFieldAccess (EVar "task") "resume")))) (DoExpr (EApp (EApp (EVar "pushEach") (EVar "sched")) (EVar "rest")))))
(DTypeSig false "endWatching" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "endWatching" ((PVar "sched")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "poller")) (arm (PCon "Some" (PCon "Poller" PWild (PVar "end"))) ((GBool (EBinOp "/=" (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet")) (ELit (LInt 0))))) (EApp (EVar "end") (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet")))) (arm PWild () (ELit LUnit))))
# MARK
(DUse false (UseGroup ("array") ((mem "fromList" false))))
(DUse false (UseAlias ("deque") "D"))
(DUse false (UseAlias ("heap") "H"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "reverse" false) (mem "sortBy" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "hours" false) (mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DData Private "Timer" ("e") ((variant "Timer" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Instant"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Private "Poller" ("e") ((variant "Poller" (ConPos (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))) ())
(DData Abstract "Wait" ("e") ((variant "WaitRead" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitWrite" (ConPos (TyCon "Int") (TyApp (TyCon "Poller") (TyVar "e")))) (variant "WaitUntil" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")))) (variant "WaitFlags" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))))) (variant "WaitEvent" (ConPos (TyCon "Event")))) ())
(DData Abstract "Event" () ((variant "Event" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyCon "Watching")) (TyCon "Lineage")))) ())
(DData Private "Watcher" () ((variant "WatchTask" (ConPos (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyCon "Unit") (TyCon "Unit")))) (variant "WatchChild" (ConPos (TyCon "Event")))) ())
(DData Private "Watching" () ((variant "Watching" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Watcher"))))) ())
(DData Private "Lineage" () ((variant "Root" (ConPos)) (variant "ChildOf" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DData Abstract "Async" ("e" "a") ((variant "Done" (ConPos (TyVar "a"))) (variant "Suspend" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Await" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Spawn" (ConPos (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))) (variant "Then" (ConPos (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Step" ("e") ((variant "Stop" (ConPos)) (variant "Next" (ConPos (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))) (variant "Park" (ConPos (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))) (variant "Fork" (ConPos (TyApp (TyCon "Step") (TyVar "e")) (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))) ())
(DData Private "Ctx" ("e") ((variant "Ctx" (ConNamed (field "stop" (TyApp (TyCon "Option") (TyCon "Event"))) (field "region" (TyApp (TyCon "Option") (TyCon "Region"))) (field "abort" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Region" () ((variant "Region" (ConPos (TyApp (TyCon "Option") (TyCon "Event")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Event"))) (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DTypeSig false "steps" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "steps" ((PCon "Done" (PVar "a")) PWild (PVar "next")) (EApp (EVar "next") (EVar "a")))
(DFunDef false "steps" ((PCon "Then" (PVar "task")) (PVar "ctx") (PVar "next")) (EApp (EApp (EVar "task") (EVar "ctx")) (EVar "next")))
(DFunDef false "steps" ((PCon "Suspend" (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DFunDef false "steps" ((PCon "Await" (PVar "ws") (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "parkIn") (EVar "ctx")) (EVar "ws")) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DFunDef false "steps" ((PCon "Spawn" (PVar "c") (PVar "t")) (PVar "ctx") (PVar "next")) (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "forked") (EVar "ctx")) (EVar "c"))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next")))))
(DTypeSig false "freeCtx" (TyFun (TyCon "Unit") (TyApp (TyCon "Ctx") (TyVar "e"))))
(DFunDef false "freeCtx" (PWild) (ERecordCreate "Ctx" ((fa "stop" (EVar "None")) (fa "region" (EVar "None")) (fa "abort" (ELam (PWild) (EVar "Stop"))))))
(DTypeSig false "calm" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyApp (TyCon "Ctx") (TyVar "e"))))
(DFunDef false "calm" ((PVar "ctx")) (ERecordCreate "Ctx" ((fa "stop" (EVar "None")) (fa "region" (EApp (EApp (EMethodRef "map") (EVar "unstoppable")) (EFieldAccess (EVar "ctx") "region"))) (fa "abort" (ELam (PWild) (EVar "Stop"))))))
(DTypeSig false "unstoppable" (TyFun (TyCon "Region") (TyCon "Region")))
(DFunDef false "unstoppable" ((PCon "Region" PWild (PVar "live") (PVar "idle") (PVar "cut"))) (EApp (EApp (EApp (EApp (EVar "Region") (EVar "None")) (EVar "live")) (EVar "idle")) (EVar "cut")))
(DTypeSig false "isCancelled" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "isCancelled" ((PVar "ctx")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "stop")) () (EApp (EVar "isEventSet") (EVar "stop")))))
(DTypeSig false "parkIn" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "parkIn" ((PVar "ctx") (PVar "ws") (PVar "k")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EApp (EVar "Park") (EVar "ws")) (EVar "k"))) (arm (PCon "Some" (PVar "stop")) () (EApp (EApp (EVar "Park") (EBinOp "::" (EApp (EVar "WaitEvent") (EVar "stop")) (EVar "ws"))) (ELam ((PVar "u")) (EIf (EApp (EVar "isEventSet") (EVar "stop")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "k") (EVar "u"))))))))
(DTypeSig false "unlessCancelled" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "unlessCancelled" ((PVar "t")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "t") (EVar "u"))) (EVar "ctx")) (EVar "next"))))))))
(DTypeSig false "forked" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "forked" ((PVar "ctx") (PVar "task")) (EMatch (EFieldAccess (EVar "ctx") "region") (arm (PCon "None") () (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop")))) (arm (PCon "Some" (PVar "region")) () (EApp (EApp (EApp (EVar "forkedIn") (EVar "region")) (EApp (EVar "Some") (EVar "region"))) (EVar "task")))))
(DTypeSig false "forkedIn" (TyFun (TyCon "Region") (TyFun (TyApp (TyCon "Option") (TyCon "Region")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "forkedIn" ((PVar "region") (PVar "inner") (PVar "task")) (EBlock (DoLet false false (PCon "Region" (PVar "stop") (PVar "live") PWild PWild) (EVar "region")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "live")) (EBinOp "+" (EUnOp "!" (EVar "live")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordCreate "Ctx" ((fa "stop" (EVar "stop")) (fa "region" (EVar "inner")) (fa "abort" (ELam (PWild) (EApp (EVar "cutShort") (EVar "region"))))))) (ELam (PWild) (EApp (EVar "left") (EVar "region")))))))
(DTypeSig false "left" (TyFun (TyCon "Region") (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "left" ((PCon "Region" PWild (PVar "live") (PVar "idle") PWild)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "live")) (EBinOp "-" (EUnOp "!" (EVar "live")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "live")) (ELit (LInt 0))) (EApp (EVar "wakeIdle") (EVar "idle")) (ELit LUnit))) (DoExpr (EVar "Stop"))))
(DTypeSig false "cutShort" (TyFun (TyCon "Region") (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "cutShort" ((PVar "region")) (EBlock (DoLet false false (PCon "Region" PWild PWild PWild (PVar "cut")) (EVar "region")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cut")) (EVar "True"))) (DoExpr (EApp (EVar "left") (EVar "region")))))
(DTypeSig false "wasCut" (TyFun (TyCon "Region") (TyCon "Bool")))
(DFunDef false "wasCut" ((PCon "Region" PWild PWild PWild (PVar "cut"))) (EUnOp "!" (EVar "cut")))
(DTypeSig false "wakeIdle" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "Event"))) (TyCon "Unit")))
(DFunDef false "wakeIdle" ((PVar "idle")) (EMatch (EUnOp "!" (EVar "idle")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "drained")) () (EApp (EVar "setEventInPlace") (EVar "drained")))))
(DTypeSig false "running" (TyFun (TyCon "Region") (TyCon "Int")))
(DFunDef false "running" ((PCon "Region" PWild (PVar "live") PWild PWild)) (EUnOp "!" (EVar "live")))
(DData Abstract "Task" ("a") ((variant "Task" (ConPos (TyCon "Event") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) ())
(DImpl true "DeferredMappable" ((TyCon "Async")) () ((im "deferMap" ((PVar "f") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EVar "next") (EApp (EVar "f") (EVar "a"))))))))))))
(DImpl true "DeferredApplicative" ((TyCon "Async")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "Done") (EVar "a"))) (im "deferAp" ((PVar "mf") (PVar "ma")) (EApp (EApp (EMethodRef "deferThen") (EVar "mf")) (ELam ((PVar "f")) (EApp (EApp (EMethodRef "deferMap") (EVar "f")) (EVar "ma")))))))
(DImpl true "DeferredThenable" ((TyCon "Async")) () ((im "deferThen" ((PVar "task") (PVar "k")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "k") (EVar "a"))) (EVar "ctx")) (EVar "next")))))))))))
(DTypeSig true "liftIO" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "liftIO" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig true "yield" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "yield" () (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (ELit LUnit))))))))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "sleepFrom") (EApp (EVar "Instant.now") (ELit LUnit))) (EVar "d")))))
(DTypeSig false "sleepFrom" (TyFun (TyCon "Instant") (TyFun (TyCon "Duration") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "sleepFrom" ((PVar "now") (PVar "d")) (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EVar "now"))))) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawn" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spawn" ((PVar "child")) (EApp (EApp (EVar "Spawn") (EVar "child")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "spawnTask" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))
(DFunDef false "spawnTask" ((PVar "act")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "spawnWith") (EApp (EVar "newEvent") (ELit LUnit))) (EApp (EVar "Ref") (EVar "None"))) (EVar "act")))))
(DTypeSig false "spawnWith" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnWith" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "Spawn") (EApp (EApp (EApp (EVar "tracked") (EVar "done")) (EVar "cell")) (EVar "act"))) (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))
(DTypeSig false "tracked" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "tracked" ((PVar "done") (PVar "cell") (PVar "act")) (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "done")))) (EApp (EApp (EMethodRef "deferThen") (EVar "act")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "finish") (EVar "done")) (EVar "cell")) (EVar "a"))))))))
(DTypeSig false "finish" (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "finish" ((PVar "done") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "done"))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitAny" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "awaitAny" ((PVar "waits")) (EApp (EApp (EVar "Await") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "Done") (ELit LUnit)))))
(DTypeSig true "awaitHandOff" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "awaitHandOff" ((PVar "served") (PVar "waits") (PVar "settle")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "handOffWake") (EVar "served")) (EVar "waits"))) (ELam (PWild) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EIf (EApp (EApp (EVar "unserved") (EVar "ctx")) (EVar "served")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (EApp (EVar "settle") (EVar "u")))))))))))
(DTypeSig false "handOffWake" (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "handOffWake" ((PVar "served") (PVar "waits")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EApp (EVar "Park") (EVar "waits")) (ELam ((PVar "u")) (EApp (EVar "next") (ELit LUnit))))) (arm (PCon "Some" (PVar "stop")) () (EApp (EApp (EVar "Park") (EBinOp "::" (EApp (EVar "WaitEvent") (EVar "stop")) (EVar "waits"))) (ELam ((PVar "u")) (EIf (EApp (EApp (EVar "unserved") (EVar "ctx")) (EVar "served")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (ELit LUnit))))))))))
(DTypeSig false "unserved" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyCon "Unit") (TyCon "Bool")) (TyCon "Bool"))))
(DFunDef false "unserved" ((PVar "ctx") (PVar "served")) (EBinOp "&&" (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EVar "not") (EApp (EVar "served") (ELit LUnit)))))
(DTypeSig true "waitRead" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitRead" ((PVar "fd")) (EApp (EApp (EVar "WaitRead") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig true "waitWrite" (TyFun (TyCon "Int") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitWrite" ((PVar "fd")) (EApp (EApp (EVar "WaitWrite") (EVar "fd")) (EVar "systemPoller")))
(DTypeSig false "systemPoller" (TyApp (TyCon "Poller") (TyRow ("Clock") (Some "e"))))
(DFunDef false "systemPoller" () (EApp (EApp (EVar "Poller") (ELam ((PVar "set") (PVar "changes") (PVar "timeout")) (EApp (EApp (EApp (EVar "ioWatch") (EVar "set")) (EVar "changes")) (EVar "timeout")))) (ELam ((PVar "set")) (EApp (EVar "ioWatchEnd") (EVar "set")))))
(DTypeSig true "waitFlag" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitFlag" ((PVar "flag")) (EApp (EVar "WaitFlags") (EListLit (EVar "flag"))))
(DTypeSig true "waitAnyFlag" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool"))) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitAnyFlag" ((PVar "flags")) (EApp (EVar "WaitFlags") (EVar "flags")))
(DTypeSig true "newEvent" (TyFun (TyCon "Unit") (TyCon "Event")))
(DFunDef false "newEvent" (PWild) (EApp (EApp (EApp (EVar "Event") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (EVar "Root")))
(DTypeSig true "childEvent" (TyFun (TyCon "Event") (TyCon "Event")))
(DFunDef false "childEvent" ((PVar "parent")) (EApp (EApp (EApp (EVar "Event") (EApp (EVar "Ref") (EVar "False"))) (EApp (EVar "Ref") (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (EApp (EApp (EVar "ChildOf") (EVar "parent")) (EApp (EVar "Ref") (EVar "False")))))
(DTypeSig true "isEventSet" (TyFun (TyCon "Event") (TyCon "Bool")))
(DFunDef false "isEventSet" ((PCon "Event" (PVar "set") PWild (PCon "Root"))) (EUnOp "!" (EVar "set")))
(DFunDef false "isEventSet" ((PCon "Event" (PVar "set") PWild (PCon "ChildOf" (PVar "parent") (PVar "named")))) (EBinOp "||" (EUnOp "!" (EVar "set")) (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "named"))) (EApp (EVar "isEventSet") (EVar "parent")))))
(DTypeSig true "setEventInPlace" (TyFun (TyCon "Event") (TyCon "Unit")))
(DFunDef false "setEventInPlace" ((PVar "event")) (EApp (EVar "setEach") (EListLit (EVar "event"))))
(DTypeSig false "setEach" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Unit")))
(DFunDef false "setEach" ((PList)) (ELit LUnit))
(DFunDef false "setEach" ((PCons (PCon "Event" (PVar "set") (PVar "watching") PWild) (PVar "rest"))) (EIf (EUnOp "!" (EVar "set")) (EApp (EVar "setEach") (EVar "rest")) (EBlock (DoLet false false (PCon "Watching" PWild (PVar "watchers")) (EUnOp "!" (EVar "watching"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "set")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "watchersKept")) (EListLit)))) (DoExpr (EApp (EVar "setEach") (EApp (EApp (EVar "tell") (EVar "rest")) (EVar "watchers")))))))
(DTypeSig false "tell" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyFun (TyApp (TyCon "List") (TyCon "Watcher")) (TyApp (TyCon "List") (TyCon "Event")))))
(DFunDef false "tell" ((PVar "events") (PList)) (EVar "events"))
(DFunDef false "tell" ((PVar "events") (PCons (PCon "WatchTask" (PVar "live") (PVar "wake")) (PVar "rest"))) (EBlock (DoLet false false PWild (EIf (EUnOp "!" (EVar "live")) (EApp (EVar "wake") (ELit LUnit)) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "tell") (EVar "events")) (EVar "rest")))))
(DFunDef false "tell" ((PVar "events") (PCons (PCon "WatchChild" (PVar "child")) (PVar "rest"))) (EApp (EApp (EVar "tell") (EBinOp "::" (EVar "child") (EVar "events"))) (EVar "rest")))
(DTypeSig true "waitEvent" (TyFun (TyCon "Event") (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitEvent" ((PVar "event")) (EApp (EVar "WaitEvent") (EVar "event")))
(DTypeSig false "watchersKept" (TyCon "Int"))
(DFunDef false "watchersKept" () (ELit (LInt 8)))
(DTypeSig false "watch" (TyFun (TyCon "Event") (TyFun (TyCon "Watcher") (TyCon "Unit"))))
(DFunDef false "watch" ((PVar "event") (PVar "watcher")) (EBlock (DoLet false false (PCon "Event" PWild (PVar "watching") (PVar "lineage")) (EVar "event")) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "watching"))) (EVar "watcher")))) (DoExpr (EMatch (EVar "lineage") (arm (PCon "ChildOf" (PVar "parent") (PVar "named")) ((GBool (EApp (EVar "not") (EUnOp "!" (EVar "named"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "named")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "watch") (EVar "parent")) (EApp (EVar "WatchChild") (EVar "event")))))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "joined" (TyFun (TyCon "Watching") (TyFun (TyCon "Watcher") (TyCon "Watching"))))
(DFunDef false "joined" ((PCon "Watching" (PVar "room") (PVar "watchers")) (PVar "watcher")) (EIf (EBinOp ">" (EVar "room") (ELit (LInt 0))) (EApp (EApp (EVar "Watching") (EBinOp "-" (EVar "room") (ELit (LInt 1)))) (EBinOp "::" (EVar "watcher") (EVar "watchers"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (EVar "stillWaits")) (EVar "watchers"))) (DoExpr (EApp (EApp (EVar "Watching") (EApp (EApp (EMethodRef "max") (EVar "watchersKept")) (EApp (EMethodRef "length") (EVar "kept")))) (EBinOp "::" (EVar "watcher") (EVar "kept")))))))
(DTypeSig false "stillWaits" (TyFun (TyCon "Watcher") (TyCon "Bool")))
(DFunDef false "stillWaits" ((PCon "WatchTask" (PVar "live") PWild)) (EUnOp "!" (EVar "live")))
(DFunDef false "stillWaits" ((PCon "WatchChild" (PVar "child"))) (EApp (EVar "anyWaits") (EListLit (EVar "child"))))
(DTypeSig false "anyWaits" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Bool")))
(DFunDef false "anyWaits" ((PList)) (EVar "False"))
(DFunDef false "anyWaits" ((PAs "path" (PCons (PCon "Event" PWild (PVar "watching") (PVar "lineage")) (PVar "above")))) (EMatch (EUnOp "!" (EVar "watching")) (arm (PCon "Watching" PWild (PList)) () (EBlock (DoExpr (EApp (EVar "forget") (EVar "lineage"))) (DoExpr (EApp (EVar "dropFirst") (EVar "above"))) (DoExpr (EApp (EVar "anyWaits") (EVar "above"))))) (arm (PCon "Watching" (PVar "room") (PCons (PVar "first") (PVar "rest"))) () (EMatch (EVar "first") (arm (PCon "WatchChild" (PVar "child")) () (EApp (EVar "anyWaits") (EBinOp "::" (EVar "child") (EVar "path")))) (arm (PCon "WatchTask" (PVar "live") PWild) () (EIf (EUnOp "!" (EVar "live")) (EVar "True") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "room")) (EVar "rest")))) (DoExpr (EApp (EVar "anyWaits") (EVar "path"))))))))))
(DTypeSig false "forget" (TyFun (TyCon "Lineage") (TyCon "Unit")))
(DFunDef false "forget" ((PCon "Root")) (ELit LUnit))
(DFunDef false "forget" ((PCon "ChildOf" PWild (PVar "named"))) (EApp (EApp (EVar "$setRef") (EVar "named")) (EVar "False")))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyCon "Unit")))
(DFunDef false "dropFirst" ((PList)) (ELit LUnit))
(DFunDef false "dropFirst" ((PCons (PCon "Event" PWild (PVar "watching") PWild) PWild)) (EMatch (EUnOp "!" (EVar "watching")) (arm (PCon "Watching" PWild (PList)) () (ELit LUnit)) (arm (PCon "Watching" (PVar "room") (PCons PWild (PVar "rest"))) () (EApp (EApp (EVar "$setRef") (EVar "watching")) (EApp (EApp (EVar "Watching") (EVar "room")) (EVar "rest"))))))
(DTypeSig true "waitAt" (TyFun (TyCon "Instant") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))
(DFunDef false "waitAt" ((PVar "instant")) (EApp (EApp (EVar "WaitUntil") (EVar "instant")) (EApp (EApp (EVar "Timer") (ELam ((PVar "u")) (EApp (EVar "Instant.now") (ELit LUnit)))) (ELam ((PVar "ms")) (EApp (EVar "sleepMs") (EVar "ms"))))))
(DTypeSig true "await" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "await" ((PVar "t")) (EApp (EVar "checkpoint") (EApp (EApp (EVar "Await") (EListLit (EApp (EVar "waitTask") (EVar "t")))) (ELam ((PVar "u")) (EApp (EVar "awaitResume") (EVar "t"))))))
(DTypeSig false "taskDone" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyCon "Event")))
(DFunDef false "taskDone" ((PCon "Task" (PVar "done") PWild)) (EVar "done"))
(DTypeSig true "waitTask" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Wait") (TyVar "e"))))
(DFunDef false "waitTask" ((PVar "t")) (EApp (EVar "waitEvent") (EApp (EVar "taskDone") (EVar "t"))))
(DTypeSig true "finished" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "finished" ((PCon "Task" PWild (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DTypeSig false "awaitResume" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "awaitResume" ((PCon "Task" (PVar "done") (PVar "cell"))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "Done") (EVar "a"))) (arm (PCon "None") () (EIf (EApp (EVar "isEventSet") (EVar "done")) (EVar "awaitedCancelled") (EApp (EVar "await") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell")))))))
(DTypeSig false "awaitedCancelled" (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))
(DFunDef false "awaitedCancelled" () (EApp (EVar "Then") (ELam (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: `await` on a task that was cancelled; `Task.join` answers `None` for such a task"))))))
(DTypeSig true "wasCancelled" (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "wasCancelled" ((PCon "Task" (PVar "done") (PVar "cell"))) (EBinOp "&&" (EApp (EVar "isEventSet") (EVar "done")) (EApp (EVar "isNone") (EUnOp "!" (EVar "cell")))))
(DTypeSig true "concurrent" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "concurrent" ((PVar "asyncs")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "spawnAll") (EVar "owner")) (EVar "asyncs"))) (ELam ((PVar "ts")) (EApp (EApp (EVar "awaitAll") (EListLit)) (EVar "ts")))))))
(DTypeSig false "spawnAll" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a")))))))
(DFunDef false "spawnAll" ((PVar "owner") (PVar "asyncs")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PVar "acc") (PCons (PVar "a") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "spawnTaskIn") (EVar "owner")) (EVar "a"))) (ELam ((PVar "t")) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "t") (EVar "acc"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "asyncs"))))
(DTypeSig false "awaitAll" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Task") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "awaitAll" ((PVar "acc") (PList)) (EApp (EVar "Done") (EApp (EVar "reverse") (EVar "acc"))))
(DFunDef false "awaitAll" ((PVar "acc") (PCons (PVar "t") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam ((PVar "a")) (EApp (EApp (EVar "awaitAll") (EBinOp "::" (EVar "a") (EVar "acc"))) (EVar "rest")))))
(DTypeSig true "concurrentAtMost" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "concurrentAtMost" (PWild (PList)) (EApp (EVar "checkpoint") (EApp (EVar "Done") (EListLit))))
(DFunDef false "concurrentAtMost" ((PVar "limit") (PVar "asyncs")) (EApp (EVar "checkpoint") (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "startPool") (EVar "limit")) (EVar "asyncs"))))))
(DTypeSig false "startPool" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "startPool" ((PVar "limit") (PVar "asyncs")) (EBlock (DoLet false false (PTuple (PVar "cells") (PVar "jobs")) (EApp (EApp (EApp (EVar "allotCells") (EListLit)) (EListLit)) (EVar "asyncs"))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EVar "jobs"))) (DoLet false false (PVar "workers") (EApp (EApp (EVar "replicate") (EApp (EApp (EMethodRef "min") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "limit"))) (EApp (EMethodRef "length") (EVar "asyncs")))) (EApp (EVar "workerLoop") (EVar "queue")))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "concurrent") (EVar "workers"))) (ELam (PWild) (EApp (EVar "Done") (EApp (EApp (EVar "readCells") (EListLit)) (EVar "cells"))))))))
(DTypeSig false "allotCells" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))))))))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PList)) (ETuple (EApp (EVar "reverse") (EVar "cells")) (EApp (EVar "reverse") (EVar "jobs"))))
(DFunDef false "allotCells" ((PVar "cells") (PVar "jobs") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "allotCells") (EBinOp "::" (EVar "cell") (EVar "cells"))) (EBinOp "::" (ETuple (EVar "t") (EVar "cell")) (EVar "jobs"))) (EVar "rest")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "readCells" ((PVar "acc") (PList)) (EApp (EVar "reverse") (EVar "acc")))
(DFunDef false "readCells" ((PVar "acc") (PCons (PVar "c") (PVar "rest"))) (EApp (EApp (EVar "readCells") (EBinOp "::" (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: a pooled task finished without a value"))) (EUnOp "!" (EVar "c"))) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "workerLoop" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerLoop" ((PVar "queue")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "workerStep") (EVar "queue")))))
(DTypeSig false "workerStep" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "workerStep" ((PVar "queue")) (EMatch (EUnOp "!" (EVar "queue")) (arm (PList) () (EApp (EVar "Done") (ELit LUnit))) (arm (PCons (PTuple (PVar "task") (PVar "cell")) (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EVar "rest"))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "storeAndContinue") (EVar "queue")) (EVar "cell")) (EVar "a")))))))))))
(DTypeSig false "storeAndContinue" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a")))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "storeAndContinue" ((PVar "queue") (PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "workerLoop") (EVar "queue")))))
(DData Abstract "Semaphore" () ((variant "Semaphore" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "D.Deque") (TyCon "Event"))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "newSemaphore" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Semaphore"))))
(DFunDef false "newSemaphore" ((PVar "n")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "freshSemaphore") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "n")))))))
(DTypeSig false "freshSemaphore" (TyFun (TyCon "Int") (TyCon "Semaphore")))
(DFunDef false "freshSemaphore" ((PVar "n")) (EApp (EApp (EApp (EVar "Semaphore") (EApp (EVar "Ref") (EVar "n"))) (EApp (EVar "Ref") (EApp (EVar "D.fromList") (EListLit)))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "withPermit" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "withPermit" ((PVar "sem") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "acquirePermit") (EVar "sem"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EVar "givePermit") (EVar "sem")))) (EVar "task"))) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "releasePermit") (EVar "sem")) (EVar "a")))))))))
(DTypeSig false "acquirePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "acquirePermit" ((PVar "sem")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "takePermit") (EVar "sem")))))
(DTypeSig false "takePermit" (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "takePermit" ((PVar "sem")) (EBlock (DoLet false false (PCon "Semaphore" (PVar "free") (PVar "waiting") PWild) (EVar "sem")) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EVar "free")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "-" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))) (EBlock (DoLet false false (PVar "turn") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EApp (EVar "D.pushBack") (EVar "turn")) (EUnOp "!" (EVar "waiting"))))) (DoExpr (EApp (EApp (EVar "undoing") (ELam (PWild) (EApp (EApp (EVar "giveUpTurn") (EVar "sem")) (EVar "turn")))) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "turn")))))))))))
(DTypeSig false "giveUpTurn" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "giveUpTurn" ((PVar "sem") (PVar "turn")) (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EApp (EVar "givePermit") (EVar "sem")) (EApp (EApp (EVar "leaveLine") (EVar "sem")) (EVar "turn"))))
(DTypeSig false "leaveLine" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Event") (TyCon "Unit"))))
(DFunDef false "leaveLine" ((PCon "Semaphore" PWild (PVar "waiting") (PVar "gaveUp")) (PVar "turn")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EVar "turn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EBinOp "+" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 2))) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EApp (EVar "D.fromList") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "t"))))) (EApp (EMethodRef "toList") (EUnOp "!" (EVar "waiting"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (ELit (LInt 0))))) (ELit LUnit)))))
(DTypeSig false "releasePermit" (TyFun (TyCon "Semaphore") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "releasePermit" ((PVar "sem") (PVar "a")) (EBlock (DoExpr (EApp (EVar "givePermit") (EVar "sem"))) (DoExpr (EApp (EVar "Done") (EVar "a")))))
(DTypeSig false "givePermit" (TyFun (TyCon "Semaphore") (TyCon "Unit")))
(DFunDef false "givePermit" ((PVar "sem")) (EBlock (DoLet false false (PCon "Semaphore" (PVar "free") (PVar "waiting") (PVar "gaveUp")) (EVar "sem")) (DoExpr (EMatch (EApp (EVar "D.popFront") (EUnOp "!" (EVar "waiting"))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "free")) (EBinOp "+" (EUnOp "!" (EVar "free")) (ELit (LInt 1))))) (arm (PCon "Some" (PTuple (PVar "turn") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "waiting")) (EVar "rest"))) (DoExpr (EIf (EApp (EVar "isEventSet") (EVar "turn")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gaveUp")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EUnOp "!" (EVar "gaveUp")) (ELit (LInt 1)))))) (DoExpr (EApp (EVar "givePermit") (EVar "sem")))) (EApp (EVar "setEventInPlace") (EVar "turn"))))))))))
(DTypeSig true "checkpoint" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "checkpoint" ((PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig true "attempt" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "attempt" ((PVar "act")) (EApp (EVar "unlessCancelled") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "act") (EVar "u"))))))
(DTypeSig false "undoing" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "undoing" ((PVar "undo") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "undoThen") (EVar "undo")) (EFieldAccess (EVar "ctx") "abort"))))))) (EVar "next")))))
(DTypeSig false "undoThen" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "undoThen" ((PVar "undo") (PVar "abort")) (EBlock (DoExpr (EApp (EVar "undo") (ELit LUnit))) (DoExpr (EApp (EVar "abort") (ELit LUnit)))))
(DTypeSig true "until" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "until" ((PVar "trigger") (PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EApp (EVar "enterRegion") (EVar "trigger")) (EVar "task")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig true "timeout" (TyFun (TyCon "Duration") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "timeout" ((PVar "d") (PVar "task")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "until") (EApp (EVar "waitAt") (EApp (EApp (EVar "Instant.shift") (EVar "d")) (EApp (EVar "Instant.now") (ELit LUnit))))) (EVar "task")))))
(DData Private "Open" ("e" "a") ((variant "Open" (ConNamed (field "around" (TyApp (TyCon "Ctx") (TyVar "e"))) (field "stop" (TyCon "Event")) (field "over" (TyCon "Event")) (field "tasks" (TyCon "Region")) (field "next" (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DTypeSig false "enterRegion" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "enterRegion" ((PVar "trigger") (PVar "task") (PVar "ctx") (PVar "next")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "eventUnder") (EVar "ctx"))) (DoLet false false (PVar "tasks") (EApp (EApp (EApp (EApp (EVar "Region") (EApp (EVar "Some") (EVar "stop"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "False")))) (DoLet false false (PVar "region") (ERecordCreate "Open" ((fa "around" (EVar "ctx")) (fa "stop" (EVar "stop")) (fa "over" (EApp (EVar "newEvent") (ELit LUnit))) (fa "tasks" (EVar "tasks")) (fa "next" (EVar "next"))))) (DoLet false false (PVar "inner") (ERecordCreate "Ctx" ((fa "stop" (EApp (EVar "Some") (EVar "stop"))) (fa "region" (EApp (EVar "Some") (EVar "tasks"))) (fa "abort" (ELam (PWild) (EApp (EVar "leaveRegion") (EVar "region"))))))) (DoExpr (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "Park") (EListLit (EVar "trigger") (EApp (EVar "WaitEvent") (EFieldAccess (EVar "region") "over")))) (ELam ((PVar "u")) (EApp (EVar "cancelUnlessOver") (EVar "region"))))) (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EVar "inner")) (ELam ((PVar "a")) (EApp (EVar "Next") (ELam ((PVar "u2")) (EApp (EApp (EVar "endRegion") (EVar "region")) (EVar "a")))))))))))
(DTypeSig false "eventUnder" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyCon "Event")))
(DFunDef false "eventUnder" ((PVar "ctx")) (EMatch (EFieldAccess (EVar "ctx") "stop") (arm (PCon "None") () (EApp (EVar "newEvent") (ELit LUnit))) (arm (PCon "Some" (PVar "parent")) () (EApp (EVar "childEvent") (EVar "parent")))))
(DTypeSig false "cancelUnlessOver" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Step") (TyVar "e"))))
(DFunDef false "cancelUnlessOver" ((PVar "region")) (EBlock (DoExpr (EIf (EApp (EVar "isEventSet") (EFieldAccess (EVar "region") "over")) (ELit LUnit) (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "stop")))) (DoExpr (EVar "Stop"))))
(DTypeSig false "endRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "endRegion" ((PVar "region") (PVar "a")) (EIf (EBinOp "==" (EApp (EVar "running") (EFieldAccess (EVar "region") "tasks")) (ELit (LInt 0))) (EApp (EApp (EVar "answerRegion") (EVar "region")) (EVar "a")) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EFieldAccess (EVar "region") "tasks"))))) (ELam ((PVar "u")) (EApp (EApp (EVar "answerRegion") (EVar "region")) (EVar "a"))))))
(DTypeSig false "answerRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "answerRegion" ((PVar "region") (PVar "a")) (EIf (EApp (EVar "wasCut") (EFieldAccess (EVar "region") "tasks")) (EApp (EVar "closeRegion") (EVar "region")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "over"))) (DoExpr (EApp (EFieldAccess (EVar "region") "next") (EApp (EVar "Some") (EVar "a")))))))
(DTypeSig false "leaveRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "leaveRegion" ((PVar "region")) (EIf (EBinOp "==" (EApp (EVar "running") (EFieldAccess (EVar "region") "tasks")) (ELit (LInt 0))) (EApp (EVar "closeRegion") (EVar "region")) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EFieldAccess (EVar "region") "tasks"))))) (ELam ((PVar "u")) (EApp (EVar "closeRegion") (EVar "region"))))))
(DTypeSig false "closeRegion" (TyFun (TyApp (TyApp (TyCon "Open") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "closeRegion" ((PVar "region")) (EBlock (DoExpr (EApp (EVar "setEventInPlace") (EFieldAccess (EVar "region") "over"))) (DoExpr (EIf (EApp (EVar "isCancelled") (EFieldAccess (EVar "region") "around")) (EApp (EFieldAccess (EFieldAccess (EVar "region") "around") "abort") (ELit LUnit)) (EApp (EFieldAccess (EVar "region") "next") (EVar "None"))))))
(DTypeSig false "drained" (TyFun (TyCon "Region") (TyCon "Event")))
(DFunDef false "drained" ((PCon "Region" PWild PWild (PVar "idle") PWild)) (EMatch (EUnOp "!" (EVar "idle")) (arm (PCon "Some" (PVar "event")) ((GBool (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "event"))))) (EVar "event")) (arm PWild () (EBlock (DoLet false false (PVar "event") (EApp (EVar "newEvent") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "idle")) (EApp (EVar "Some") (EVar "event")))) (DoExpr (EVar "event"))))))
(DData Abstract "Scope" () ((variant "Scope" (ConPos (TyCon "Region") (TyApp (TyCon "Option") (TyCon "Region")) (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyCon "Ref") (TyCon "Bool"))))) ())
(DTypeSig true "scope" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "scope" ((PVar "body")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EIf (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EApp (EApp (EVar "openScope") (EVar "body")) (EVar "ctx")) (EVar "next"))))))
(DTypeSig false "openScope" (TyFun (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "openScope" ((PVar "body") (PVar "ctx") (PVar "next")) (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EApp (EApp (EVar "Region") (EApp (EVar "Some") (EApp (EVar "eventUnder") (EVar "ctx")))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "False")))) (DoLet false false (PVar "owner") (EApp (EApp (EApp (EApp (EVar "Scope") (EVar "tasks")) (EFieldAccess (EVar "ctx") "region")) (EApp (EVar "Ref") (EVar "True"))) (EApp (EVar "Ref") (EVar "False")))) (DoExpr (EApp (EApp (EApp (EVar "steps") (EApp (EVar "body") (EVar "owner"))) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "leaveScope") (EVar "owner")) (EVar "ctx"))))))) (ELam ((PVar "a")) (EApp (EApp (EVar "whenEmpty") (EVar "owner")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "endScope") (EVar "owner")) (EVar "ctx")) (EVar "next")) (EVar "a")))))))))
(DTypeSig false "endScope" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "endScope" ((PCon "Scope" (PVar "tasks") PWild PWild (PVar "dismissed")) (PVar "ctx") (PVar "next") (PVar "a")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isCancelled") (EVar "ctx")) (EApp (EVar "wasCut") (EVar "tasks"))) (EApp (EVar "not") (EUnOp "!" (EVar "dismissed")))) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit)) (EApp (EVar "next") (EVar "a"))))
(DTypeSig false "leaveScope" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "leaveScope" ((PVar "owner") (PVar "ctx")) (EApp (EApp (EVar "whenEmpty") (EVar "owner")) (EFieldAccess (EVar "ctx") "abort")))
(DTypeSig false "whenEmpty" (TyFun (TyCon "Scope") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "whenEmpty" ((PCon "Scope" (PVar "tasks") PWild (PVar "open") PWild) (PVar "k")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp "==" (EApp (EVar "running") (EVar "tasks")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "open")) (EVar "False"))) (DoExpr (EApp (EVar "k") (ELit LUnit)))) (EApp (EApp (EVar "Park") (EListLit (EApp (EVar "WaitEvent") (EApp (EVar "drained") (EVar "tasks"))))) (EVar "go")))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "stopTasks" (TyFun (TyCon "Scope") (TyCon "Unit")))
(DFunDef false "stopTasks" ((PCon "Scope" (PCon "Region" (PVar "stop") PWild PWild PWild) PWild PWild (PVar "dismissed"))) (EMatch (EVar "stop") (arm (PCon "Some" (PVar "event")) () (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEventSet") (EVar "event"))) (EApp (EApp (EVar "$setRef") (EVar "dismissed")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "event"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "enrolled" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "enrolled" ((PCon "Scope" (PVar "tasks") (PVar "around") (PVar "open") PWild) (PVar "task")) (EIf (EUnOp "!" (EVar "open")) (EApp (EApp (EApp (EVar "forkedIn") (EVar "tasks")) (EVar "around")) (EVar "task")) (EApp (EVar "panic") (ELit (LString "async: a task was spawned through a scope that has ended")))))
(DTypeSig true "spawnIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "spawnIn" ((PVar "owner") (PVar "child")) (EApp (EVar "Then") (ELam (PWild (PVar "next")) (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "enrolled") (EVar "owner")) (EVar "child"))) (ELam ((PVar "u")) (EApp (EVar "next") (ELit LUnit)))))))
(DTypeSig true "spawnTaskIn" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Task") (TyVar "a"))))))
(DFunDef false "spawnTaskIn" ((PVar "owner") (PVar "act")) (EApp (EVar "Then") (ELam (PWild (PVar "next")) (EApp (EVar "Next") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "startTask") (EVar "owner")) (EVar "act")) (EVar "next")))))))
(DTypeSig false "startTask" (TyFun (TyCon "Scope") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Task") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))
(DFunDef false "startTask" ((PVar "owner") (PVar "act") (PVar "next")) (EBlock (DoLet false false (PVar "done") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (EApp (EApp (EVar "Fork") (EApp (EApp (EVar "enrolled") (EVar "owner")) (EApp (EApp (EApp (EVar "tracked") (EVar "done")) (EVar "cell")) (EVar "act")))) (ELam ((PVar "u")) (EApp (EVar "next") (EApp (EApp (EVar "Task") (EVar "done")) (EVar "cell"))))))))
(DTypeSig true "cancelScope" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "cancelScope" ((PVar "owner")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EVar "stopTasks") (EVar "owner"))))))
(DTypeSig true "joinScope" (TyFun (TyCon "Scope") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "joinScope" ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EApp (EVar "stillRunning") (EVar "owner"))))) (ELam ((PVar "waiting")) (EMatch (EVar "waiting") (arm (PCon "None") () (EApp (EVar "Done") (ELit LUnit))) (arm (PCon "Some" (PVar "idle")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "idle"))))) (ELam (PWild) (EApp (EVar "joinScope") (EVar "owner")))))))))
(DTypeSig false "stillRunning" (TyFun (TyCon "Scope") (TyApp (TyCon "Option") (TyCon "Event"))))
(DFunDef false "stillRunning" ((PCon "Scope" (PVar "tasks") PWild PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "running") (EVar "tasks")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "drained") (EVar "tasks")))))
(DTypeSig true "race" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "race" ((PList)) (EApp (EVar "checkpoint") (EApp (EVar "Done") (EVar "None"))))
(DFunDef false "race" ((PVar "tasks")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "startRace") (EVar "owner")) (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "newEvent") (ELit LUnit))) (EVar "tasks")))))))
(DTypeSig false "startRace" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "startRace" ((PVar "owner") (PVar "won") (PVar "first") (PVar "tasks")) (ELetGroup ((lgb "enter" (clause ((PList)) (EApp (EVar "Done") (ELit LUnit))) (clause ((PCons (PVar "task") (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "spawnIn") (EVar "owner")) (EApp (EApp (EApp (EVar "racer") (EVar "won")) (EVar "first")) (EVar "task")))) (ELam (PWild) (EApp (EVar "enter") (EVar "rest"))))))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "enter") (EVar "tasks"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "first"))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "cancelScope") (EVar "owner"))) (ELam (PWild) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EUnOp "!" (EVar "won")))))))))))))
(DTypeSig false "racer" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "racer" ((PVar "won") (PVar "first") (PVar "task")) (EApp (EApp (EMethodRef "deferThen") (EVar "task")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EVar "Done") (EApp (EApp (EApp (EVar "claim") (EVar "won")) (EVar "first")) (EVar "a"))))))))
(DTypeSig false "claim" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyCon "Event") (TyFun (TyVar "a") (TyCon "Unit")))))
(DFunDef false "claim" ((PVar "won") (PVar "first") (PVar "a")) (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "won"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "won")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "setEventInPlace") (EVar "first")))) (ELit LUnit)))
(DTypeSig true "bracket" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "r")) (TyFun (TyFun (TyVar "r") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyFun (TyFun (TyVar "r") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "bracket" ((PVar "acquire") (PVar "release") (PVar "use")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "acquire")) (EVar "ctx")) (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EVar "held") (EVar "ctx")) (EVar "next")) (ELam (PWild) (EApp (EVar "release") (EVar "r")))) (EApp (EVar "use") (EVar "r"))))))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))))
(DFunDef false "held" ((PVar "ctx") (PVar "next") (PVar "release") (PVar "use")) (EApp (EApp (EApp (EVar "steps") (EVar "use")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "unwind") (EVar "ctx")) (EApp (EVar "release") (ELit LUnit)))))))) (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "steps") (EApp (EVar "release") (ELit LUnit))) (EApp (EVar "calm") (EVar "ctx"))) (ELam (PWild) (EApp (EVar "next") (EVar "a")))))))
(DTypeSig false "unwind" (TyFun (TyApp (TyCon "Ctx") (TyVar "e")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e"))))))
(DFunDef false "unwind" ((PVar "ctx") (PVar "cleanup")) (EApp (EVar "stepTask") (EApp (EApp (EApp (EVar "steps") (EVar "cleanup")) (EApp (EVar "calm") (EVar "ctx"))) (ELam (PWild) (EApp (EFieldAccess (EVar "ctx") "abort") (ELit LUnit))))))
(DTypeSig true "finally" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "finally" ((PVar "task") (PVar "cleanup")) (EApp (EApp (EApp (EVar "bracket") (EApp (EVar "Done") (ELit LUnit))) (ELam (PWild) (EVar "cleanup"))) (ELam (PWild) (EVar "task"))))
(DTypeSig true "onCancel" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "onCancel" ((PVar "task") (PVar "cleanup")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (ERecordUpdate (EVar "ctx") ((fa "abort" (ELam (PWild) (EApp (EApp (EVar "unwind") (EVar "ctx")) (EVar "cleanup"))))))) (EVar "next")))))
(DTypeSig true "shield" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a"))))
(DFunDef false "shield" ((PVar "task")) (EApp (EVar "Then") (ELam ((PVar "ctx") (PVar "next")) (EApp (EApp (EApp (EVar "steps") (EVar "task")) (EApp (EVar "calm") (EVar "ctx"))) (EVar "next")))))
(DTypeSig true "run" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "run" ((PVar "prog")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "main") (EApp (EApp (EApp (EVar "steps") (EApp (EApp (EMethodRef "deferThen") (EVar "prog")) (ELam ((PVar "a")) (EApp (EVar "Suspend") (ELam ((PVar "u")) (EApp (EApp (EVar "storeResult") (EVar "cell")) (EVar "a"))))))) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop")))) (DoLet false false (PVar "sched") (EApp (EVar "newScheduler") (EVar "main"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "endWatching") (EVar "sched"))) (DoExpr (EApp (EApp (EVar "optionOrPanic") (ELit (LString "async: the program finished without producing a value"))) (EUnOp "!" (EVar "cell"))))))
(DTypeSig true "runMain" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "runMain" ((PVar "prog")) (EApp (EVar "run") (EVar "prog")))
(DTypeSig false "storeResult" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "storeResult" ((PVar "cell") (PVar "a")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Some") (EVar "a")))) (DoExpr (EApp (EVar "Done") (ELit LUnit)))))
(DData Private "Parked" ("e") ((variant "Parked" (ConNamed (field "order" (TyCon "Int")) (field "live" (TyApp (TyCon "Ref") (TyCon "Bool"))) (field "flags" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))) (field "due" (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))) (field "slot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resume" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))))) ())
(DData Private "Due" ("e") ((variant "Due" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e"))))) ())
(DData Private "Alarm" ("e") ((variant "Alarm" (ConPos (TyCon "Instant") (TyApp (TyCon "Timer") (TyVar "e")) (TyApp (TyCon "Parked") (TyVar "e"))))) ())
(DData Private "Scheduler" ("e") ((variant "Scheduler" (ConNamed (field "front" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Step") (TyVar "e"))))) (field "back" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Step") (TyVar "e"))))) (field "queued" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parkings" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "parked" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "woken" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))) (field "alarms" (TyApp (TyCon "Ref") (TyApp (TyCon "H.Heap") (TyApp (TyCon "Alarm") (TyVar "e"))))) (field "stale" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "polled" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))) (field "slots" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyApp (TyCon "Parked") (TyVar "e")))))) (field "spare" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int")))) (field "watching" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "watchSet" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "poller" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "Poller") (TyVar "e"))))) (field "changes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Change")))) (field "unsent" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Private "Change" () ((variant "Watch" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "Unwatch" (ConPos (TyCon "Int")))) ())
(DTypeSig false "newScheduler" (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyApp (TyCon "Scheduler") (TyVar "e"))))
(DFunDef false "newScheduler" ((PVar "main")) (ERecordCreate "Scheduler" ((fa "front" (EApp (EVar "Ref") (EListLit (EVar "main")))) (fa "back" (EApp (EVar "Ref") (EListLit))) (fa "queued" (EApp (EVar "Ref") (ELit (LInt 1)))) (fa "parkings" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "parked" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "woken" (EApp (EVar "Ref") (EListLit))) (fa "alarms" (EApp (EVar "Ref") (EApp (EVar "H.emptyBy") (EVar "soonerAlarm")))) (fa "stale" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "polled" (EApp (EVar "Ref") (EListLit))) (fa "slots" (EApp (EVar "Ref") (EApp (EVar "fromList") (EListLit)))) (fa "spare" (EApp (EVar "Ref") (EListLit))) (fa "watching" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "watchSet" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "poller" (EApp (EVar "Ref") (EVar "None"))) (fa "changes" (EApp (EVar "Ref") (EListLit))) (fa "unsent" (EApp (EVar "Ref") (ELit (LInt 0)))))))
(DTypeSig false "soonerAlarm" (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyCon "Ordering"))))
(DFunDef false "soonerAlarm" ((PCon "Alarm" (PVar "a") PWild PWild) (PCon "Alarm" (PVar "b") PWild PWild)) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))
(DTypeSig false "popTask" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "popTask" ((PVar "sched")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "front")) (arm (PCons (PVar "t") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "front")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "queued")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (EVar "t"))))) (arm (PList) () (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "back")) (arm (PList) () (EVar "None")) (arm (PVar "tasks") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "front")) (EApp (EVar "reverse") (EVar "tasks")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "back")) (EListLit))) (DoExpr (EApp (EVar "popTask") (EVar "sched")))))))))
(DTypeSig false "pushTask" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "pushTask" ((PVar "sched") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "back")) (EBinOp "::" (EVar "t") (EUnOp "!" (EFieldAccess (EVar "sched") "back"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "queued")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 1)))))))
(DTypeSig false "drive" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "drive" ((PVar "sched") (PVar "budget")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "budget") (ELit (LInt 0))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "queued")) (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EApp (EVar "wake") (EVar "sched")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "sched") "queued"))))) (EMatch (EApp (EVar "popTask") (EVar "sched")) (arm (PCon "Some" (PVar "t")) () (EBlock (DoExpr (EApp (EApp (EVar "dispatch") (EVar "sched")) (EApp (EVar "stepTask") (EVar "t")))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "wake") (EVar "sched")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "sched") "queued"))))))))))
(DTypeSig false "stepTask" (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))))
(DFunDef false "stepTask" ((PCon "Next" (PVar "k"))) (EApp (EVar "k") (ELit LUnit)))
(DFunDef false "stepTask" ((PVar "other")) (EVar "other"))
(DTypeSig false "dispatch" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Step") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "dispatch" (PWild (PCon "Stop")) (ELit LUnit))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Next" (PVar "k"))) (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EVar "k"))))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Park" (PVar "ws") (PVar "k"))) (EApp (EApp (EApp (EVar "park") (EVar "sched")) (EVar "ws")) (EVar "k")))
(DFunDef false "dispatch" ((PVar "sched") (PCon "Fork" (PVar "child") (PVar "k"))) (EBlock (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EVar "child"))) (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EVar "k"))))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Step") (TyVar "e")))) (TyCon "Unit")))))
(DFunDef false "park" ((PVar "sched") (PVar "ws") (PVar "k")) (EBlock (DoLet false false (PVar "ready") (EApp (EApp (EDictApp "any") (EVar "eventIsSet")) (EVar "ws"))) (DoLet false false (PVar "task") (ERecordCreate "Parked" ((fa "order" (EUnOp "!" (EFieldAccess (EVar "sched") "parkings"))) (fa "live" (EApp (EVar "Ref") (EApp (EVar "not") (EVar "ready")))) (fa "flags" (EApp (EApp (EDictApp "flatMap") (EVar "flagsOf")) (EVar "ws"))) (fa "due" (EApp (EVar "earliest") (EVar "ws"))) (fa "slot" (EApp (EVar "Ref") (EUnOp "-" (ELit (LInt 1))))) (fa "resume" (EVar "k"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parkings")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "parkings")) (ELit (LInt 1))))) (DoExpr (EIf (EVar "ready") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parked")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "enrol") (EVar "sched")) (EVar "task")) (EVar "ws"))))))))
(DTypeSig false "eventIsSet" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "eventIsSet" ((PCon "WaitEvent" (PVar "event"))) (EApp (EVar "isEventSet") (EVar "event")))
(DFunDef false "eventIsSet" (PWild) (EVar "False"))
(DTypeSig false "flagsOf" (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Bool")))))
(DFunDef false "flagsOf" ((PCon "WaitFlags" (PVar "flags"))) (EVar "flags"))
(DFunDef false "flagsOf" (PWild) (EListLit))
(DTypeSig false "earliest" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))))
(DFunDef false "earliest" ((PList)) (EVar "None"))
(DFunDef false "earliest" ((PCons (PCon "WaitUntil" (PVar "t") (PVar "timer")) (PVar "rest"))) (EMatch (EApp (EVar "earliest") (EVar "rest")) (arm (PCon "Some" (PCon "Due" (PVar "other") (PVar "clock"))) ((GBool (EBinOp "<" (EVar "other") (EVar "t")))) (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "other")) (EVar "clock")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "t")) (EVar "timer"))))))
(DFunDef false "earliest" ((PCons PWild (PVar "rest"))) (EApp (EVar "earliest") (EVar "rest")))
(DTypeSig false "enrol" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyVar "e"))) (TyCon "Unit")))))
(DFunDef false "enrol" ((PVar "sched") (PVar "task") (PVar "ws")) (EBlock (DoLet false false PWild (EMatch (EFieldAccess (EVar "task") "due") (arm (PCon "Some" (PCon "Due" (PVar "t") (PVar "timer"))) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EApp (EVar "H.push") (EApp (EApp (EApp (EVar "Alarm") (EVar "t")) (EVar "timer")) (EVar "task"))) (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "task") "flags")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "polled")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "polled")))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EVar "enrolWait") (EVar "sched")) (EVar "task"))) (EVar "ws")))))
(DTypeSig false "enrolWait" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyApp (TyCon "Wait") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitEvent" (PVar "event"))) (EApp (EApp (EVar "watch") (EVar "event")) (EApp (EApp (EVar "WatchTask") (EFieldAccess (EVar "task") "live")) (ELam (PWild) (EApp (EApp (EVar "wakeNow") (EVar "sched")) (EVar "task"))))))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitRead" (PVar "fd") (PVar "poller"))) (EApp (EApp (EApp (EApp (EApp (EVar "watchDescriptor") (EVar "sched")) (EVar "task")) (EVar "fd")) (ELit (LInt 1))) (EVar "poller")))
(DFunDef false "enrolWait" ((PVar "sched") (PVar "task") (PCon "WaitWrite" (PVar "fd") (PVar "poller"))) (EApp (EApp (EApp (EApp (EApp (EVar "watchDescriptor") (EVar "sched")) (EVar "task")) (EVar "fd")) (ELit (LInt 2))) (EVar "poller")))
(DFunDef false "enrolWait" (PWild PWild PWild) (ELit LUnit))
(DTypeSig false "wakeNow" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "wakeNow" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EBinOp "::" (EVar "task") (EUnOp "!" (EFieldAccess (EVar "sched") "woken")))))))
(DTypeSig false "watchDescriptor" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Poller") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "watchDescriptor" ((PVar "sched") (PVar "task") (PVar "fd") (PVar "interest") (PVar "poller")) (EBlock (DoLet false false PWild (EIf (EBinOp "<" (EUnOp "!" (EFieldAccess (EVar "task") "slot")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "task") "slot")) (EApp (EApp (EVar "takeSlot") (EVar "sched")) (EVar "task"))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "poller")) (EApp (EVar "Some") (EVar "poller")))) (DoExpr (EApp (EApp (EVar "tellPoller") (EVar "sched")) (EApp (EApp (EApp (EVar "Watch") (EUnOp "!" (EFieldAccess (EVar "task") "slot"))) (EVar "fd")) (EVar "interest"))))))
(DTypeSig false "tellPoller" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Change") (TyCon "Unit"))))
(DFunDef false "tellPoller" ((PVar "sched") (PVar "change")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "changes")) (EBinOp "::" (EVar "change") (EUnOp "!" (EFieldAccess (EVar "sched") "changes"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "unsent")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 1)))))))
(DTypeSig false "takeSlot" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Int"))))
(DFunDef false "takeSlot" ((PVar "sched") (PVar "task")) (EBlock (DoLet false false (PTuple (PVar "slot") (PVar "rest")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "spare")) (arm (PCons (PVar "slot") (PVar "rest")) () (ETuple (EVar "slot") (EVar "rest"))) (arm (PList) () (EApp (EVar "growSlots") (EVar "sched"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "spare")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watching")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EApp (EVar "Some") (EVar "task"))) (EUnOp "!" (EFieldAccess (EVar "sched") "slots")))) (DoExpr (EVar "slot"))))
(DTypeSig false "growSlots" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "growSlots" ((PVar "sched")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EFieldAccess (EVar "sched") "slots"))) (DoLet false false (PVar "size") (EApp (EVar "arrayLength") (EVar "old"))) (DoLet false false (PVar "grown") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EMethodRef "max") (ELit (LInt 8))) (EBinOp "*" (EVar "size") (ELit (LInt 2))))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "old")) (ELit (LInt 0))) (EVar "grown")) (ELit (LInt 0))) (EVar "size"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "slots")) (EVar "grown"))) (DoExpr (ETuple (EVar "size") (ERangeList (EBinOp "+" (EVar "size") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "grown")) (ELit (LInt 1))) true)))))
(DTypeSig false "freeSlot" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "freeSlot" ((PVar "sched") (PVar "slot")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "slot")) (EVar "None")) (EUnOp "!" (EFieldAccess (EVar "sched") "slots")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "spare")) (EBinOp "::" (EVar "slot") (EUnOp "!" (EFieldAccess (EVar "sched") "spare"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watching")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 1)))))))
(DTypeSig false "settle" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "settle" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "task") "live")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "parked")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "parked")) (ELit (LInt 1))))) (DoExpr (EMatch (EFieldAccess (EVar "task") "due") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig false "unpark" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "unpark" ((PVar "sched") (PVar "task")) (EBlock (DoExpr (EApp (EApp (EVar "settle") (EVar "sched")) (EVar "task"))) (DoExpr (EIf (EBinOp ">=" (EUnOp "!" (EFieldAccess (EVar "task") "slot")) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "tellPoller") (EVar "sched")) (EApp (EVar "Unwatch") (EUnOp "!" (EFieldAccess (EVar "task") "slot"))))) (DoExpr (EApp (EApp (EVar "freeSlot") (EVar "sched")) (EUnOp "!" (EFieldAccess (EVar "task") "slot"))))) (ELit LUnit)))))
(DTypeSig false "wake" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "wake" ((PVar "sched") (PVar "block")) (EBlock (DoLet false false (PVar "soonest") (EApp (EVar "nextAlarm") (EVar "sched"))) (DoLet false false (PVar "now") (EApp (EVar "readNow") (EVar "soonest"))) (DoLet false false (PVar "fired") (EUnOp "!" (EFieldAccess (EVar "sched") "woken"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "woken")) (EListLit))) (DoLet false false (PVar "ready") (EApp (EApp (EVar "takePolled") (EVar "sched")) (EApp (EApp (EApp (EVar "takeDue") (EVar "sched")) (EVar "now")) (EVar "fired")))) (DoLet false false (PVar "idle") (EBinOp "&&" (EVar "block") (EApp (EMethodRef "isEmpty") (EVar "ready")))) (DoLet false false PWild (EIf (EBinOp "&&" (EBinOp "==" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 0))) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 64)))) (EApp (EVar "sendChanges") (EVar "sched")) (ELit LUnit))) (DoExpr (EIf (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "watching")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EApp (EVar "pollTimeout") (EVar "idle")) (EVar "now")) (EVar "soonest"))) (DoLet false false (PVar "alsoReady") (EApp (EApp (EApp (EVar "askPoller") (EVar "sched")) (EVar "limit")) (EVar "ready"))) (DoExpr (EApp (EApp (EVar "requeue") (EVar "sched")) (EVar "alsoReady")))) (EIf (EVar "idle") (EApp (EApp (EVar "sleepThrough") (EVar "now")) (EVar "soonest")) (EApp (EApp (EVar "requeue") (EVar "sched")) (EVar "ready")))))))
(DTypeSig false "sendChanges" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "sendChanges" ((PVar "sched")) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "askPoller") (EVar "sched")) (ELit (LInt 0))) (EListLit))) (DoExpr (ELit LUnit))))
(DTypeSig false "nextAlarm" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e")))))
(DFunDef false "nextAlarm" ((PVar "sched")) (EMatch (EApp (EVar "H.peek") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PCon "Alarm" (PVar "t") (PVar "timer") (PVar "task"))) () (EIf (EUnOp "!" (EFieldAccess (EVar "task") "live")) (EBlock (DoExpr (EApp (EVar "dropStale") (EVar "sched"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "Due") (EVar "t")) (EVar "timer"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EVar "restOf") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (DoExpr (EApp (EVar "nextAlarm") (EVar "sched"))))))))
(DTypeSig false "restOf" (TyFun (TyApp (TyCon "H.Heap") (TyVar "a")) (TyApp (TyCon "H.Heap") (TyVar "a"))))
(DFunDef false "restOf" ((PVar "heap")) (EMatch (EApp (EVar "H.pop") (EVar "heap")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EVar "rest")) (arm (PCon "None") () (EVar "heap"))))
(DTypeSig false "dropStale" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "dropStale" ((PVar "sched")) (EIf (EBinOp "&&" (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 32))) (EBinOp ">" (EBinOp "*" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 2))) (EApp (EVar "H.size") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EApp (EVar "H.fromListBy") (EVar "soonerAlarm")) (EApp (EApp (EMethodRef "filter") (EVar "alarmIsLive")) (EApp (EMethodRef "toList") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 0))))) (ELit LUnit)))
(DTypeSig false "alarmIsLive" (TyFun (TyApp (TyCon "Alarm") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "alarmIsLive" ((PCon "Alarm" PWild PWild (PVar "task"))) (EUnOp "!" (EFieldAccess (EVar "task") "live")))
(DTypeSig false "takeDue" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e")))))))
(DFunDef false "takeDue" (PWild (PCon "None") (PVar "ready")) (EVar "ready"))
(DFunDef false "takeDue" ((PVar "sched") (PCon "Some" (PVar "now")) (PVar "ready")) (ELetGroup ((lgb "go" (clause ((PVar "taken")) (EMatch (EApp (EVar "H.peek") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))) (arm (PCon "Some" (PCon "Alarm" (PVar "t") PWild (PVar "task"))) ((GBool (EBinOp "||" (EBinOp "<=" (EVar "t") (EVar "now")) (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live")))))) (EBlock (DoLet false false (PVar "wasLive") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "alarms")) (EApp (EVar "restOf") (EUnOp "!" (EFieldAccess (EVar "sched") "alarms"))))) (DoLet false false PWild (EIf (EVar "wasLive") (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "stale")) (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "sched") "stale")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EIf (EVar "wasLive") (EBinOp "::" (EVar "task") (EVar "taken")) (EVar "taken")))))) (arm PWild () (EVar "taken")))))) (EApp (EVar "go") (EVar "ready"))))
(DTypeSig false "takePolled" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))
(DFunDef false "takePolled" ((PVar "sched") (PVar "ready")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "polled")) (arm (PVar "tasks") ((GBool (EApp (EApp (EDictApp "any") (EVar "flagStirs")) (EVar "tasks")))) (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EListLit)) (EVar "tasks"))) (arm PWild () (EVar "ready"))))
(DTypeSig false "flagStirs" (TyFun (TyApp (TyCon "Parked") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "flagStirs" ((PVar "task")) (EBinOp "||" (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EFieldAccess (EVar "task") "flags"))))
(DTypeSig false "splitPolled" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "splitPolled" ((PVar "sched") (PVar "ready") (PVar "kept") (PList)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "polled")) (EApp (EVar "reverse") (EVar "kept")))) (DoExpr (EVar "ready"))))
(DFunDef false "splitPolled" ((PVar "sched") (PVar "ready") (PVar "kept") (PCons (PVar "task") (PVar "rest"))) (EIf (EApp (EVar "not") (EUnOp "!" (EFieldAccess (EVar "task") "live"))) (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EVar "kept")) (EVar "rest")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "flag")) (EUnOp "!" (EVar "flag")))) (EFieldAccess (EVar "task") "flags")) (EBlock (DoExpr (EApp (EApp (EVar "unpark") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EBinOp "::" (EVar "task") (EVar "ready"))) (EVar "kept")) (EVar "rest")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "splitPolled") (EVar "sched")) (EVar "ready")) (EBinOp "::" (EVar "task") (EVar "kept"))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readNow" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Instant")))))
(DFunDef false "readNow" ((PCon "None")) (EVar "None"))
(DFunDef false "readNow" ((PCon "Some" (PCon "Due" PWild (PCon "Timer" (PVar "now") PWild)))) (EApp (EVar "Some") (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "sleepThrough" (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sleepThrough" ((PCon "Some" (PVar "now")) (PCon "Some" (PCon "Due" (PVar "t") (PCon "Timer" PWild (PVar "sleepFor"))))) (EApp (EVar "sleepFor") (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t"))))
(DFunDef false "sleepThrough" (PWild PWild) (EApp (EVar "panic") (ELit (LString "async: every remaining task is waiting on a task that can never finish (deadlock)"))))
(DTypeSig false "pollTimeout" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Instant")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Due") (TyVar "e"))) (TyCon "Int")))))
(DFunDef false "pollTimeout" ((PCon "False") PWild PWild) (ELit (LInt 0)))
(DFunDef false "pollTimeout" ((PCon "True") (PCon "Some" (PVar "now")) (PCon "Some" (PCon "Due" (PVar "t") PWild))) (EApp (EApp (EVar "millisUntil") (EVar "now")) (EVar "t")))
(DFunDef false "pollTimeout" ((PCon "True") PWild PWild) (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "millisUntil" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Int"))))
(DFunDef false "millisUntil" ((PVar "now") (PVar "t")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "+" (EApp (EVar "toMillis") (EApp (EApp (EMethodRef "min") (EApp (EVar "hours") (ELit (LInt 24)))) (EApp (EApp (EVar "Instant.durationBetween") (EVar "now")) (EVar "t")))) (ELit (LInt 1)))))
(DTypeSig false "askPoller" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "askPoller" ((PVar "sched") (PVar "limit") (PVar "ready")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "poller")) (arm (PCon "None") () (EVar "ready")) (arm (PCon "Some" (PCon "Poller" (PVar "ask") PWild)) () (EBlock (DoLet false false (PVar "changes") (EApp (EVar "fromList") (EApp (EApp (EVar "changeWords") (EListLit)) (EUnOp "!" (EFieldAccess (EVar "sched") "changes"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "changes")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "unsent")) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ask") (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet"))) (EVar "changes")) (EVar "limit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "async: poll failed: ")) (EVar "e")))) (arm (PCon "Ok" (PVar "answer")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "sched") "watchSet")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "answer")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "takeReported") (EVar "sched")) (EVar "answer")) (ELit (LInt 1))) (EVar "ready")))))))))))
(DTypeSig false "changeWords" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Change")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "changeWords" ((PVar "words") (PList)) (EVar "words"))
(DFunDef false "changeWords" ((PVar "words") (PCons (PCon "Watch" (PVar "slot") (PVar "fd") (PVar "interest")) (PVar "rest"))) (EApp (EApp (EVar "changeWords") (EBinOp "::" (EVar "slot") (EBinOp "::" (EVar "fd") (EBinOp "::" (EVar "interest") (EVar "words"))))) (EVar "rest")))
(DFunDef false "changeWords" ((PVar "words") (PCons (PCon "Unwatch" (PVar "slot")) (PVar "rest"))) (EApp (EApp (EVar "changeWords") (EBinOp "::" (EVar "slot") (EBinOp "::" (ELit (LInt 0)) (EBinOp "::" (ELit (LInt 0)) (EVar "words"))))) (EVar "rest")))
(DTypeSig false "takeReported" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))))))))
(DFunDef false "takeReported" ((PVar "sched") (PVar "answer") (PVar "first") (PVar "ready")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "taken")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "answer"))) (EVar "taken") (EBlock (DoLet false false (PVar "slot") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "answer"))) (DoExpr (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "slot")) (EUnOp "!" (EFieldAccess (EVar "sched") "slots"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "taken"))) (arm (PCon "Some" (PVar "task")) () (EBlock (DoExpr (EApp (EApp (EVar "settle") (EVar "sched")) (EVar "task"))) (DoExpr (EApp (EApp (EVar "freeSlot") (EVar "sched")) (EVar "slot"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "task") (EVar "taken"))))))))))))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "ready"))))
(DTypeSig false "requeue" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "requeue" ((PVar "sched") (PVar "tasks")) (EApp (EApp (EVar "pushEach") (EVar "sched")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "a") "order")) (EFieldAccess (EVar "b") "order")))) (EVar "tasks"))))
(DTypeSig false "pushEach" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Parked") (TyVar "e"))) (TyCon "Unit"))))
(DFunDef false "pushEach" (PWild (PList)) (ELit LUnit))
(DFunDef false "pushEach" ((PVar "sched") (PCons (PVar "task") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "pushTask") (EVar "sched")) (EApp (EVar "Next") (EFieldAccess (EVar "task") "resume")))) (DoExpr (EApp (EApp (EVar "pushEach") (EVar "sched")) (EVar "rest")))))
(DTypeSig false "endWatching" (TyFun (TyApp (TyCon "Scheduler") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "endWatching" ((PVar "sched")) (EMatch (EUnOp "!" (EFieldAccess (EVar "sched") "poller")) (arm (PCon "Some" (PCon "Poller" PWild (PVar "end"))) ((GBool (EBinOp "/=" (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet")) (ELit (LInt 0))))) (EApp (EVar "end") (EUnOp "!" (EFieldAccess (EVar "sched") "watchSet")))) (arm PWild () (ELit LUnit))))
