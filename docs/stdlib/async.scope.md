# async.scope

Starting tasks that all end before the block that started them returns.

Import it in either form:

```
import async.scope                 -- Scope.spawn
import async.scope.{scope, spawn}  -- spawn
```

`scope` runs a body with a `Scope`, through which the body starts tasks
with `Scope.spawn` and `Scope.spawnTask`. The scope ends only when its
body has finished and every one of those tasks has ended, so a task
started through a scope does not outlive it, and a task that is cancelled
takes the tasks of its scopes with it. There is no other way to start a
task: one that has to outlive the function that starts it is started
through a `Scope` the function is given.

```medaka
import async.{Async}
import async.scope.{Scope, scope}

both : Async e a -> Async e b -> Async e (a, b)
both left right = scope (owner => defer
  l <- Scope.spawnTask owner left
  r <- Scope.spawnTask owner right
  a <- Async.await l
  b <- Async.await r
  deferPure (a, b))
```

## `Scope`

```
data Scope  -- abstract: the constructors are not exported
```

The owner of the tasks started through it. `scope` makes one and hands it
to its body.

[Source of `Scope`](../../stdlib/async/scope.mdk#L28)

## `scope`

```
scope : (Scope -> Async e a) -> Async e a
```

Types: [`Async`](async.md#async-1)

Runs a body with a scope of its own, and answers the body's value once
every task started through the scope has ended.

The section [Scopes](async.md#scopes) of `async` says what happens when a
task is cancelled.

[Source of `scope`](../../stdlib/async/scope.mdk#L35)

## `spawn`

```
spawn : Scope -> Async e Unit -> Async e Unit
spawn owner child
```

Types: [`Async`](async.md#async-1)

Starts `child` as a task of the scope and continues at once.

The task is cancelled when the task that opened the scope is, and by
`cancel`. The scope does not end before the task has. A task of a scope
may start others through it for as long as the scope is open, which it
is until its body has finished and none of its tasks is running.
Spawning through a scope that has ended panics.

The task is this scope's wherever the call is made: an `async.shield`,
a finalizer or an `async.timeout` around the call does not own it, and
does not keep it from the scope's cancellation. Work that must be
protected opens a scope of its own inside the `async.shield`.

```medaka
> let log = Ref [] in let _ = Async.run (scope (owner => spawn owner (Async.liftIO (_ => log := "child" :: !log)))) in !log
["child"]
```

[Source of `spawn`](../../stdlib/async/scope.mdk#L52)

## `spawnTask`

```
spawnTask : Scope -> Async e a -> Async e (Task a)
spawnTask owner act
```

Types: [`Async`](async.md#async-1), [`Task`](async.md#task)

Starts `act` as a task of the scope and returns a handle to its value.

Pass the handle to `async.await`, or to `async.task.join` when the task
may have been cancelled. The task belongs to the scope as one started
with `spawn` does.

```medaka
> Async.run (scope (owner => deferThen (spawnTask owner (deferPure 7)) Async.await))
7
```

[Source of `spawnTask`](../../stdlib/async/scope.mdk#L64)

## `cancel`

```
cancel : Scope -> Async e Unit
cancel owner
```

Types: [`Async`](async.md#async-1)

Cancels the tasks of the scope.

The body of the scope is not cancelled: one that has what it came for
cancels the rest and goes on to answer. A task of the scope that calls
it is cancelled with the others. Each task ends at its next
operation that can wait, as `async.until` describes, and the scope waits
for them. A task started through the scope afterwards is cancelled from
its start.

```medaka
> Async.run (scope (owner => deferThen (spawn owner (Async.awaitAny [Async.waitEvent (Async.newEvent ())])) (_ => deferThen (cancel owner) (_ => deferPure "ended"))))
"ended"
```

[Source of `cancel`](../../stdlib/async/scope.mdk#L79)

## `join`

```
join : Scope -> Async e Unit
join owner
```

Types: [`Async`](async.md#async-1)

Waits until no task of the scope is running.

The scope stays open, so its body can start more tasks afterwards. A
task of the scope that calls it waits for itself, which never ends.

```medaka
> let log = Ref [] in let note = (s => Async.liftIO (_ => log := s :: !log)) in let _ = Async.run (scope (owner => deferThen (spawn owner (note "child")) (_ => deferThen (join owner) (_ => note "after")))) in !log
["after", "child"]
```

[Source of `join`](../../stdlib/async/scope.mdk#L90)

