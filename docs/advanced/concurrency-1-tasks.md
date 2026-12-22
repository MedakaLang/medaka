# Concurrency I: Tasks

Medaka's concurrency is cooperative. A program can have many *tasks* in progress
at once, and they take turns on a single thread: a task runs until it has to wait
for something, and another task runs in the meantime. This is the model for a
server with many connections, a supervisor with several child processes, or a
script that makes a dozen slow requests and does not want to make them one after
another.

This chapter covers the core of it, the `async` module: what a task is, how tasks
are started and joined, when they change over, and how to wait with a time limit.
The next two chapters use it for sockets and for child processes.

Two earlier chapters are background. A task's type records its effects in an
index, as [Effect-Indexed Types](effects-6-indexed.md) describes, and tasks are
sequenced in a `defer` block, which
[A Thenable of Your Own](interfaces-3-thenable.md#when-the-type-holds-a-function)
introduces. Neither is needed to follow the examples.

## A task is a value

An `Async e a` is a description of work that will produce an `a` and perform the
effects `e` when it is run. Building one does nothing. `run` runs it:

```medaka
import async.{Async, liftIO, run}

greet : String -> Async <Stdout> Unit
greet name = liftIO (_ => putStrLn "hello, \{name}")

answer : Async <> Int
answer = defer
  a <- deferPure 20
  b <- deferPure 22
  deferPure (a + b)

main =
  let task = greet "Ada"
  putStrLn "task built, nothing printed yet"
  run task
  println (run answer)
```

```medaka-expect
task built, nothing printed yet
hello, Ada
42
```

Three pieces of vocabulary appear here, and they are most of what a task is
made of.

- **`liftIO`** turns an ordinary function into a task. The function is called
  when the task runs, and the task's row is the function's row: printing gives an
  `Async <Stdout> Unit`.
- **`defer`** sequences tasks. It reads like a `do` block: `x <- task` runs a
  task and names its result, and a line without `<-` runs a task for its effect.
- **`deferPure`** is the task that produces a value and does nothing else. It is
  the last line of a `defer` block that computes something, as `pure` is in a
  `do` block.

`greet "Ada"` has the type `Async <Stdout> Unit` and `main`'s first line is pure.
The effect belongs to running the task, and it shows up in `run`'s type:
`run : Async e a -> <e> a`.

## A program that is a task

A program does not have to call `run` itself. When `main` is an
`Async e Unit`, the program runs it:

```medaka
import async.{Async, liftIO, sleep}
import time.duration.{millis}

main : Async <Clock, Stdout> Unit
main = defer
  liftIO (_ => putStrLn "starting")
  sleep (millis 10)
  liftIO (_ => putStrLn "done")
```

```medaka-expect
starting
done
```

`sleep` is the first operation here that waits. It parks the task until the time
has passed, and its row says it reads the clock. With one task there is nothing
else to run, so the program simply waits.

The rest of the examples are written this way, with `main` as the top task.

## Starting more tasks

`spawn` starts a task of its own and carries on without waiting for it:

```medaka
import async.{Async, liftIO, sleep, spawn}
import time.duration.{millis}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

worker : String -> Int -> Async <Clock, Stdout | e> Unit
worker name ms = defer
  say "\{name} starts"
  sleep (millis ms)
  say "\{name} finishes"

main : Async <Clock, Stdout> Unit
main = defer
  spawn (worker "slow" 400)
  spawn (worker "fast" 50)
  say "main continues"
```

```medaka-expect
slow starts
fast starts
main continues
fast finishes
slow finishes
```

Both workers were in progress at once. `slow` started first and parked in its
`sleep`, which let `fast` start, and `fast` finished first because its sleep was
shorter. The whole program took about as long as the longer sleep, not the two
added together.

`main` reached its last line while both workers were still asleep, and the
program did not end there. A program that is a task finishes when every task it
started has finished.

## Getting results back

`spawn` is for a task whose result is not needed. `spawnTask` returns a handle,
and `await` waits for the handle's value:

```medaka
import async.{Async, await, liftIO, sleep, spawnTask}
import time.duration.{millis}

slowSquare : Int -> Async <Clock | e> Int
slowSquare n = defer
  sleep (millis 30)
  deferPure (n * n)

main : Async <Clock, Stdout> Unit
main = defer
  task <- spawnTask (slowSquare 7)
  liftIO (_ => putStrLn "computing in the background")
  result <- await task
  liftIO (_ => println result)
```

```medaka-expect
computing in the background
49
```

The common case, starting several tasks and waiting for all of them, is
`concurrent`. It takes a list of tasks and produces the list of their results:

```medaka
import async.{Async, concurrent, liftIO, sleep}
import time.duration.{millis}

fetch : String -> Int -> Async <Clock, Stdout | e> String
fetch name ms = defer
  sleep (millis ms)
  liftIO (_ => putStrLn "\{name} is ready")
  deferPure "\{name} took \{ms} ms"

main : Async <Clock, Stdout> Unit
main = defer
  results <- concurrent [fetch "a" 500, fetch "b" 50, fetch "c" 250]
  liftIO (_ => each println results)
```

```medaka-expect
b is ready
c is ready
a is ready
a took 500 ms
b took 50 ms
c took 250 ms
```

The tasks finished in order of their sleeps, shortest first. The results came
back in the order of the list, whatever order the tasks finished in, so a result
can be matched to its request by position.

`concurrent` starts every task at once. For a long list, `concurrentAtMost` takes
a limit and keeps at most that many tasks going at a time, with the same results
in the same order. [Chapter 3](concurrency-3-processes.md#many-children-a-few-at-a-time)
uses it to run a list of commands.

## Tasks that wait for other tasks

`concurrentAtMost` counts a task from the moment it starts until it finishes. A
task that spends its time waiting for other tasks would hold one of the places
the whole time, so a list of jobs in which some need others either runs one job
at a time or never finishes. A `Semaphore` limits only the work itself. Every job
is a task that first waits for the tasks it needs and only then takes a permit:

```medaka
import async.{
  Async, Semaphore, Task, await, concurrent, liftIO, newSemaphore, spawnTask,
  withPermit, yield
}
import map as M

data Job = Job String (List String)

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

work : String -> Async <Stdout | e> Unit
work name = defer
  say "start \{name}"
  yield
  yield
  say "end \{name}"

runJob : Semaphore -> M.Map String (Task Unit) -> Job -> Async <Stdout | e> Unit
runJob sem tasks (Job name needs) = defer
  concurrent (map await (filterMap (k => M.get k tasks) needs))
  withPermit sem (work name)

startAll : Semaphore ->
  M.Map String (Task Unit) ->
  List Job ->
  Async <Stdout | e> (M.Map String (Task Unit))
startAll _ tasks [] = deferPure tasks
startAll sem tasks (job :: rest) = defer
  let (Job name _) = job
  task <- spawnTask (runJob sem tasks job)
  startAll sem (M.insert name task tasks) rest

jobs : List Job
jobs = [
  Job "fetch" [],
  Job "docs" [],
  Job "assets" [],
  Job "parse" ["fetch"],
  Job "lint" ["fetch"],
  Job "report" ["parse", "lint", "docs", "assets"],
]

main : Async <Stdout> Unit
main = defer
  sem <- newSemaphore 2
  tasks <- startAll sem (M.fromList []) jobs
  concurrent (map await (M.values tasks))
  say "all jobs done"
```

```medaka-expect
start fetch
start docs
end fetch
end docs
start assets
end assets
start parse
start lint
end parse
end lint
start report
end report
all jobs done
```

`newSemaphore 2` makes two permits when the program runs, and `withPermit` waits
until one is free, runs its task and gives the permit back. Three jobs have
nothing to wait for, so all three could start at once; `assets` waits for a permit
while `fetch` and `docs` hold the two, and gets the first one given back. A task
that waits for a permit is served in the order the tasks began to wait. `report`
does not take its permit until `parse`, `lint`, `docs` and `assets` have finished,
so while it waits it uses none.

Take the permit around the work and not around the awaits. A job that held a
permit while it awaited a job needing a permit of the same semaphore could wait
forever.

## When tasks change over

A task gives up the thread in exactly two situations: when it parks, in a
`sleep`, an `await`, or one of the waiting operations of the next two chapters,
and when it calls `yield`, which lets every other runnable task take a turn and
then continues. Between two such points a task runs without interruption.

```medaka
import async.{Async, liftIO, spawn, yield}

count : String -> Int -> Async <Stdout | e> Unit
count name n =
  if n > 3 then
    deferPure ()
  else defer
    liftIO (_ => putStrLn "\{name} \{n}")
    yield
    count name (n + 1)

main : Async <Stdout> Unit
main = defer
  spawn (count "a" 1)
  spawn (count "b" 1)
```

```medaka-expect
a 1
b 1
a 2
b 2
a 3
b 3
```

Two things follow from this.

**There are no data races.** Tasks share memory, and a `Ref` written by one task
is seen by the others. But a task cannot be interrupted between a read and a
write, because it only stops where it chooses to. Code between two waits can be
reasoned about as if nothing else were running.

**A task that never waits holds up everything.** A long computation with no
`yield` in it, or a call that blocks the thread, keeps every other task from
running until it is done. `time.sleep`, `readLine`, and the blocking socket
calls in `net` all stop the whole program, not one task. Each has a form that
parks instead: `async.sleep` here, and the operations in `net_async`,
`process_async` and `stdio_async`.

The order tasks run in is fixed. Runnable tasks take turns in the order they
became runnable, so a program with no timing in it, like the one above,
interleaves the same way on every run.

## Waiting with a time limit

Underneath `sleep` and `await` is one operation, `awaitAny`. It parks the task
until any one of a list of *waits* is satisfied. A wait is a value: a deadline
passing, a flag, or a descriptor becoming readable or writable. A `Deadline`
turns into a wait with `Deadline.wait`. Waiting on a deadline together with
something else is how an operation gives up after a time limit:

```medaka
import async.{Async, awaitAny, liftIO, waitFlag}
import async.deadline.{Deadline}
import time.duration.{millis}

waitFor : Ref Bool -> Int -> Async <Clock | e> Bool
waitFor flag ms = defer
  deadline <- Deadline.after (millis ms)
  awaitAny [waitFlag flag, Deadline.wait deadline]
  late <- Deadline.expired deadline
  deferPure (not late)

main : Async <Clock, Stdout> Unit
main = defer
  let never = Ref False
  got <- waitFor never 30
  liftIO (_ => println got)
```

```medaka-expect
False
```

`waitFor` parks on two things, a flag and a deadline 30 milliseconds away, and
then asks which one woke it. Nothing ever sets the flag, so the deadline did.

`awaitAny` does not say which wait was satisfied, and a task can occasionally
wake with none of them satisfied, so the pattern is always to check after waking,
as `Deadline.expired deadline` does here, and to wait again when the work still
cannot go ahead.

Most programs do not call `awaitAny` directly. The operations in the next two
chapters are built from it and take a duration or a deadline as an argument.

## A program that can never finish

If every task that remains is parked on something that can no longer happen, the
program cannot make progress. The scheduler notices and stops it:

```medaka-nocheck: the program is stopped at run time, and the diagnostic is what the example is for
import async.{Async, awaitAny, waitFlag}

main : Async <Stdout> Unit
main = defer
  let flag = Ref False
  awaitAny [waitFlag flag]
```

```
…: runtime error [E-PANIC]: async: every remaining task is waiting on a task that can never finish (deadlock)
```

Only waits on flags and tasks can be diagnosed this way. A task waiting on a
socket that never receives anything is not known to be stuck, which is the reason
to give network and process operations a time limit.

## The row of a task

The effect row in a task's type follows one rule that the plain function row
does not: within a `defer` block, every step has to have the *same* row. Tasks
with different rows do not combine:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
import async.{Async, liftIO, sleep}
import time.duration.{millis}

say : String -> Async <Stdout> Unit
say s = liftIO (_ => putStrLn s)

main : Async <Clock, Stdout> Unit
main = defer
  say "a"
  sleep (millis 10)
  say "b"
```

The compiler reports the mismatch at each step it affects. This is the one for
the `sleep`:

```
error: rows.mdk:10:2: effect index mismatch: <Stdout> vs <Clock, Stdout>; an effect row in a type argument is invariant, so write the same row on both sides or use a row variable, `<Stdout | e>`
  |
10 |   sleep (millis 10)
  |   ^
```

`say "a"` is an `Async <Stdout> Unit` and the block is an
`Async <Clock, Stdout> Unit`. A function's row would simply widen. A row inside a
type does not, for the reason [Effect-Indexed Types](effects-6-indexed.md) gives.

The fix is the one the message suggests, and it is why every helper in this
chapter has a row that ends in `| e`. `say : String -> Async <Stdout | e> Unit`
performs `Stdout` and whatever else its caller's block performs, so it fits in
any block that includes `Stdout`. Write task-returning helpers with an open row
as a matter of habit. The standard library's are written the same way.

## Errors

A task has no separate channel for failure. An operation that can fail produces
a `Result`, as it would outside a task, so a task's type often reads
`Async e (Result String a)`, and the code that runs it matches on the result.

A `panic` in any task stops the whole program. There is no way to catch one, in
a task or anywhere else.

The [`async` reference](../stdlib/async.md) lists every operation. The
[next chapter](concurrency-2-sockets.md) puts tasks to work on network
connections.
