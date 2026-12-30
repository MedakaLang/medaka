# async.deadline

Time limits for tasks: a `Deadline` is a moment after which an
operation gives up.

Make one with `after`, or with `at` from a reading of the monotonic
clock. To bound a task by it, write `async.until (wait deadline) task`:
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

## `after`

```
after : Duration -> Async <Clock | e> Deadline
after duration
```

The deadline `duration` from the moment this step runs.

```medaka
> Async.run (deferThen (after (Span.millis 0)) expired)
True
```

## `at`

```
at : Instant -> Deadline
at instant
```

The deadline at a reading of the monotonic clock.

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

## `wait`

```
wait : Deadline -> Wait <Clock | e>
```

A wait that is satisfied once the deadline has passed, for
`async.awaitAny`. The wait of `never` is not satisfied.

## `expired`

```
expired : Deadline -> Async <Clock | e> Bool
expired deadline
```

Whether the deadline has passed, read as a step of a task.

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

## `remaining`

```
remaining : Deadline -> <Clock> Option Duration
```

The time left until the deadline: `None` for `never`, and a zero
duration once the deadline has passed.

```medaka
> remaining never
None
```

