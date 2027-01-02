# Concurrency I: Tasks

Medaka's concurrency is cooperative. A program can have many *tasks* in progress
at once, and they take turns on a single thread, a step at a time: another task
may run between any two steps of a task, and a task that has to wait for
something takes no turn until it can go on. This is the model for a
server with many connections, a supervisor with several child processes, or a
script that makes a dozen slow requests and does not want to make them one after
another.

This chapter covers the core of it, the `async` module: what a task is, how tasks
are started and joined, when they change over, and how to stop one that takes too
long.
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

A task starts others through a *scope*. `scope` runs a function with a handle,
a `Scope`. `Scope.spawn` starts a task through the handle and carries on without
waiting for it, and the scope does not end until every task started through it
has:

```medaka
import async.{Async, liftIO, sleep}
import async.scope.{Scope, scope}
import time.duration.{millis}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

worker : String -> Int -> Async <Clock, Stdout | e> Unit
worker name ms = defer
  say "\{name} starts"
  sleep (millis ms)
  say "\{name} finishes"

main : Async <Clock, Stdout> Unit
main = scope (owner => defer
  Scope.spawn owner (worker "slow" 400)
  Scope.spawn owner (worker "fast" 50)
  say "main continues")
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

The function given to `scope` reached its last line while both workers were
still asleep, and the scope did not end there. When a call of `scope` answers,
no task started through its handle is running any more, so a task cannot
outlive the scope it belongs to. There is no other way to start a task. A
function that starts a task and returns while the task goes on takes the
`Scope` of its caller as an argument and starts the task through that. A
service that already passes a record of its state to such functions keeps the
`Scope` in that record.

## Getting results back

`Scope.spawn` is for a task whose result is not needed. `Scope.spawnTask`
returns a handle, and `await` waits for the handle's value:

```medaka
import async.{Async, await, liftIO, sleep}
import async.scope.{Scope, scope}
import time.duration.{millis}

slowSquare : Int -> Async <Clock | e> Int
slowSquare n = defer
  sleep (millis 30)
  deferPure (n * n)

main : Async <Clock, Stdout> Unit
main = scope (owner => defer
  task <- Scope.spawnTask owner (slowSquare 7)
  liftIO (_ => putStrLn "computing in the background")
  result <- await task
  liftIO (_ => println result))
```

```medaka-expect
computing in the background
49
```

The common case, starting several tasks and waiting for all of them, is
`concurrent`, a scope with one task for each element of a list. It takes a list
of tasks and produces the list of their results:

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
  Async, Semaphore, Task, await, concurrent, liftIO, newSemaphore, withPermit,
  yield
}
import async.scope.{Scope, scope}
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

startAll : Scope ->
  Semaphore ->
  M.Map String (Task Unit) ->
  List Job ->
  Async <Stdout | e> (M.Map String (Task Unit))
startAll _ _ tasks [] = deferPure tasks
startAll owner sem tasks (job :: rest) = defer
  let (Job name _) = job
  task <- Scope.spawnTask owner (runJob sem tasks job)
  startAll owner sem (M.insert name task tasks) rest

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
main = scope (owner => defer
  sem <- newSemaphore 2
  tasks <- startAll owner sem (M.fromList []) jobs
  concurrent (map await (M.values tasks))
  say "all jobs done")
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

A task is made of steps, and tasks change over between steps. Each line of a
`defer` block is a step, or several when the line runs a task that has steps of
its own. The scheduler runs one step of a task, then one step of the next task
that is ready, and so on around the tasks that have something to do. A task that
parks, in a `sleep`, an `await`, or one of the waiting operations of the next two
chapters, is left out until what it waits for has happened.

Inside one step nothing else runs. The function given to `liftIO` is called and
returns before any other task continues.

`yield` is a step that does nothing, for a task that wants the others to have a
turn at a point of its own choosing:

```medaka
import async.{Async, liftIO, yield}
import async.scope.{Scope, scope}

count : String -> Int -> Async <Stdout | e> Unit
count name n =
  if n > 3 then
    deferPure ()
  else defer
    liftIO (_ => putStrLn "\{name} \{n}")
    yield
    count name (n + 1)

main : Async <Stdout> Unit
main = scope (owner => defer
  Scope.spawn owner (count "a" 1)
  Scope.spawn owner (count "b" 1))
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

**A read and a write that belong together go in one step.** Tasks share memory,
and a `Ref` written by one task is seen by the others. Another task can run
between any two steps, so a value read in one step may be out of date by the time
a later step writes it back:

```medaka
import async.{Async, concurrent, liftIO}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

-- Reads the counter in one step and writes it back in a later one.
addInSteps : String -> Ref Int -> Async <Stdout | e> Unit
addInSteps name cell = defer
  seen <- liftIO (_ => !cell)
  say "\{name} read \{seen}"
  liftIO (_ => cell := seen + 1)

-- Reads and writes in one step.
addAtOnce : Ref Int -> Async <Stdout | e> Unit
addAtOnce cell = liftIO (_ => cell := !cell + 1)

main : Async <Stdout> Unit
main = defer
  let stepped = Ref 0
  let atOnce = Ref 0
  concurrent [addInSteps "a" stepped, addInSteps "b" stepped]
  concurrent [addAtOnce atOnce, addAtOnce atOnce]
  liftIO (_ => println (!stepped, !atOnce))
```

```medaka-expect
a read 0
b read 0
(1, 2)
```

Both tasks read 0 before either wrote, so one of the two additions was lost.
`addAtOnce` reads and writes inside one `liftIO` function, where no other task
can come between them. There is one thread, so a single step never sees another
task's write half done, but a run of steps is not one indivisible action.

**A step that takes long holds up everything.** A long computation inside one
step, or a call that blocks the thread, keeps every other task from running
until it is done. `time.sleep`, `readLine`, and the blocking socket calls in
`net` all stop the whole program, not one task. Each has a form that parks
instead: `async.sleep` here, and the operations in `net_async`, `process_async`
and `stdio_async`.

The order tasks run in is fixed. Tasks that are ready take turns in the order
they became ready, so a program with no timing in it, like the two above,
interleaves the same way on every run.

## Giving up after a time limit

`timeout` runs a task for at most a duration. Its answer is `Some` of the task's
value, or `None` when the time ran out first:

```medaka
import async.{Async, liftIO, sleep, timeout}
import time.duration.{millis}

answerAfter : Int -> Async <Clock | e> Int
answerAfter ms = defer
  sleep (millis ms)
  deferPure 42

main : Async <Clock, Stdout> Unit
main = defer
  quick <- timeout (millis 500) (answerAfter 10)
  slow <- timeout (millis 20) (answerAfter 5000)
  liftIO (_ => println (quick, slow))
```

```medaka-expect
(Some 42, None)
```

The program did not take five seconds. When the second task's 20 milliseconds
were up it was *cancelled*: it stopped in its `sleep`, and the `deferPure 42`
after the sleep never ran.

A task is cancelled only at an operation that can wait, a `sleep`, an `await`, a
`timeout` or one of the waiting operations of the next two chapters, or where it
calls `yield`. It ends there even when the operation would not have had to wait this
time, so a loop that receives from a channel that is never empty still ends. A
step is never cut in half. The task cannot tell that it is being cancelled and cannot
carry on afterwards: the code that called `timeout` gets an ordinary value,
`None`, and decides what happens next.

## Cleaning up

Code after a wait may never run, so what has to happen whether or not the task
is cancelled cannot go there. It goes in `bracket`, which takes three things: a
task that acquires something, a function that releases it, and a function that
uses it.

```medaka
import async.{Async, bracket, liftIO, sleep, timeout}
import time.duration.{millis}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

use : String -> Int -> Async <Clock, Stdout | e> Unit
use name ms = defer
  sleep (millis ms)
  say "\{name} finished its work"

job : String -> Int -> Async <Clock, Stdout | e> Unit
job name ms =
  bracket (say "open \{name}") (_ => say "close \{name}") (_ => use name ms)

main : Async <Clock, Stdout> Unit
main = defer
  a <- timeout (millis 500) (job "a" 10)
  b <- timeout (millis 20) (job "b" 5000)
  liftIO (_ => println (a, b))
```

```medaka-expect
open a
a finished its work
close a
open b
close b
(Some (), None)
```

`b` was cancelled in its `sleep` and never finished its work, and it was closed
all the same. The release runs once, after the use has finished or when the task
is cancelled inside it, and it is not cancelled itself. `finally task cleanup`
is the same for a cleanup with nothing to acquire, and `onCancel task cleanup`
runs its cleanup only when the task is cancelled.

`timeout` cancels its task and the tasks of every scope opened inside it, and
answers only when all of them have stopped and cleaned up:

```medaka
import async.{Async, concurrent, finally, liftIO, sleep, timeout}
import time.duration.{millis}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

fetch : String -> Int -> Async <Clock, Stdout | e> String
fetch name ms =
  finally
    (deferThen (sleep (millis ms)) (_ => deferPure "\{name} took \{ms} ms"))
    (say "\{name} is over")

main : Async <Clock, Stdout> Unit
main = defer
  results <- timeout
    (millis 100)
    (concurrent [fetch "a" 5000, fetch "b" 10, fetch "c" 6000])
  liftIO (_ => println results)
```

```medaka-expect
b is over
a is over
c is over
None
```

`b` finished in time, and `a` and `c` were cancelled together with the
`concurrent` that started them. No task of a scope opened inside a `timeout` is
still running when it answers. The answer is `None` whenever something inside
was stopped that way, even if the task `timeout` was given already had its
value: a `Some` means that the `timeout` cut nothing short. What a scope inside
cancelled itself does not count, as the sections on `Scope.cancel` and `race`
below show.

## Stopping on something other than the clock

`timeout` is a special case of `until`, which runs a task until a *wait* is
satisfied. A wait is a value that says what a task can park on: a moment passing,
a descriptor becoming readable, or an *event*, a flag that another task sets
once. Here one task stops another by setting an event:

```medaka
import async.{
  Async, Event, liftIO, newEvent, setEventInPlace, until, waitEvent, yield
}
import async.scope.{Scope, scope}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

-- Takes one job after another, and never comes to an end by itself.
work : Int -> Async <Stdout | e> Unit
work n = defer
  say "job \{n}"
  yield
  work (n + 1)

announce : Event -> <Stdout> Unit
announce stop =
  putStrLn "stopping"
  setEventInPlace stop

-- Lets the other tasks take `turns` turns, then sets the event.
stopAfter : Int -> Event -> Async <Stdout | e> Unit
stopAfter turns stop =
  if turns > 0 then
    deferThen yield (_ => stopAfter (turns - 1) stop)
  else
    liftIO (_ => announce stop)

main : Async <Stdout> Unit
main = scope (owner => defer
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (stopAfter 5 stop)
  ended <- until (waitEvent stop) (work 1)
  liftIO (_ => println ended))
```

```medaka-expect
job 1
job 2
stopping
job 3
None
```

The worker did not stop at the moment the event was set. It was not waiting
then, so it carried on, and was cancelled at a `yield` soon after: `job 3` got
through first. Setting an event asks for a task to end. The task ends where it
is next able to.

Cancellation is for work that can be dropped where it stands. A task that should
be asked to stop and then finish in its own way, a server that completes the
requests it has before it closes, takes a `CancelToken` of the
[`async.cancel_token`](../stdlib/async.cancel_token.md) module instead and looks
at it where it chooses. `shield task` runs a task that must not be cut in two to
its end even when the task around it is cancelled. The cancellation then takes
effect at the next operation that can wait. A loop that does nothing but
shielded work never reaches one, so it would run on: begin each round with
`checkpoint`, which ends a cancelled task and otherwise does nothing.

## Cancelling the tasks of a scope

A task that is cancelled takes the tasks of its scopes with it: a `timeout`
around a `scope` ends the tasks started through the scope too, and answers only
once they have ended.

Some tasks are meant to go on until they are told to stop. `Scope.cancel`
cancels the tasks of a scope and leaves the function that called it running,
which then gives the scope its value:

```medaka
import async.{Async, liftIO, sleep}
import async.scope.{Scope, scope}
import time.duration.{millis}

tick : Int -> Async <Clock, Stdout | e> Unit
tick n = defer
  sleep (millis 100)
  liftIO (_ => putStrLn "tick \{n}")
  tick (n + 1)

main : Async <Clock, Stdout> Unit
main = defer
  seen <- scope (owner => defer
    Scope.spawn owner (tick 1)
    sleep (millis 250)
    Scope.cancel owner
    deferPure "two ticks")
  liftIO (_ => putStrLn seen)
```

```medaka-expect
tick 1
tick 2
two ticks
```

`Scope.join` waits until no task of the scope is running and leaves the scope
open, for a function that starts a batch of tasks, waits for it, and starts
another.

`race` is a scope for the commonest reason to cancel: several tasks are started
for the same answer, and the first one to finish gives it. The others are
cancelled, and `race` answers once they have ended:

```medaka
import async.{Async, liftIO, race, sleep}
import time.duration.{millis}

mirror : String -> Int -> Async <Clock, Stdout | e> String
mirror name ms = defer
  sleep (millis ms)
  liftIO (_ => putStrLn "\{name} answered")
  deferPure name

main : Async <Clock, Stdout> Unit
main = defer
  first <- race [mirror "a" 400, mirror "b" 40, mirror "c" 200]
  liftIO (_ => println first)
```

```medaka-expect
b answered
Some b
```

The answer is an `Option` because a race of no tasks has no first: `race []` is
`None`.

## Waiting for one of several things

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

Most programs do not call `awaitAny` directly. `timeout` covers the common case,
and the operations in the next two chapters are built from `awaitAny` and come in
forms that take a duration or a deadline as an argument.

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
…: runtime error [E-PANIC]: async: deadlock: every remaining task waits and nothing is left to wake it: 1 on a flag
```

The message counts the tasks by what they wait on. A task that waits for another
task, a channel, a semaphore or a scope is counted as waiting on an event.

Only these waits can be diagnosed this way. A task waiting on a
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
error: rows.mdk:10:2: effect index mismatch: <Stdout> vs <Clock, Stdout>; an effect row in a type argument is invariant, so write the same row on both sides or use a row variable, `<Stdout | e>` [T-EFFECT-INDEX-MISMATCH]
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
