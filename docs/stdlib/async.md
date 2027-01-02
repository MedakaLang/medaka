# async

Cooperative concurrency: tasks that take turns on one thread.

Import it in either form:

```
import async                      -- Async.concurrent
import async.{Async, concurrent}  -- concurrent
```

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

Each `deferThen` and `deferMap` on an `Async` is a step, even on a value
that is already there, so adding a `deferMap` to one task can change the
order in which two tasks run. The same holds for a task that is woken:
other tasks may run between what woke it and the code after its wait.

`sleep` parks a task for a duration. `scope` is how a task starts
others: it hands its body a `Scope`, the operations of `async.scope`
start a task through it, and the scope ends only when those tasks have,
cancelling them when it is cancelled. `await` waits for the value of
such a task, `race` runs several tasks for the value of the first to
finish, and `concurrent` runs a list of tasks and collects their
results in input order. `concurrentAtMost` does the same with a limit
on how many of the tasks run at once. A `Semaphore` made with
`newSemaphore` limits the same way for tasks that wait for each other:
each takes a permit with `withPermit` only around its own work.

`timeout` runs a task for at most a duration, and `until` runs one
until a wait is satisfied. A task they end early is cancelled, and with
it the tasks of the scopes it opened: each stops where it next waits or
yields, and the code after that point does not run. `bracket` and
`finally` hold what has to happen either way, such as closing a
connection, and `onCancel` what has to be undone only then. A task
cannot tell that it is being cancelled, and cannot go on afterwards:
one that should be asked to stop and decide for itself takes a token of
`async.cancel_token` instead.

`run` returns once the program has finished, which is after every task
it started, and performs the program's own row `e` and nothing wider. A
program with a `main : Async e Unit` is run through `runMain`
automatically. The `net_async`, `process_async` and `stdio_async`
modules do input and output on top of this one, and `async.deadline`,
`async.cancel_token`, `async.channel` and `async.task` hold deadlines,
tokens that ask a task to stop, channels between tasks, and waits for a
spawned task.

[Concurrency I: Tasks](../advanced/concurrency-1-tasks.md) teaches this
module with complete programs.

## `Wait`

```
data Wait (e : Effect)  -- abstract: the constructors are not exported
```

Something a parked task waits for: a descriptor becoming readable or
writable, a moment passing, or an event or a flag being set.

Build one with `waitRead`, `waitWrite`, `waitAt`, `waitEvent`, `waitFlag`
or `waitAnyFlag`, and park on a list of them with `awaitAny`. The row `e`
holds the effects the wait itself needs, which is `Clock` for a
descriptor or a moment and nothing for an event or a flag.

[Source of `Wait`](../../stdlib/async.mdk#L108)

## `Event`

```
data Event  -- abstract: the constructors are not exported
```

A flag that is set once, for tasks to park on with `waitEvent`.

An event starts unset, and once `setEventInPlace` has set it, it stays
set. The scheduler looks at a `waitFlag` in every round, whether or not
the flag has changed. It does not look at an event again until the event
is set, so any number of tasks can park on events while others run.

`childEvent` makes an event that is also set when its parent is.

[Source of `Event`](../../stdlib/async.mdk#L123)

## `Async`

```
data Async (e : Effect) a  -- abstract: the constructors are not exported
```

A task: work that produces an `a` and performs `<e>` when it is run.

A value of this type does nothing by being built. `run` runs it, and
a `defer` block or `deferThen` sequences one after another.

Instances: `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`

[Source of `Async`](../../stdlib/async.mdk#L146)

## `Task`

```
data Task a  -- abstract: the constructors are not exported
```

A handle to a task started with `Scope.spawnTask` of `async.scope`.
`await` reads its value.

[Source of `Task`](../../stdlib/async.mdk#L272)

## `liftIO`

```
liftIO : (Unit -> <e> a) -> Async e a
liftIO act
```

A task that calls `act` and finishes with its result.

The call happens when the task runs, not when `liftIO` is applied, and
the task takes its row from `act`: `liftIO (u => putStrLn "hi")` is an
`Async <Stdout> Unit`, and a pure `act` gives an `Async <> a`.

```medaka
import async.{Async, liftIO, sleep}
import time.duration.{seconds}

main : Async <Clock, Stdout> Unit
main = defer
  liftIO (_ => putStrLn "starting")
  sleep (seconds 1)
  liftIO (_ => putStrLn "a second later")
```

[Source of `liftIO`](../../stdlib/async.mdk#L309)

## `yield`

```
yield : Async e Unit
```

Lets the other runnable tasks take a turn, then continues.

With no other task to run, it does nothing. A task that has been
cancelled ends here, as it does where it waits.

```medaka
import async.{Async, yield}

-- Lets the other tasks run after every thousand steps.
sumTo : Int -> Int -> Async e Int
sumTo n total
  | n == 0 = deferPure total
  | n % 1000 == 0 = deferThen yield (_ => sumTo (n - 1) (total + n))
  | otherwise = sumTo (n - 1) (total + n)
```

[Source of `yield`](../../stdlib/async.mdk#L328)

## `sleep`

```
sleep : Duration -> Async <Clock | e> Unit
sleep d
```

Types: [`Duration`](time.duration.md#duration)

Parks the task for `d`, letting other tasks run meanwhile.

It reads the clock, so the task's row includes `Clock`.

[Source of `sleep`](../../stdlib/async.mdk#L336)

## `awaitAny`

```
awaitAny : List (Wait e) -> Async e Unit
awaitAny waits
```

Types: [`Wait`](#wait)

Parks the task until any one of `waits` is satisfied.

It does not say which one, and a task can wake with none of them
satisfied, so check again after waking and park again when the work
still cannot proceed. Waiting on a descriptor together with a deadline
is how an operation gives up after a time limit.

A cancelled task ends here, whether or not one of `waits` is satisfied
by then. Look at what the task waited for with `attempt` after the wake,
not with `liftIO`: the other tasks take a turn between the wake and the
look. An operation that another task completes by handing it something
waits with `awaitHandOff` instead.

```medaka
import async.{
  Async, Event, attempt, awaitAny, isEventSet, liftIO, waitAt, waitEvent
}
import time.instant as Instant
import time.instant.{Instant}

-- Whether the event happens by the instant `limit`.
happensBy : Instant -> Event -> Async <Clock | e> Bool
happensBy limit event = defer
  awaitAny [waitEvent event, waitAt limit]
  happened <- attempt (_ => isEventSet event)
  now <- liftIO Instant.now
  if happened || now >= limit then deferPure happened else happensBy limit event
```

[Source of `awaitAny`](../../stdlib/async.mdk#L385)

## `awaitHandOff`

```
awaitHandOff : (Unit -> Bool) -> List (Wait e) -> (Unit -> <e> a) -> Async e a
awaitHandOff served waits settle
```

Types: [`Wait`](#wait)

Parks the task until any one of `waits` is satisfied and then calls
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

```medaka
> let slot = Ref (Some 7) in let turn = newEvent () in let _ = setEventInPlace turn in run (awaitHandOff (_ => isSome !slot) [waitEvent turn] (_ => !slot))
Some 7
```

[Source of `awaitHandOff`](../../stdlib/async.mdk#L411)

## `waitRead`

```
waitRead : Int -> Wait <Clock | e>
waitRead fd
```

Types: [`Wait`](#wait)

A wait for the descriptor `fd` to become readable, for `awaitAny`.

Waiting reads nothing from `fd`. The wait is timed, so its row includes
`Clock`.

[Source of `waitRead`](../../stdlib/async.mdk#L433)

## `waitWrite`

```
waitWrite : Int -> Wait <Clock | e>
waitWrite fd
```

Types: [`Wait`](#wait)

A wait for the descriptor `fd` to become writable, for `awaitAny`.

Waiting writes nothing to `fd`. The wait is timed, so its row includes
`Clock`.

[Source of `waitWrite`](../../stdlib/async.mdk#L441)

## `waitFlag`

```
waitFlag : Ref Bool -> Wait e
waitFlag flag
```

Types: [`Ref`](runtime.md#ref), [`Wait`](#wait)

A wait for `flag` to become `True`, for `awaitAny`.

Another task sets the flag by writing to it. The wait performs no effect
of its own, so it fits any row. The scheduler reads the flag in every
round until the task wakes: with many tasks parked, wait for an `Event`
instead.

[Source of `waitFlag`](../../stdlib/async.mdk#L457)

## `waitAnyFlag`

```
waitAnyFlag : List (Ref Bool) -> Wait e
waitAnyFlag flags
```

Types: [`Ref`](runtime.md#ref), [`Wait`](#wait)

A wait for any one of `flags` to become `True`, for `awaitAny`.

With no flags the wait is never satisfied.

[Source of `waitAnyFlag`](../../stdlib/async.mdk#L464)

## Events

### `newEvent`

```
newEvent : Unit -> Event
```

Types: [`Event`](#event)

A new event, not set.

```medaka
> isEventSet (newEvent ())
False
```

[Source of `newEvent`](../../stdlib/async.mdk#L474)

### `childEvent`

```
childEvent : Event -> Event
childEvent parent
```

Types: [`Event`](#event)

A new event that is set when `parent` is set, or on its own.

Setting the child leaves the parent as it was.

```medaka
> let parent = newEvent () in let child = childEvent parent in let _ = setEventInPlace child in (isEventSet parent, isEventSet child)
(False, True)
> let parent = newEvent () in let child = childEvent parent in let _ = setEventInPlace parent in (isEventSet parent, isEventSet child)
(True, True)
```

[Source of `childEvent`](../../stdlib/async.mdk#L486)

### `isEventSet`

```
isEventSet : Event -> Bool
```

Types: [`Event`](#event)

Whether the event has been set, as of when the call is evaluated.

[Source of `isEventSet`](../../stdlib/async.mdk#L495)

### `setEventInPlace`

```
setEventInPlace : Event -> Unit
setEventInPlace event
```

Types: [`Event`](#event)

Sets the event, and with it every child made from it.

Every task parked on one of them wakes. Setting an event that is set
does nothing.

[Source of `setEventInPlace`](../../stdlib/async.mdk#L505)

### `waitEvent`

```
waitEvent : Event -> Wait e
waitEvent event
```

Types: [`Event`](#event), [`Wait`](#wait)

A wait for `event` to be set, for `awaitAny`.

The wait performs no effect of its own, so it fits any row.

```medaka
> let event = newEvent () in run (scope (owner => deferThen (spawnIn owner (liftIO (_ => setEventInPlace event))) (_ => deferThen (awaitAny [waitEvent event]) (_ => liftIO (_ => isEventSet event)))))
True
```

[Source of `waitEvent`](../../stdlib/async.mdk#L537)

### `waitAt`

```
waitAt : Instant -> Wait <Clock | e>
waitAt instant
```

Types: [`Instant`](time.instant.md#instant), [`Wait`](#wait)

A wait for the clock to reach `instant`, for `awaitAny`.

It reads the clock, so its row includes `Clock`. A moment that has
already passed is satisfied at once.

[Source of `waitAt`](../../stdlib/async.mdk#L604)

### `await`

```
await : Task a -> Async e a
await t
```

Types: [`Task`](#task)

The value of a spawned task, parking until the task has finished.

Awaiting a task that has already finished continues at once, without a
turn of the scheduler, so it answers under an `until` or a `timeout`
whose limit was reached before it began. A task that was cancelled has
no value: awaiting one is a mistake in the program and panics, also
under such a limit. A task cancelled with the one it awaits does not
get that far: it ends here, as at any other wait. Code under `shield`
or in a finalizer is not cancelled, so there `await` panics on a task
that was. `Task.join` of `async.task` answers `None` for a cancelled
task instead.

[Source of `await`](../../stdlib/async.mdk#L620)

### `waitTask`

```
waitTask : Task a -> Wait e
waitTask t
```

Types: [`Task`](#task), [`Wait`](#wait)

A wait for a spawned task to finish, for `awaitAny`.

Use it to wait for a task together with something else, and read the
value afterwards with `finished`.

[Source of `waitTask`](../../stdlib/async.mdk#L632)

### `finished`

```
finished : Task a -> Option a
```

Types: [`Task`](#task), [`Option`](core.md#option)

The value of a spawned task that has finished, or `None` while it is
still running. It does not park.

[Source of `finished`](../../stdlib/async.mdk#L638)

### `wasCancelled`

```
wasCancelled : Task a -> Bool
```

Types: [`Task`](#task)

Whether the task was cancelled before it finished.

A task is cancelled when the scope it belongs to is: by `Scope.cancel`,
or with the task that opened the scope. `finished` answers `None` for
such a task, as it does for one still running.

[Source of `wasCancelled`](../../stdlib/async.mdk#L665)

### `concurrent`

```
concurrent : List (Async e a) -> Async e (List a)
concurrent asyncs
```

Runs every task in the list and collects their values in input order.

The tasks take turns with each other, and the result arrives once all of
them have finished.

```medaka
> run (concurrent [deferPure 1, deferPure 2, deferPure 3])
[1, 2, 3]
```

[Source of `concurrent`](../../stdlib/async.mdk#L676)

### `concurrentAtMost`

```
concurrentAtMost : Int -> List (Async e a) -> Async e (List a)
concurrentAtMost limit asyncs
```

Runs the tasks in the list with at most `limit` of them running at
once, and collects their values in input order.

Tasks start in input order. The first `limit` start together, and each
later task starts as soon as one that is running finishes. The result
arrives once every task has finished, in the order of the list and not of
finishing. A `limit` below 1 is taken as 1, so the tasks run one after
another, and a `limit` at or above the length of the list runs them all
together, as `concurrent` does. The empty list gives `[]` without
starting anything.

A task here holds its place from its start until it finishes, so tasks
that wait for one another need a `Semaphore` instead.

```medaka
import async.{Async, concurrentAtMost}
import net_async as A

-- Whether each host answers on port 443, asking ten of them at a time.
reachable : List String -> Async <Clock, Net | e> (List Bool)
reachable hosts = concurrentAtMost 10 (map answers hosts)

answers : String -> Async <Clock, Net | e> Bool
answers host = defer
  found <- A.connect host 443
  match found
    Err _ => deferPure False
    Ok conn => deferThen (A.close conn) (_ => deferPure True)
```

[Source of `concurrentAtMost`](../../stdlib/async.mdk#L724)

### `Semaphore`

```
data Semaphore  -- abstract: the constructors are not exported
```

A count of permits that tasks take with `withPermit`.

Build one with `newSemaphore`. The type is abstract: a semaphore is only
made, shared among tasks, and passed to `withPermit`.

[Source of `Semaphore`](../../stdlib/async.mdk#L784)

### `newSemaphore`

```
newSemaphore : Int -> Async e Semaphore
newSemaphore n
```

Types: [`Semaphore`](#semaphore)

A semaphore with `n` permits, made when the program runs.

An `n` below 1 is taken as 1. One `Async` value run twice makes a new
semaphore each time, so two runs do not share permits.

```medaka
> run (deferThen (newSemaphore 2) (sem => withPermit sem (deferPure "in")))
"in"
```

[Source of `newSemaphore`](../../stdlib/async.mdk#L793)

### `withPermit`

```
withPermit : Semaphore -> Async e a -> Async e a
withPermit sem task
```

Types: [`Semaphore`](#semaphore)

Runs `task` once a permit of `sem` is free, and answers its value.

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

```medaka
> run (deferThen (newSemaphore 2) (sem => concurrent (map (k => withPermit sem (deferPure (k * k))) [1, 2, 3, 4])))
[1, 4, 9, 16]
```

Counting the tasks inside in a `Ref` shows the limit holding; five tasks
share two permits and never more than two are inside at once:

```medaka
> let inside = Ref 0 in let peak = Ref 0 in let enter = liftIO (u => let _ = (inside := !inside + 1) in peak := max !peak !inside) in let leave = liftIO (u => inside := !inside - 1) in let job = (k => deferThen enter (_ => deferThen yield (_ => leave))) in run (deferThen (newSemaphore 2) (sem => deferThen (concurrent (map (k => withPermit sem (job k)) [1..=5])) (_ => liftIO (u => !peak))))
2
```

[Source of `withPermit`](../../stdlib/async.mdk#L824)

## Cancelling

### `checkpoint`

```
checkpoint : Async e a -> Async e a
checkpoint task
```

Ends the task here if it has been cancelled, and otherwise is `task`.

Every operation of this module and of the modules built on it that can
wait ends a cancelled task where it begins, whether or not it has to
wait this time: with this, or with `attempt` when it begins by looking
at what it waits for. Put a `checkpoint` in a loop that would otherwise
reach no such operation, as a loop whose every wait is under `shield` or
in a finalizer does not. It adds no step, and inside `shield` or a
finalizer it does nothing.

```medaka
> run (checkpoint (deferPure 7))
7
```

[Source of `checkpoint`](../../stdlib/async.mdk#L907)

### `attempt`

```
attempt : (Unit -> <e> a) -> Async e a
attempt act
```

A task that calls `act` and finishes with its result, unless the task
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

```medaka
> run (attempt (_ => 7))
7
```

[Source of `attempt`](../../stdlib/async.mdk#L929)

### `until`

```
until : Wait e -> Async e a -> Async e (Option a)
until trigger task
```

Types: [`Wait`](#wait), [`Option`](core.md#option)

Runs `task` until `trigger` is satisfied.

Once the trigger is satisfied, the task is cancelled, and with it the
tasks of the scopes opened inside. The answer is `None` when one of
them was cut short by that, and comes after the last of them has ended.
It is `Some` with the task's value when all of them ran to their end. A
task that a scope inside cancelled itself, with `Scope.cancel` or as
the loser of a `race`, does not make the answer `None`. A task started
inside through a `Scope` from outside belongs to that scope, and not to
the `until`.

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

A trigger that is found together with what an operation waits for comes
first: the operation is cut, and it has not happened. What it waited
for is still there, the bytes in their socket or the value of the task,
and the same operation begun again answers it. The channel operations
that another task has served are the exception named above: they have
happened.

```medaka
> let stop = newEvent () in run (until (waitEvent stop) (deferPure 7))
Some 7
> let stop = newEvent () in let never = newEvent () in run (deferThen (liftIO (_ => setEventInPlace stop)) (_ => until (waitEvent stop) (deferThen (awaitAny [waitEvent never]) (_ => deferPure 7))))
None
```

[Source of `until`](../../stdlib/async.mdk#L993)

### `timeout`

```
timeout : Duration -> Async <Clock | e> a -> Async <Clock | e> (Option a)
timeout d task
```

Types: [`Duration`](time.duration.md#duration), [`Option`](core.md#option)

Runs `task` for at most `d`.

The answer is `None` when the time ran out first; the task has then
been cancelled, and with it what `until` says is cancelled with a task.

```medaka
> run (timeout (millis 50) (deferPure 7))
Some 7
> run (timeout (millis 5) (deferThen (sleep (hours 1)) (_ => deferPure 7)))
None
```

[Source of `timeout`](../../stdlib/async.mdk#L1007)

## Scopes

### `Scope`

```
data Scope  -- abstract: the constructors are not exported
```

The owner of the tasks spawned through it. `scope` makes one and hands
it to its body.

The operations on it are in `async.scope`: `Scope.spawn`,
`Scope.spawnTask`, `Scope.cancel` and `Scope.join`.

[Source of `Scope`](../../stdlib/async.mdk#L1089)

### `scope`

```
scope : (Scope -> Async e a) -> Async e a
scope body
```

Types: [`Scope`](#scope)

Runs `body` with a scope, and answers its value once every task spawned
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

Spawning through a scope that has ended is a mistake in the program and
panics.

```medaka
> run (scope (owner => deferThen (spawnTaskIn owner (deferPure 7)) await))
7
```

[Source of `scope`](../../stdlib/async.mdk#L1111)

### `spawnIn`

```
spawnIn : Scope -> Async e Unit -> Async e Unit
spawnIn owner child
```

Types: [`Scope`](#scope)

Starts `child` as a task of the scope and continues at once.

It is `Scope.spawn` of `async.scope`, which says what belonging to a
scope means.

[Source of `spawnIn`](../../stdlib/async.mdk#L1179)

### `spawnTaskIn`

```
spawnTaskIn : Scope -> Async e a -> Async e (Task a)
spawnTaskIn owner act
```

Types: [`Scope`](#scope), [`Task`](#task)

Starts `act` as a task of the scope and returns a handle to its value.

It is `Scope.spawnTask` of `async.scope`.

[Source of `spawnTaskIn`](../../stdlib/async.mdk#L1187)

### `cancelScope`

```
cancelScope : Scope -> Async e Unit
cancelScope owner
```

Types: [`Scope`](#scope)

Cancels the tasks of the scope, and not its body.

It is `Scope.cancel` of `async.scope`.

[Source of `cancelScope`](../../stdlib/async.mdk#L1200)

### `joinScope`

```
joinScope : Scope -> Async e Unit
joinScope owner
```

Types: [`Scope`](#scope)

Waits until no task of the scope is running.

It is `Scope.join` of `async.scope`.

[Source of `joinScope`](../../stdlib/async.mdk#L1207)

### `race`

```
race : List (Async e a) -> Async e (Option a)
race tasks
```

Types: [`Option`](core.md#option)

Runs every task in the list and answers the value of the first to
finish. The rest are cancelled.

The answer comes after the cancelled tasks have ended. A task that
finishes in the turns before its cancellation arrives has run to its
end, and its value is dropped. Once a race has its first value and has
cancelled the others, it answers though the task that began it is
cancelled while they end. Cancelled in the turns before that, it does
not answer, and the value is lost. The empty list gives `None` without
starting anything.

```medaka
> run (race [deferPure 7])
Some 7
> run (race ([] : List (Async <> Int)))
None
```

[Source of `race`](../../stdlib/async.mdk#L1235)

### `bracket`

```
bracket : Async e r -> (r -> Async e Unit) -> (r -> Async e a) -> Async e a
bracket acquire release use
```

Runs `use` on what `acquire` answers, and `release` on it afterwards.

`release` runs once: after `use` has finished, or when the task is
cancelled inside `use`. It is not cancelled itself, nor are the tasks of
a scope it opens, and it may wait. A task it starts through a `Scope`
from outside is that scope's, and is cancelled when that scope is. When
the task is cancelled, the first step of `release` runs in that same
turn, with no other task in between, so a release that only has to undo
a registration does it in one `liftIO` step; a release around this one
starts in the turn this one ends. A release that should not wait for
long takes a `timeout` of its own.

A task that `use` started through a scope it opened is cancelled with
it, so a `release` that waits for such a task reads it with
`async.task.join`: `await` panics on a task that was cancelled.

`acquire` can be cancelled like any other task, and `release` then does
not run: an `acquire` that holds something across a wait releases it
itself. No task runs between the end of `acquire` and the start of `use`.

```medaka
> let log = Ref [] in let note = (s => liftIO (_ => log := s :: !log)) in let _ = run (bracket (note "open") (_ => note "close") (_ => note "use")) in !log
["close", "use", "open"]
```

[Source of `bracket`](../../stdlib/async.mdk#L1291)

### `finally`

```
finally : Async e a -> Async e Unit -> Async e a
finally task cleanup
```

Runs `task`, and `cleanup` after it whether the task finished or was
cancelled.

`cleanup` runs as the release of a `bracket` does.

```medaka
> let log = Ref [] in let note = (s => liftIO (_ => log := s :: !log)) in let _ = run (finally (note "work") (note "cleanup")) in !log
["cleanup", "work"]
```

[Source of `finally`](../../stdlib/async.mdk#L1322)

### `onCancel`

```
onCancel : Async e a -> Async e Unit -> Async e a
onCancel task cleanup
```

Runs `task`, and `cleanup` only if the task is cancelled before it
finishes.

`cleanup` runs as the release of a `bracket` does. Use it for what a
task has set up and would have undone itself further on.

```medaka
import async.{Async, liftIO, onCancel}
import fs.{removeFile}

-- Runs `work`, which writes the file at `path`, and removes the unfinished
-- file if the task is cancelled.
writing : (path : String) ->
  Async <FileWrite path, Stderr | e> a ->
  Async <FileWrite path, Stderr | e> a
writing path work =
  onCancel
    work
    (liftIO (_ => match removeFile path
      Ok () => ()
      Err e => ePutStrLn (display e)))
```

[Source of `onCancel`](../../stdlib/async.mdk#L1348)

### `shield`

```
shield : Async e a -> Async e a
shield task
```

Runs `task` to its end even if the task around it is cancelled
meanwhile.

The cancellation takes effect at the first operation that can wait
after `task` has finished, and not at the end of `task` itself, so what
follows a shielded step can use its value. A loop that does nothing but
shielded work reaches no such operation and is never cancelled: give it
a `checkpoint`. The tasks of a scope opened inside are shielded with
it; a task started inside through a `Scope` from outside is that
scope's, and is not. A shielded task that waits for long holds up the
`timeout` or `until` that is trying to end, so shield only what must
not be cut in two.

A task started outside the shield may be cancelled while the shielded
one runs, so read it with `async.task.join`: `await` panics on a task
that was cancelled.

Without the shield, a task cancelled between the two steps would have done
only the first:

```medaka
import async.{Async, shield}

saveBoth : Async e Unit -> Async e Unit -> Async e Unit
saveBoth entry index = shield (defer
  entry
  index)
```

[Source of `shield`](../../stdlib/async.mdk#L1381)

### `run`

```
run : Async e a -> <e> a
run prog
```

Runs a task and every task it spawns, and returns its value. It
performs exactly the row `e`.

Runnable tasks take turns in a fixed order, so the same program
interleaves the same way on every run. A parked task gets its turn once
its deadline has passed, its descriptor is ready, or the task it awaits
has finished, and a task that never parks cannot keep the others from
running. When every task is parked, the program sleeps until the
earliest deadline or the next descriptor event.

Panics when the tasks that remain can never be woken.

```medaka
> run (deferThen (deferPure 20) (a => deferPure (a + 1)))
21
```

[Source of `run`](../../stdlib/async.mdk#L1399)

### `runMain`

```
runMain : Async e Unit -> <e> Unit
runMain prog
```

`run` for a program whose value is `Unit`.

A `main : Async e Unit` is run through this automatically, under
`medaka run` and in a built program alike.

[Source of `runMain`](../../stdlib/async.mdk#L1416)

