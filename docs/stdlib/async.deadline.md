# async.deadline

Time limits for tasks: a `Deadline` is a moment after which an
operation gives up.

Import it in either form:

```
import async.deadline                    -- Deadline.after
import async.deadline.{Deadline, after}  -- after
```

Make one with `after`, or with `at` from a reading of the monotonic
clock. `Async.until (Deadline.wait deadline) task` bounds a task by it:
the task is cancelled once the deadline has passed, and the answer is
then `None`. One deadline can bound several tasks in turn. It does not
start over, so together they stop at the same moment. The operations of
`process_async` and `stdio_async` take a deadline as an argument
instead, and stop waiting once it has passed. `never` is the deadline
that does not pass.

Deadlines compare by their moment, with `never` after every other, so
`min` of two deadlines is the one that passes first: a limit for one
step inside a limit for the whole job is `min` of the two.

To park on a deadline directly, put `wait` in the list given to
`async.awaitAny`.

## `Deadline`

```
data Deadline  -- abstract: the constructors are not exported
```

A moment after which an operation gives up, or `never`.

`Ord` puts an earlier moment first and `never` last.

Instances: `Eq`, `Ord`, `Debug`

[Source of `Deadline`](../../stdlib/async/deadline.mdk#L31)

## `after`

```
after : Duration -> Async <Clock | e> Deadline
after duration
```

Types: [`Duration`](time.duration.md#duration), [`Async`](async.md#async-1)

The deadline `duration` from the moment this step runs.

```medaka
> Async.run (deferThen (after (Span.millis 0)) expired)
True
```

[Source of `after`](../../stdlib/async/deadline.mdk#L37)

## `at`

```
at : Instant -> Deadline
at instant
```

Types: [`Instant`](time.instant.md#instant)

The deadline at a reading of the monotonic clock.

[Source of `at`](../../stdlib/async/deadline.mdk#L42)

## `never`

```
never : Deadline
```

The deadline that does not pass.

```medaka
> never < never
False
> Async.run (expired never)
False
```

[Source of `never`](../../stdlib/async/deadline.mdk#L52)

## `wait`

```
wait : Deadline -> Wait <Clock | e>
```

Types: [`Wait`](async.md#wait)

A wait that is satisfied once the deadline has passed, for
`async.awaitAny`. The wait of `never` is not satisfied.

```medaka
import async.{Async, awaitAny, waitRead}
import async.deadline as Deadline
import async.deadline.{Deadline}

-- Parks until the descriptor has something to read or the deadline passes.
waitForInput : Deadline -> Int -> Async <Clock | e> Unit
waitForInput limit fd = awaitAny [waitRead fd, Deadline.wait limit]
```

[Source of `wait`](../../stdlib/async/deadline.mdk#L68)

## `expired`

```
expired : Deadline -> Async <Clock | e> Bool
expired deadline
```

Types: [`Async`](async.md#async-1)

Whether the deadline has passed, read as a step of a task.

[Source of `expired`](../../stdlib/async/deadline.mdk#L74)

## `expiredNow`

```
expiredNow : Deadline -> <Clock> Bool
```

Whether the deadline has passed, read at once rather than as a step of
a task.

```medaka
> expiredNow never
False
```

[Source of `expiredNow`](../../stdlib/async/deadline.mdk#L83)

## `remaining`

```
remaining : Deadline -> <Clock> Option Duration
```

Types: [`Option`](core.md#option), [`Duration`](time.duration.md#duration)

The time left until the deadline: `None` for `never`, and a zero
duration once the deadline has passed.

```medaka
> remaining never
None
```

[Source of `remaining`](../../stdlib/async/deadline.mdk#L93)

