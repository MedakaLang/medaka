# signal

Handling signals, such as the one Ctrl-C sends, so that a program can
clean up before it ends.

Import it in either form:

```
import signal               -- Signal.withCancel
import signal.{withCancel}  -- withCancel
```

A signal is a short message by which the operating system, or another
program, asks this one to do something, most often to end.

`withCancel` runs a task with a `CancelToken` of the `async.cancel_token`
module that is cancelled when a signal arrives. Every operation holding
the token stops, and the program can finish what it has to. `withWatch`
and `next` hand signals over one at a time, for a program that reacts to
them, such as one that reads its settings again on `Hangup`.

```medaka
import async.{Async, awaitAny, liftIO}
import async.cancel_token.{CancelToken}
import signal.{Signal(..)}

main : Async <Clock, Signal, Stdout> Unit
main = defer
  outcome <- Signal.withCancel [Interrupt, Terminate] (token => defer
    _ <- awaitAny [CancelToken.wait token]
    deferPure (Ok "stopped by a signal"))
  liftIO (_ => println (debug outcome))
```

Outside these functions every signal has the effect the system gives it.
Inside them, for the signals they are given:

- A signal that arrives again before `next` has taken it may be reported
once.
- Several watches can be open at a time, up to 16. Each gets every signal
it asked for.
- A signal that was ignored when the watch was opened stays ignored and is
not reported, so a program started with nohup survives a `Hangup`.
- A task that does not yield, or that sits in a call such as `readLine`,
keeps the program from noticing a signal. Once a `Hangup`, `Interrupt`
or `Terminate` has waited three seconds without being taken, the next
one ends the program at once.
- The signals a program cannot watch, SIGKILL and SIGQUIT (Ctrl-\ on
the keyboard) among them, keep their effect.
- A program that was asked to end and did ends with its own exit status,
not as killed by the signal.

A watch takes its signals ahead of an open channel of the `stdio_async`
module.

This works in a program built with `medaka build` and under `medaka run`.
It does not work in the browser or in `medaka repl`.

## `Signal`

```
data Signal
  = Hangup
  | Interrupt
  | Terminate
  | User1
  | User2
  | WindowChange
```

A signal a program can watch for.

- `Hangup` is SIGHUP: the terminal was closed. A long-running program is
often sent it to make it read its settings again.
- `Interrupt` is SIGINT: Ctrl-C on the keyboard.
- `Terminate` is SIGTERM: a request to end, from another program.
- `User1` and `User2` are SIGUSR1 and SIGUSR2, which mean what a program
decides.
- `WindowChange` is SIGWINCH: the terminal changed size.

Instances: `Eq`, `Ord`, `Debug`

[Source of `Signal`](../../stdlib/signal.mdk#L64)

## `Watch`

```
data Watch  -- abstract: the constructors are not exported
```

An open watch: the signals a program asked for, from `withWatch`.

[Source of `Watch`](../../stdlib/signal.mdk#L80)

## `withCancel`

```
withCancel : List Signal -> (CancelToken -> Async <Clock, Signal | e> (Result IoError a)) -> Async <Clock, Signal | e> (Result IoError a)
withCancel signals body
```

Types: [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Runs `body` with a token that is cancelled when one of `signals`
arrives.

Further ones are then ignored for three seconds, and one that comes later
than that ends the program at once, so a user who presses Ctrl-C again is
not kept waiting by a `body` that is slow to stop. When `body` has
finished, the signals have their earlier effect again. The result is that
of `body`, or the error that kept the signals from being watched.

```medaka
import async.{Async, awaitAny, liftIO}
import async.cancel_token as CancelToken
import io_error.{IoError}
import signal.{Signal(..), withCancel}

-- Runs until Ctrl-C, and then says goodbye.
untilStopped : Async <Clock, Signal, Stdout> (Result IoError Unit)
untilStopped =
  withCancel
    [Interrupt, Terminate]
    (token => defer
      awaitAny [CancelToken.wait token]
      liftIO (_ => putStrLn "stopping")
      deferPure (Ok ()))
```

[Source of `withCancel`](../../stdlib/signal.mdk#L112)

## `withWatch`

```
withWatch : List Signal -> (Watch -> Async <Clock, Signal | e> (Result IoError a)) -> Async <Clock, Signal | e> (Result IoError a)
withWatch signals body
```

Types: [`Watch`](#watch), [`Async`](async.md#async-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Runs `body` while watching for `signals`, which `next` reports.

When `body` has finished or been cancelled, the signals have their earlier
effect again, and `next` answers `None` to a task that is still asking. A
signal that was not taken by then is dropped. The result is that of `body`,
or the error that kept the signals from being watched.

[Source of `withWatch`](../../stdlib/signal.mdk#L135)

## `next`

```
next : Watch -> Async <Clock, Signal | e> (Option Signal)
next watch
```

Types: [`Watch`](#watch), [`Async`](async.md#async-1), [`Option`](core.md#option)

The next signal `watch` was asked for, or `None` once the watch is over.

The task parks until one arrives. When two tasks ask, each signal goes to
one of them.

```medaka
import async.{Async}
import io_error.{IoError}
import signal.{Signal(..), Watch, next, withWatch}

-- Runs an action each time the program is sent a hangup signal.
reloadOnHangup : Async <Clock, Signal | e> Unit ->
  Async <Clock, Signal | e> (Result IoError Unit)
reloadOnHangup reload = withWatch [Hangup] (go reload)

go : Async <Clock, Signal | e> Unit ->
  Watch ->
  Async <Clock, Signal | e> (Result IoError Unit)
go reload watch = defer
  got <- next watch
  match got
    None => deferPure (Ok ())
    Some _ => defer
      reload
      go reload watch
```

[Source of `next`](../../stdlib/signal.mdk#L174)

