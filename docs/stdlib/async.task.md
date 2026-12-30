# async.task

Waiting for a spawned task with a limit.

`awaitUntil` waits for the value of a `Task` of the `async` module, and
stops waiting once a `Deadline` has passed or a `CancelToken` is
cancelled. It stops the wait and not the task: a task that was not
awaited to its end keeps running, and the program still ends only after
it has finished. A task that should stop early needs a token of its own
that it checks, or an `async.timeout` or `async.until` around it.

`join` waits for a task without a limit, and answers `None` for one that
was cancelled, where `async.await` panics.

## `join`

```
join : Task a -> Async e (Option a)
join task
```

The value of a spawned task once it has finished, or `None` when the
task was cancelled before it did.

It parks until one or the other has happened. `async.await` is for a
task that cannot have been cancelled: it answers the bare value, and
panics on a cancelled task.

```medaka
> Async.run (Async.scope (owner => deferThen (Async.spawnTaskIn owner (deferPure 7)) join))
Some 7
```

## `AwaitResult`

```
data AwaitResult a
  = Finished a
  | AwaitTimedOut
  | AwaitCancelled
```

How `awaitUntil` ended: `Finished` with the task's value, or the reason
the wait stopped early.

Instances: `Eq`, `Debug`

## `awaitUntil`

```
awaitUntil : Task a -> Deadline -> CancelToken -> Async <Clock | e> (AwaitResult a)
awaitUntil task deadline token
```

The value of a spawned task, or the reason the wait stopped before the
task finished.

A task that has already finished answers `Finished` even when the
deadline has passed or the token is cancelled. Otherwise cancellation is
reported first, then the deadline. A task that was itself cancelled, with
the scope it belongs to, answers `AwaitCancelled`.

```medaka
> Async.run (Async.scope (owner => deferThen (Async.spawnTaskIn owner (deferPure 7)) (task => awaitUntil task Deadline.never CancelToken.never)))
Finished 7
```

