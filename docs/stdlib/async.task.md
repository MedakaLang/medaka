# async.task

Waiting for a spawned task that may have been cancelled.

Import it in either form:

```
import async.task         -- Task.join
import async.task.{join}  -- join
```

`join` waits for the value of a `Task` of the `async` module, and answers
`None` for a task that was cancelled, where `async.await` panics.

To wait no longer than a time, put `async.timeout` around the `join`, as
in `timeout (seconds 5) (join task)`. That stops the wait and not the
task: a task that was not waited for to its end keeps running, and the
scope it belongs to still ends only after it has finished. A task that
should stop early is stopped with `async.scope.cancel`, or runs under
an `async.timeout` or `async.until` of its own.

A limit that is found together with the end of the task comes first:
the answer is `None` though the task has finished. Its value is kept. A
second `join` answers it, and `async.finished` reads it without
waiting.

## `join`

```
join : Task a -> Async e (Option a)
join task
```

Types: [`Async`](async.md#async-1), [`Option`](core.md#option)

The value of a spawned task once it has finished, or `None` when the
task was cancelled before it did.

It waits until one or the other has happened, and does not wait when
one already has: a `join` on a task that has ended answers under a
limit that was reached before it began. `async.await` is for a task
that cannot have been cancelled: it answers the bare value, and panics
on a cancelled task.

```medaka
> Async.run (Async.scope (owner => deferThen (Async.spawnTaskIn owner (deferPure 7)) join))
Some 7
```

[Source of `join`](../../stdlib/async/task.mdk#L31)

