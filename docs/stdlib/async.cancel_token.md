# async.cancel_token

Cancellation for tasks: a `CancelToken` is a flag that asks operations
to stop.

Make a token with `new`, pass it to the operations that should stop
together, and set it with `cancel`. Each operation that takes a token
checks it before it works and each time it wakes, and answers that it was
cancelled. Cancelling does not interrupt a task: a task stops where it
next looks at its token.

`child` makes a token that is cancelled when its parent is, and can be
cancelled on its own without touching the parent: one token for a whole
server, a child for each connection. `never` is the token that is not
cancelled, for an operation that needs no way to stop it.

To park on a token directly, put `wait` in the list given to
`async.awaitAny`. A task that takes no token can be stopped by one all
the same: run it in `async.until` with the token's `wait`, and it is
cancelled where it next waits once the token is cancelled.

## `CancelToken`

```
data CancelToken  -- abstract: the constructors are not exported
```

A flag that asks operations to stop.

One token can be shared by any number of operations, and cancelling it
stops them all. A cancelled token stays cancelled.

## `new`

```
new : Unit -> Async e CancelToken
```

A new token, not cancelled, made when the step runs.

One `Async` value run twice makes a new token each time.

```medaka
> Async.run (deferThen (new ()) isCancelled)
False
```

## `never`

```
never : CancelToken
```

The token that is not cancelled. Cancelling it does nothing.

```medaka
> isCancelledNow never
False
> Async.run (deferThen (cancel never) (_ => isCancelled never))
False
```

## `child`

```
child : CancelToken -> Async e CancelToken
child parent
```

A new token that is cancelled when `parent` is cancelled, or on its own.
Cancelling the child leaves the parent as it was.

```medaka
> Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel parent) (_ => isCancelled kid))))
True
> Async.run (deferThen (new ()) (parent => deferThen (child parent) (kid => deferThen (cancel kid) (_ => isCancelled parent))))
False
```

## `cancel`

```
cancel : CancelToken -> Async e Unit
cancel token
```

Cancels the token. Every operation holding it or a child of it stops,
and tasks parked on it wake.

```medaka
> Async.run (deferThen (new ()) (token => deferThen (cancel token) (_ => isCancelled token)))
True
```

## `isCancelled`

```
isCancelled : CancelToken -> Async e Bool
isCancelled token
```

Whether the token has been cancelled, read as a step of a task.

## `isCancelledNow`

```
isCancelledNow : CancelToken -> Bool
```

Whether the token has been cancelled, as of when the call is evaluated.

A check written where a list of tasks is built runs once, then: put a
check that should see a later `cancel` inside the task with
`isCancelled`, or park on the token with `wait`.

## `wait`

```
wait : CancelToken -> Wait e
```

A wait that is satisfied once the token is cancelled, for
`async.awaitAny`. The wait of `never` is not satisfied.

