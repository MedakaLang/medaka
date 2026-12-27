# META
source_lines=1040
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import io_error
import fs.{createSymlink, makeDirAll, rename, withTempDir}
import list.{reverse}
import process.{
  OutputStream(..),
  PipeChoice(..),
  GroupChoice(..),
  ProcessSignal(..),
  SpawnOptions(..),
  ProcessError(..),
  ProcessOperation(..),
  StartError(..),
  LaunchProgress(..),
  launchPaths,
  rawError,
  ExitStatus(..),
  RunEnd(..),
  RunOptions(..),
  RunResult(..),
  start,
  pollExit,
  closeStdin,
  dispose,
  signal,
  streamFd,
  exitFd,
  pid,
  tryRead,
  run,
  runBytes,
  runStreaming,
  runAttached,
  inheritOptions,
  runOptions,
  spawnOptions,
  WorkDir(..),
  rootDir,
  ownDir,
  workDirAt,
  workDirPath,
}
import string.{contains, repeat, replaceAll, trim}
import int as Int
import test.{
  Expectation(..),
  expectAll,
  expectEach,
  expectEqual,
  expectEqualLines,
  expectTextContainsAll,
  expectTrue,
  fail,
  pass,
}

options : SpawnOptions
options = SpawnOptions {
  arguments = ["-c", "read line; exit 42"],
  workDir = rootDir,
  environment = [],
  stdin = Piped,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

waitExit : Process p -> Int -> <Exec p> Expectation
waitExit _ 0 = fail "pollExit remained pending after 1000000 attempts"
waitExit p n = match pollExit p
  Ok (Some (Exited 42)) => pass
  Ok (Some (Exited code)) =>
    fail "pollExit returned exit code \{intToString code}, expected 42"
  Ok (Some (Signalled sig _)) =>
    fail "pollExit returned signal \{intToString sig}, expected exit 42"
  Ok None => waitExit p (n - 1)
  Err _ => fail "pollExit returned an error while waiting for exit 42"

test "process aliases share close, exit and disposal state" =
  match start "/bin/sh" options
    Err _ => fail "start failed"
    Ok p =>
      let alias = p
      match (pollExit p, dispose alias, closeStdin p, closeStdin alias)
        (Ok None, Err StillRunning, Ok _, Ok _) =>
          let exited = waitExit alias 1000000
          match exited
            Fail _ _ _ => exited
            _ => match (pollExit p, dispose alias, dispose p, pollExit alias)
              (Ok (Some (Exited 42)), Ok _, Ok _, Err ProcessClosed) => pass
              _ => fail "terminal alias state"
        _ => fail "live alias state"

test "missing executable is a launch error" =
  match start "/medaka-no-such-image" options
    Err (StartRejected (SpawnFailed ExecImage e)) =>
      expectEqual
        (IoError.NotFound, "ENOENT", Some "/medaka-no-such-image")
        (e.kind, e.code, e.subject)
    _ => fail "missing image did not report ExecImage"

-- An executable script whose `#!` line names an interpreter that does not
-- exist. It is written beside its final name and renamed into place, so a
-- concurrent run never starts a half-written file.
missingInterpreterScript : Unit ->
  <Exec "/bin/sh", Clock> Result ProcessError Unit
missingInterpreterScript () =
  map
    (_ => ())
    (run
      "/bin/sh"
      (sh
        "p=/tmp/medaka-process-test-missing-interpreter; [ -x $p ] || { printf '#!/medaka-no-such-interpreter\\n' > $p.$$ && chmod +x $p.$$ && mv $p.$$ $p; }"))

test "a script whose interpreter is missing says so" =
  match missingInterpreterScript ()
    Err e => fail (display e)
    Ok () => match start "/tmp/medaka-process-test-missing-interpreter" options
      Err (StartRejected e) =>
        expectEqual
          "could not start the program: running it failed: /tmp/medaka-process-test-missing-interpreter: the file exists; the interpreter its #! line names was not found"
          (display e)
      _ => fail "a script with a missing interpreter started"

test "native process retains an owner until stdin closes and exit is reaped" =
  match start "/bin/sh" options
    Err _ => fail "process start failed"
    Ok p =>
      let held = Ref p
      let get = _ => !held
      let owners = [get ()]
      let _ = arrayMake 100000 123
      match owners
        [owner] => match pollExit owner
          Ok None => match closeStdin (get ())
            Ok _ =>
              let exited = waitExit owner 1000000
              match dispose p
                Ok _ => exited
                Err _ => fail "dispose failed"
            Err _ => fail "close stdin failed"
          _ => fail "child was not live"
        _ => fail "owner container lost"

test "a failed start prints as its constructors" =
  match start "/medaka-no-such-image" options
    Err e =>
      expectEqual
        "StartRejected (SpawnFailed ExecImage (IoError { kind = NotFound, code = \"ENOENT\", subject = Some \"/medaka-no-such-image\", message = \"no such file or directory\" }))"
        (debug e)
    Ok _ => fail "missing image started"

-- A ticket and a process have no text, so `()` stands for each.
test "process results print as their constructors" = expectAll [
  expectEqual
    "StartCleanupPending StillRunning <ticket>"
    (debug (StartCleanupPending StillRunning ())),
  expectEqual "LaunchStarted <process>" (debug (LaunchStarted ())),
  expectEqual
    "LaunchFailed (InvalidIO \"bad\")"
    (debug (LaunchFailed (InvalidIO "bad") : LaunchProgress Unit)),
  expectEqual "Some (Signalled 9 False)" (debug (Some (Signalled 9 False))),
  expectEqual "Piped" (debug options.stdin),
  expectTrue (Exited 0 == Exited 0 && Exited 0 /= Signalled 0 False),
]

reap : Process p -> Int -> <Exec p> Bool
reap _ 0 = False
reap p n = match pollExit p
  Ok (Some _) => True
  Ok None => reap p (n - 1)
  Err _ => False

test "signal on a disposed handle is ProcessClosed" =
  let opts =
    { options | arguments = ["-c", "exit 0"], stdin = Null, group = OwnGroup }
  match start "/bin/sh" opts
    Err _ => fail "process start failed"
    Ok p =>
      if reap p 1000000 then match (
        dispose p,
        signal p Terminate,
        signal p Kill,
      )
        (Ok _, Err ProcessClosed, Err ProcessClosed) => pass
        _ => fail "signal after dispose was not ProcessClosed"
      else
        fail "child did not exit"

-- # exitFd

-- What a poll that waits `ms` milliseconds for `fd` to be readable answers
-- for it: 0 when it is not, and None when the poll itself failed.
readableWithin : Int -> Int -> <Clock> Option Int
readableWithin ms fd = match ioPoll (arrayFromList [fd]) (arrayFromList [1]) ms
  Ok ready => match toList ready
    [bits] => Some bits
    _ => None
  Err _ => None

test "exitFd is ready once the child has exited and gone once the exit is collected" =
  let opts = { options | arguments = ["-c", "read line"], group = OwnGroup }
  match start "/bin/sh" opts
    Err _ => fail "process start failed"
    Ok p => match exitFd p
      Err _ => fail "a running child has no exit descriptor"
      Ok fd =>
        let running = readableWithin 0 fd
        let closed = closeStdin p
        let exited = readableWithin 5000 fd
        let collected = reap p 1000000
        let gone = exitFd p
        bestEffort "the child has exited" (dispose p)
        expectAll [
          expectEqual (Some 0) running,
          expectTrue (isOk closed),
          expectTrue (exited /= Some 0 && isSome exited),
          expectTrue collected,
          expectEqual (Err ProcessClosed) gone,
        ]

test "streamFd names the three pipes and no other descriptor of the child" =
  let opts =
    { options | arguments = ["-c", "exit 0"], stdin = Null, group = OwnGroup }
  match start "/bin/sh" opts
    Err _ => fail "process start failed"
    Ok p =>
      let asked = map (n => isOk (streamFd p n)) [0 - 1, 3, 4]
      let _ = reap p 1000000
      bestEffort "the child has exited" (dispose p)
      expectEqual [False, False, False] asked

-- # pid

-- What the child has written to its standard output, once some is there.
firstOutput : Process p -> Int -> <Exec p> Option String
firstOutput _ 0 = None
firstOutput p n = match tryRead p ChildStdout 64
  Ok (Some bytes) =>
    if B.isEmpty bytes then None else Some (B.decodeUtf8Lossy bytes)
  Ok None => firstOutput p (n - 1)
  Err _ => None

test "pid is the number the child reports for itself" =
  let opts =
    { options | arguments = ["-c", "echo $$"], stdin = Null, stdout = Piped }
  match start "/bin/sh" opts
    Err _ => fail "process start failed"
    Ok p =>
      let ours = pid p
      let theirs =
        firstOutput p 1000000 |> flatMap (text => Int.parse (trim text))
      let _ = reap p 1000000
      bestEffort "the child has exited" (dispose p)
      expectAll [
        expectTrue (match ours
          Ok n => n > 0
          Err _ => False),
        expectEqual (Some True) (map (n => ours == Ok n) theirs),
      ]

test "pid is an error once the exit is collected" =
  let opts = { options | arguments = ["-c", "exit 0"], stdin = Null }
  match start "/bin/sh" opts
    Err _ => fail "process start failed"
    Ok p =>
      let before = pid p
      let collected = reap p 1000000
      let after = pid p
      bestEffort "the child has exited" (dispose p)
      let disposed = pid p
      expectAll [
        expectTrue (isOk before),
        expectTrue collected,
        expectTrue (isErr after),
        expectTrue (isErr disposed),
      ]

-- # run

-- A shell script, with a `PATH` so that it can start `head`, `tr` and `sleep`.
sh : String -> RunOptions
sh script = { runOptions |
  arguments = ["-c", script],
  environment = [("PATH", "/usr/bin:/bin")],
}

ended : Int -> String -> String -> RunResult String
ended code o e = RunResult { outcome = Ended (Exited code), out = o, err = e }

-- Seconds taken by `go`, with its answer.
timed : (Unit -> <Exec "/bin/sh", Clock> a) ->
  <Exec "/bin/sh", Clock> (a, Float)
timed go =
  let t0 = monotonicSec ()
  let answer = go ()
  (answer, monotonicSec () - t0)

test "run answers the status, output and error of a program" = expectAll [
  expectEqual
    (Ok (ended 0 "a b\n" ""))
    (run "/bin/echo" { runOptions | arguments = ["a", "b"] }),
  expectEqual
    (Ok (ended 3 "out\n" "err\n"))
    (run "/bin/sh" (sh "echo out; echo err >&2; exit 3")),
  expectEqual
    (Ok RunResult { outcome = Ended (Signalled 9 False), out = "", err = "" })
    (run "/bin/sh" (sh "kill -9 $$")),
]

-- What `runStreaming` handed on from each stream, joined, with how it ended.
streamed : (program : String) ->
  RunOptions ->
  <Exec program, Clock> (Result ProcessError RunEnd, String, String)
streamed program opts =
  let seen = Ref []
  let outcome =
    runStreaming program opts (stream bytes => seen := (stream, bytes) :: !seen)
  let pieces = reverse !seen
  (outcome, textOf ChildStdout pieces, textOf ChildStderr pieces)

textOf : OutputStream -> List (OutputStream, B.Bytes) -> String
textOf stream pieces =
  B.decodeUtf8Lossy
    (B.concat (map snd (filter (piece => fst piece == stream) pieces)))

test "runStreaming hands on what each stream wrote and answers how the run ended" = expectAll
  [
    expectEqual
      (Ok (Ended (Exited 3)), "out\n", "err\n")
      (streamed "/bin/sh" (sh "echo out; echo err >&2; exit 3")),
    expectEqual
      (Ok (Ended (Exited 0)), "hello", "")
      (streamed "/bin/cat" { runOptions |
        input = Some (B.encodeUtf8 "hello"),
      }),
    expectEqual
      (Ok (Ended (Exited 0)), "", "")
      (streamed "/bin/sh" (sh "exit 0")),
  ]

-- A child that writes to its two streams in turn, with no pause between.
alternating : RunOptions
alternating =
  let opts = sh "echo o1; echo e1 >&2; echo o2; echo e2 >&2; exit 2"
  { opts | mergeStderr = True }

test "a merged standard error arrives in standard output in the order written" = expectAll
  [
    expectEqual
      (Ok (ended 2 "o1\ne1\no2\ne2\n" ""))
      (run "/bin/sh" alternating),
    expectEqual
      (Ok (Ended (Exited 2)), "o1\ne1\no2\ne2\n", "")
      (streamed "/bin/sh" alternating),
  ]

test "only standard error can be sent to standard output" =
  let refused choice = match start "/bin/sh" choice
    Err (StartRejected (InvalidSpawn _)) => pass
    _ => fail "a stream other than standard error was sent to standard output"
  expectAll [
    refused { options | stdout = ToStdout },
    refused { options | stdin = ToStdout },
  ]

test "runStreaming hands on a megabyte from each stream" =
  let script =
    "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"
  let (outcome, out, err) = streamed "/bin/sh" (sh script)
  expectAll [
    expectEqual (Ok (Ended (Exited 0))) outcome,
    expectEqualLines (repeat 1048576 "a") out,
    expectEqualLines (repeat 1048576 "b") err,
  ]

-- The first line is handed on while the child sleeps, well before the run ends.
test "runStreaming hands a piece on when it is written, not when the run ends" =
  let t0 = monotonicSec ()
  let first = Ref None
  let outcome = runStreaming "/bin/sh" (sh
    "echo first; sleep 1; echo second") (_ _ =>
    if isNone !first then first := Some (monotonicSec () - t0))
  let took = monotonicSec () - t0
  expectAll [
    expectEqual (Ok (Ended (Exited 0))) outcome,
    expectTrue (took >= 1.0),
    expectTrue (optionOr took !first < took - 0.5),
  ]

test "runStreaming at the time limit ends the child after handing on what it wrote" =
  expectEqual
    (Ok (TimedOut (Signalled 15 False)), "before\n", "oops\n")
    (streamed "/bin/sh" { sh "echo before; echo oops >&2; sleep 30" |
      timeoutMs = Some 200,
    })

test "runStreaming answers a program that does not exist with an error and hands nothing on" =
  let (outcome, out, err) = streamed "/no/such/program" runOptions
  expectAll [
    expectTrue (isErr outcome),
    expectEqual ("", "") (out, err),
  ]

test "run gives the child the working directory and the environment" =
  match workDirAt "/usr"
    Err e => fail (display e)
    Ok usr =>
      let opts = { sh "pwd; echo \"[$FOO]\"" |
        workDir = usr,
        environment = [("PATH", "/usr/bin:/bin"), ("FOO", "bar")],
      }
      expectAll [
        expectEqual (Ok (ended 0 "/usr\n[bar]\n" "")) (run "/bin/sh" opts),
        expectEqual
          (Ok (ended 0 "" ""))
          (run "/usr/bin/env" { runOptions | environment = [] }),
        expectEqual
          (Ok (ended 0 "FOO=1\n" ""))
          (run "/usr/bin/env" { runOptions | environment = [("FOO", "1")] }),
      ]

test "run sends the input and then closes standard input" = expectAll [
  expectEqual
    (Ok (ended 0 "hello" ""))
    (run "/bin/cat" { runOptions | input = Some (B.encodeUtf8 "hello") }),
  expectEqual
    (Ok (ended 0 "" ""))
    (run "/bin/cat" { runOptions | input = Some (B.encodeUtf8 "") }),
  expectEqual
    (Ok (ended 0 "héllo→" ""))
    (run "/bin/cat" { runOptions | input = Some (B.encodeUtf8 "héllo→") }),
]

test "run without input gives the child no input to read" =
  expectEqual (Ok (ended 0 "" "")) (run "/bin/cat" runOptions)

test "run reads a megabyte from each stream while the child runs" =
  let script =
    "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"
  match run "/bin/sh" (sh script)
    Ok r => expectAll [
      expectEqual (Ended (Exited 0)) r.outcome,
      expectEqualLines (repeat 1048576 "a") r.out,
      expectEqualLines (repeat 1048576 "b") r.err,
    ]
    Err e => fail (debug e)

test "run writes a megabyte of input while the child writes it back" =
  let text = repeat 1048576 "x"
  match run "/bin/cat" { runOptions | input = Some (B.encodeUtf8 text) }
    Ok r => expectAll [
      expectEqual (Ended (Exited 0)) r.outcome,
      expectEqualLines text r.out,
    ]
    Err e => fail (debug e)

test "run does not wait for input a child never reads" =
  let text = repeat 1048576 "x"
  expectAll [
    expectEqual
      (Ok (ended 0 "" ""))
      (run "/bin/sh" { sh "exit 0" | input = Some (B.encodeUtf8 text) }),
    expectEqual
      (Ok (ended 0 "" ""))
      (run "/bin/sh" { sh "head -c 1 > /dev/null" |
        input = Some (B.encodeUtf8 text),
      }),
  ]

test "run at the time limit ends the child and keeps what it wrote" =
  let (answer, took) = timed
    (_ => run "/bin/sh" { sh "echo before; echo oops >&2; sleep 30" |
      timeoutMs = Some 200,
    })
  expectAll [
    expectEqual
      (Ok RunResult {
        outcome = TimedOut (Signalled 15 False),
        out = "before\n",
        err = "oops\n",
      })
      answer,
    expectTrue (took >= 0.2),
    expectTrue (took < 5.0),
  ]

test "run lets a child that finishes inside the limit end by itself" =
  expectEqual
    (Ok (ended 0 "quick\n" ""))
    (run "/bin/sh" { sh "echo quick" | timeoutMs = Some 5000 })

test "a time limit at the end of Int is a limit never reached" =
  expectEqual
    (Ok (ended 0 "quick\n" ""))
    (run "/bin/sh" { sh "echo quick" | timeoutMs = Some 4611686018427387903 })

test "a time limit of zero ends the child at the first look" =
  match run "/bin/sh" { sh "sleep 30" | timeoutMs = Some 0 }
    Ok r => expectEqual (TimedOut (Signalled 15 False)) r.outcome
    Err e => fail (debug e)

test "run ends a child that never reads while its input is pending" =
  match run "/bin/sh" { sh "sleep 30" |
    input = Some (B.encodeUtf8 (repeat 1048576 "x")),
    timeoutMs = Some 200,
  }
    Ok r => expectEqual (TimedOut (Signalled 15 False)) r.outcome
    Err e => fail (debug e)

test "an output limit stops a child that never stops writing and keeps its first bytes" =
  let (answer, took) =
    timed (_ => run "/bin/sh" { sh "yes" | outputLimit = Some 10 })
  expectAll [
    expectEqual
      (Ok RunResult {
        outcome = OutputLimited (Signalled 15 False),
        out = "y\ny\ny\ny\ny\n",
        err = "",
      })
      answer,
    expectTrue (took < 5.0),
  ]

test "an output limit holds for standard error as well" =
  expectEqual
    (Ok RunResult {
      outcome = OutputLimited (Signalled 15 False),
      out = "out\n",
      err = "e\ne\n",
    })
    (run "/bin/sh" { sh "echo out; while :; do echo e >&2; done" |
      outputLimit = Some 4,
    })

test "output that reaches the limit exactly lets the child end by itself" =
  expectEqual
    (Ok (ended 0 "quick\n" ""))
    (run "/bin/sh" { sh "echo quick" | outputLimit = Some 6 })

test "an output limit of zero stops the child at its first byte" =
  expectEqual
    (Ok RunResult {
      outcome = OutputLimited (Signalled 15 False),
      out = "",
      err = "",
    })
    (run "/bin/sh" { sh "echo x; sleep 30" | outputLimit = Some 0 })

test "runStreaming hands on no more than the output limit" =
  expectEqual
    (Ok (OutputLimited (Signalled 15 False)), "y\ny\n", "")
    (streamed "/bin/sh" { sh "yes" | outputLimit = Some 4 })

-- Where this program's descriptor `fd` leads, or the null device when it is
-- not open, which is what a child given that stream then has.
ownStream : Int -> <FileRead> String
ownStream fd = resultOr "/dev/null" (readLink "/proc/self/fd/\{intToString fd}")

-- A shell that exits 0 when its descriptor `fd` leads to `target`.
leadsTo : Int -> String -> RunOptions
leadsTo fd target =
  let script = "[ \"$(readlink /proc/$$/fd/\{intToString fd})\" = \"$1\" ]"
  { sh script | arguments = ["-c", script, "sh", target] }

test "runAttached gives the child this program's own three streams" = expectAll
  [
    expectEqual
      (Ok (Ended (Exited 0)))
      (runAttached "/bin/sh" (leadsTo 0 (ownStream 0))),
    expectEqual
      (Ok (Ended (Exited 0)))
      (runAttached "/bin/sh" (leadsTo 1 (ownStream 1))),
    expectEqual
      (Ok (Ended (Exited 0)))
      (runAttached "/bin/sh" (leadsTo 2 (ownStream 2))),
  ]

test "runAttached answers the child's exit code" =
  expectEqual (Ok (Ended (Exited 3))) (runAttached "/bin/sh" (sh "exit 3"))

test "runAttached writes the input to the child when one is given" =
  expectEqual
    (Ok (Ended (Exited 0)))
    (runAttached "/bin/sh" { sh "read line; [ \"$line\" = hi ]" |
      input = Some (B.encodeUtf8 "hi\n"),
    })

test "runAttached stops the child at the time limit" =
  expectEqual
    (Ok (TimedOut (Signalled 15 False)))
    (runAttached "/bin/sh" { sh "exec sleep 30" | timeoutMs = Some 100 })

test "runAttached refuses an output limit, having no output to bound" = expectTrue
  (match runAttached "/bin/sh" { sh "exit 0" | outputLimit = Some 1 }
    Err (InvalidSpawn _) => True
    _ => False)

test "a process error names a host error it has no words for by its number" =
  expectEqual
    "could not collect the exit status: host error 999"
    (display (rawError (5, 999, "waitid")))

test "a process error without a host error number names the step" =
  expectEqual
    "could not close a process stream: close"
    (display (rawError (6, 0, "close")))

test "a host error number becomes a portable kind and the host's code" =
  let described =
    e => match e
      SpawnFailed _ io => (io.kind, io.code, io.subject)
      _ => (IoError.Other, "", None)
  expectEqual
    [
      (IoError.PermissionDenied, "EACCES", None),
      (IoError.TooManyOpenFiles, "EMFILE", None),
      (IoError.Other, "EUNKNOWN", None),
      (IoError.Other, "EUNKNOWN", None),
    ]
    [
      described (rawError (4, 13, "child setup")),
      described (rawError (1, 24, "pipe2")),
      described (rawError (2, 999, "clone3")),
      described (rawError (4, 0, "child setup")),
    ]

test "launchPaths names the directory or the program and leaves other errors alone" =
  let subjectOf =
    e => match e
      SpawnFailed _ io => io.subject
      _ => None
  let opts = { options | workDir = WorkDir "/work" }
  expectEqual
    [Some "/work", Some "/bin/prog", None]
    [
      subjectOf (launchPaths "/bin/prog" opts (rawError (3, 2, "child setup"))),
      subjectOf (launchPaths "/bin/prog" opts (rawError (4, 2, "child setup"))),
      subjectOf (launchPaths "/bin/prog" opts (rawError (2, 11, "clone3"))),
    ]

-- Whether the process `pid` has gone: it has no entry, or it is a zombie
-- that only awaits its parent.
gone : Int -> Int -> <FileRead, Clock> Bool
gone _ 0 = False
gone pid tries = match readFile "/proc/\{pid}/stat"
  Err _ => True
  Ok stat =>
    if contains ") Z " stat then
      True
    else
      sleepMs 20
      gone pid (tries - 1)

-- Starts a background `sleep` that prints its process number, runs the
-- script under a limit, and says whether the `sleep` was gone afterwards.
survivor : String -> ExitStatus -> <Exec "/bin/sh", Clock, FileRead> Expectation
survivor script status =
  let (answer, took) =
    timed (_ => run "/bin/sh" { sh script | timeoutMs = Some 200 })
  match answer
    Err e => fail (debug e)
    Ok r => match Int.parse (trim r.out)
      None => fail "no process number in \{debug r.out}"
      Some pid => expectAll [
        expectEqual (TimedOut status) r.outcome,
        expectTrue (took < 5.0),
        expectTrue (gone pid 100),
      ]

test "run at the time limit ends the whole process group" =
  survivor "sleep 30 & echo $!; wait" (Signalled 15 False)

test "run kills a group that ignores the request to stop" =
  survivor "trap '' TERM; sleep 30 & echo $!; wait" (Signalled 9 False)

test "run ends what a finished child left running in its group" =
  let (answer, took) = timed (_ => run "/bin/sh" (sh "sleep 30 & echo hi"))
  expectAll [
    expectEqual (Ok (ended 0 "hi\n" "")) answer,
    expectTrue (took < 5.0),
  ]

test "run answers a program that does not exist with an error" = expectAll [
  expectTrue (match run "/medaka-no-such-image" runOptions
    Err (SpawnFailed ExecImage e) => e.kind == IoError.NotFound
    _ => False),
  expectTrue (match run "relative/path" runOptions
    Err (InvalidSpawn _) => True
    _ => False),
]

test "run looks a program name up in PATH" = expectAll [
  expectEqual
    (Ok (ended 3 "out\n" ""))
    (run "sh" { inheritOptions () | arguments = ["-c", "echo out; exit 3"] }),
  expectEqual
    (Ok (ended 0 "a\n" ""))
    (runBytes "echo" { runOptions | arguments = ["a"] }
      |> map (r => ended 0 (B.decodeUtf8Lossy r.out) (B.decodeUtf8Lossy r.err))),
]

test "run gives a name the child's argument zero, as a shell does" =
  expectEqual
    (Ok (ended 0 "sh\n" ""))
    (run "sh" { runOptions | arguments = ["-c", "echo $0"] })

test "run answers a name PATH has no program for with an error that names it" = expectAll
  [
    expectTrue (match run "medaka-no-such-program" runOptions
      Err (SpawnFailed ExecImage e) =>
        e.kind == IoError.NotFound && e.subject == Some "medaka-no-such-program"
      _ => False),
    expectTrue (match run "" runOptions
      Err (SpawnFailed ExecImage e) => e.kind == IoError.NotFound
      _ => False),
  ]

-- A name is looked up by this program, in its own `PATH`: a file of that name
-- in the child's working directory, or in a `PATH` given to the child, is not
-- what runs.
onlyHere : Unit -> <Exec "/bin/sh", Clock> Result ProcessError Unit
onlyHere _ =
  map
    (_ => ())
    (run
      "/bin/sh"
      (sh
        "d=/tmp/medaka-process-test-only-here; [ -x $d/medaka-only-here ] || { mkdir -p $d && printf '#!/bin/sh\\necho ran\\n' > $d/t.$$ && chmod +x $d/t.$$ && mv $d/t.$$ $d/medaka-only-here; }"))

test "run does not look a name up in the child's directory or environment" =
  let dir = "/tmp/medaka-process-test-only-here"
  match onlyHere ()
    Err e => fail (display e)
    Ok () => match workDirAt dir
      Err e => fail (display e)
      Ok here =>
        let opts =
          { runOptions | workDir = here, environment = [("PATH", dir)] }
        expectAll [
          expectEqual
            (Ok (ended 0 "ran\n" ""))
            (run "/tmp/medaka-process-test-only-here/medaka-only-here" opts),
          expectTrue (match run "medaka-only-here" opts
            Err (SpawnFailed ExecImage e) => e.kind == IoError.NotFound
            _ => False),
        ]

test "start and a relative path keep the absolute-path rule" = expectAll [
  expectTrue (match start "sh" spawnOptions
    Err (StartRejected (InvalidSpawn _)) => True
    _ => False),
  expectTrue (match run "./sh" runOptions
    Err (InvalidSpawn _) => True
    _ => False),
  expectTrue (match run "bin/sh" { runOptions | workDir = rootDir }
    Err (InvalidSpawn _) => True
    _ => False),
]

test "run answers a missing working directory with an error that names it" = expectEqual
  "could not start the program: entering its working directory failed: /medaka-no-such-dir: no such file or directory"
  (match run "/bin/sh" { sh "exit 0" | workDir = WorkDir "/medaka-no-such-dir" }
    Err e => display e
    Ok _ => "ran")

-- # WorkDir

-- The path of the answer, or the kind of the refusal.
asked : (dir : String) -> <FileRead dir> Result IoError.Kind String
asked dir = match workDirAt dir
  Ok d => Ok (workDirPath d)
  Err e => Err e.kind

test "workDirAt answers a directory that exists with its path" =
  expectEqual (Ok "/usr") (asked "/usr")

test "workDirAt refuses what is not an absolute directory" = expectEach [
  (
    "a missing path",
    expectEqual (Err IoError.NotFound) (asked "/medaka-no-such-dir"),
  ),
  ("a file", expectEqual (Err IoError.NotADirectory) (asked "/bin/sh")),
  ("a relative path", expectEqual (Err IoError.InvalidInput) (asked "usr")),
]

-- What `body` says of a directory `sub` made in a temporary directory, with
-- that directory's resolved path, which `body` is given, written `BASE`.
inTree : String -> (String -> <IO> String) -> <IO> String
inTree sub body =
  match withTempDir "medaka-workdir-" (made => match canonicalizePath made
    Err e => "canonicalizePath: \{e}"
    Ok base => match makeDirAll "\{base}/\{sub}"
      Err e => "makeDirAll: \{display e}"
      Ok () => replaceAll base "BASE" (body base))
    Ok said => said
    Err e => "withTempDir: \{display e}"

-- A launch of `/bin/pwd` in the directory `a/b` of a temporary directory,
-- after `change` has acted on that tree: what the child printed, or the step
-- that failed and the host's code.
launchedAfter : (String -> <FileRead, FileWrite, FileLink> Result IoError.IoError Unit) ->
  <IO> String
launchedAfter change = inTree "a/b" (base => match workDirAt "\{base}/a/b"
  Err e => "workDirAt: \{display e}"
  Ok here => match change base
    Err e => "change: \{display e}"
    Ok () => match run "/bin/pwd" { runOptions | workDir = here }
      Ok done => trim done.out
      Err (SpawnFailed step e) => "\{debug step} \{e.code}"
      Err e => display e)

test "workDirAt answers a path through a link with the directory it leads to" =
  expectEqual
    "BASE/real"
    (inTree "real" (base => match createSymlink "real" "\{base}/via"
      Err e => display e
      Ok () => match workDirAt "\{base}/via"
        Err e => display e
        Ok here => workDirPath here))

test "a launch enters the directory at its path and follows no link put there since" = expectEach
  [
    ("nothing changed", expectEqual "BASE/a/b" (launchedAfter (_ => Ok ()))),
    (
      "the directory itself replaced by a link",
      expectEqual
        "Chdir ELOOP"
        (launchedAfter (at => do
          () <- rename "\{at}/a/b" "\{at}/a/moved"
          createSymlink "/usr" "\{at}/a/b")),
    ),
    (
      "a directory above it replaced by a link",
      expectEqual
        "Chdir ELOOP"
        (launchedAfter (at => do
          () <- rename "\{at}/a" "\{at}/moved"
          createSymlink "moved" "\{at}/a")),
    ),
    (
      "another directory moved to the path",
      expectEqual
        "BASE/a/b"
        (launchedAfter (at => do
          () <- rename "\{at}/a" "\{at}/moved"
          makeDirAll "\{at}/a/b")),
    ),
    (
      "the directory gone",
      expectEqual
        "Chdir ENOENT"
        (launchedAfter (at => rename "\{at}/a" "\{at}/moved")),
    ),
  ]

-- A program's text cannot hold a byte that is not UTF-8, so the shell makes
-- the directory `x\377/d` and the link `via` to it, and removes them, which
-- `withTempDir` cannot.
test "workDirAt refuses a path that resolves to one that is not valid UTF-8" =
  let odd = "\"$(printf 'x\\377')\""
  let shellIn base steps =
    let opts = { sh steps | arguments = ["-c", "cd \"$0\" && \{steps}", base] }
    match run "/bin/sh" opts
      Ok done => if done.outcome == Ended (Exited 0) then "" else done.err
      Err e => display e
  expectEqual
    "Err InvalidData, Ok \"BASE/x\u{fffd}\""
    (inTree "x\u{fffd}" (base =>
      let made = shellIn base "mkdir -p \{odd}/d && ln -s \{odd}/d via"
      let said =
        "\{debug (asked "\{base}/via")}, \{debug (asked "\{base}/x\u{fffd}")}"
      let cleared = shellIn base "rm via && rmdir \{odd}/d \{odd}"
      "\{made}\{cleared}\{said}"))

-- How many descriptors this process has open.
openDescriptors : Unit -> <FileRead> Int
openDescriptors _ = match listDir "/proc/self/fd"
  Ok names => length names
  Err _ => -1

test "a launch leaves no descriptor of its working directory open" =
  let before = openDescriptors ()
  let entered =
    map
      (_ => match run "/bin/pwd" { runOptions | workDir = WorkDir "/usr" }
        Ok done => trim done.out
        Err e => display e)
      [1..=20]
  let refused =
    map
      (_ => match run "/bin/pwd" { runOptions |
        workDir = WorkDir "/medaka-no-such-dir",
      }
        Err (SpawnFailed step e) => "\{debug step} \{e.code}"
        _ => "ran")
      [1..=20]
  expectAll [
    expectEqual (map (_ => "/usr") [1..=20]) entered,
    expectEqual (map (_ => "Chdir ENOENT") [1..=20]) refused,
    expectEqual before (openDescriptors ()),
  ]

test "ownDir is the directory the program is in" = match currentDir ()
  Err e => fail "currentDir failed: \{e}"
  Ok dir => expectEqual dir (workDirPath (ownDir ()))

test "a launch in ownDir starts the child in the directory the program is in" =
  match currentDir ()
    Err e => fail "currentDir failed: \{e}"
    Ok dir =>
      expectEqual
        (Ok (ended 0 "\{dir}\n" ""))
        (run "/bin/pwd" { runOptions | workDir = ownDir () })

test "run replaces bytes that are not UTF-8 and runBytes keeps them" =
  let raw = B.fromArrayAssumeByteDomain [|255, 97|]
  expectAll [
    expectEqual
      (Ok (ended 0 "\u{fffd}a" ""))
      (run "/bin/sh" (sh "printf '\\377a'")),
    expectEqual
      (Ok RunResult { outcome = Ended (Exited 0), out = raw, err = empty })
      (runBytes "/bin/sh" (sh "printf '\\377a'")),
  ]

test "input bytes that are not UTF-8 reach the child as they are" =
  let raw = B.fromArrayAssumeByteDomain [|255, 0, 97|]
  expectEqual
    (Ok RunResult { outcome = Ended (Exited 0), out = raw, err = empty })
    (runBytes "/bin/cat" { runOptions | input = Some raw })

shRuns : Int -> String -> Option Int -> <Exec "/bin/sh", Clock> Unit
shRuns n0 script limit = go n0
  where
    go 0 = ()
    go n =
      bestEffort
        "only the descriptors left behind are looked at"
        (run "/bin/sh" { sh script | timeoutMs = limit })
      go (n - 1)

missingRuns : Int -> <Exec "/medaka-no-such-image", Clock> Unit
missingRuns 0 = ()
missingRuns n =
  bestEffort
    "only the descriptors left behind are looked at"
    (run "/medaka-no-such-image" runOptions)
  missingRuns (n - 1)

-- The descriptor number of a new child's standard output pipe. The lowest
-- free number is taken, so it grows when earlier runs left descriptors open.
nextFd : Unit -> <Exec "/bin/sh"> Int
nextFd () =
  let opts = { options |
    arguments = ["-c", "exit 0"],
    stdin = Null,
    stdout = Piped,
    stderr = Piped,
    group = OwnGroup,
  }
  match start "/bin/sh" opts
    Err _ => 0 - 1
    Ok p =>
      let fd = match streamFd p 1
        Ok n => n
        Err _ => 0 - 1
      let _ = reap p 1000000
      bestEffort "the child has exited" (dispose p)
      fd

test "run releases the child's descriptors on every path" =
  let before = nextFd ()
  shRuns 60 "echo done" None
  shRuns 5 "sleep 30" (Some 20)
  shRuns 20 "exit 0" None
  missingRuns 20
  expectAll [expectTrue (before > 2), expectEqual before (nextFd ())]

-- # inheritOptions

envValue : String -> List (String, String) -> Option String
envValue _ [] = None
envValue name ((n, v) :: rest) =
  if n == name then Some v else envValue name rest

test "inheritOptions starts the child in the directory the program is in" =
  match currentDir ()
    Err e => fail "currentDir failed: \{e}"
    Ok dir => expectAll [
      expectEqual dir (workDirPath (inheritOptions ()).workDir),
      expectEqual
        (Ok (ended 0 "\{dir}\n" ""))
        (run "/bin/sh" { inheritOptions () | arguments = ["-c", "pwd -P"] }),
    ]

test "inheritOptions gives the child the program's variables and one more" =
  let opts = { inheritOptions () |
    arguments = ["-c", "printenv MDK_INHERIT_TEST"],
    environment = ("MDK_INHERIT_TEST", "v=w") :: (inheritOptions ()).environment,
  }
  expectEqual (Ok (ended 0 "v=w\n" "")) (run "/bin/sh" opts)

test "inheritOptions keeps the other fields of runOptions" = expectAll [
  expectEqual runOptions.arguments (inheritOptions ()).arguments,
  expectEqual runOptions.input (inheritOptions ()).input,
  expectEqual runOptions.timeoutMs (inheritOptions ()).timeoutMs,
  expectEqual (environment ()) (inheritOptions ()).environment,
]

test "environment lists PATH with the value getEnv gives" =
  expectEqual (getEnv "PATH") (envValue "PATH" (environment ()))

test "environment has no entry with an empty name" =
  expectTrue (all (entry => fst entry /= "") (environment ()))

-- How a child given one variable ends, or why it was not started.
withVariable : String ->
  <Clock, Exec "/usr/bin/true"> Result ProcessError RunEnd
withVariable name =
  map
    (result => result.outcome)
    (run "/usr/bin/true" { runOptions | environment = [(name, "/no/such/x")] })

test "a variable that loads code into the child is refused" =
  expectAll
    (map
      (name => match withVariable name
        Err (InvalidSpawn why) => expectTextContainsAll ["loads code"] why
        other => fail "\{name}: \{debug other}")
      [
        "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT", "DYLD_INSERT_LIBRARIES",
        "GCONV_PATH"
      ])

test "a variable that only looks like one is passed on" =
  expectAll
    (map
      (name => expectEqual (Ok (Ended (Exited 0))) (withVariable name))
      ["LD", "LDFLAGS", "XLD_PRELOAD", "ld_preload", "GCONV_PATHS"])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseName ("io_error")))
(DUse false (UseAlias ("io_error") "IoError"))
(DUse false (UseGroup ("fs") ((mem "createSymlink" false) (mem "makeDirAll" false) (mem "rename" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "OutputStream" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ProcessSignal" true) (mem "SpawnOptions" true) (mem "ProcessError" true) (mem "ProcessOperation" true) (mem "StartError" true) (mem "LaunchProgress" true) (mem "launchPaths" false) (mem "rawError" false) (mem "ExitStatus" true) (mem "RunEnd" true) (mem "RunOptions" true) (mem "RunResult" true) (mem "start" false) (mem "pollExit" false) (mem "closeStdin" false) (mem "dispose" false) (mem "signal" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pid" false) (mem "tryRead" false) (mem "run" false) (mem "runBytes" false) (mem "runStreaming" false) (mem "runAttached" false) (mem "inheritOptions" false) (mem "runOptions" false) (mem "spawnOptions" false) (mem "WorkDir" true) (mem "rootDir" false) (mem "ownDir" false) (mem "workDirAt" false) (mem "workDirPath" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "repeat" false) (mem "replaceAll" false) (mem "trim" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectEqualLines" false) (mem "expectTextContainsAll" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "read line; exit 42")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "waitExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Expectation")))))
(DFunDef false "waitExit" (PWild (PLit (LInt 0))) (EApp (EVar "fail") (ELit (LString "pollExit remained pending after 1000000 attempts"))))
(DFunDef false "waitExit" ((PVar "p") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PCon "Exited" (PLit (LInt 42))))) () (EVar "pass")) (arm (PCon "Ok" (PCon "Some" (PCon "Exited" (PVar "code")))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "pollExit returned exit code ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", expected 42"))))) (arm (PCon "Ok" (PCon "Some" (PCon "Signalled" (PVar "sig") PWild))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "pollExit returned signal ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sig")))) (ELit (LString ", expected exit 42"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "waitExit") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "pollExit returned an error while waiting for exit 42"))))))
(DTest false "process aliases share close, exit and disposal state" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "options")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "alias") (EVar "p")) (DoExpr (EMatch (ETuple (EApp (EVar "pollExit") (EVar "p")) (EApp (EVar "dispose") (EVar "alias")) (EApp (EVar "closeStdin") (EVar "p")) (EApp (EVar "closeStdin") (EVar "alias"))) (arm (PTuple (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "StillRunning")) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "exited") (EApp (EApp (EVar "waitExit") (EVar "alias")) (ELit (LInt 1000000)))) (DoExpr (EMatch (EVar "exited") (arm (PCon "Fail" PWild PWild PWild) () (EVar "exited")) (arm PWild () (EMatch (ETuple (EApp (EVar "pollExit") (EVar "p")) (EApp (EVar "dispose") (EVar "alias")) (EApp (EVar "dispose") (EVar "p")) (EApp (EVar "pollExit") (EVar "alias"))) (arm (PTuple (PCon "Ok" (PCon "Some" (PCon "Exited" (PLit (LInt 42))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "terminal alias state")))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "live alias state"))))))))))
(DTest false "missing executable is a launch error" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/medaka-no-such-image"))) (EVar "options")) (arm (PCon "Err" (PCon "StartRejected" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e")))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "IoError.NotFound") (ELit (LString "ENOENT")) (EApp (EVar "Some") (ELit (LString "/medaka-no-such-image"))))) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "code") (EFieldAccess (EVar "e") "subject")))) (arm PWild () (EApp (EVar "fail") (ELit (LString "missing image did not report ExecImage"))))))
(DTypeSig false "missingInterpreterScript" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "missingInterpreterScript" ((PLit LUnit)) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "p=/tmp/medaka-process-test-missing-interpreter; [ -x $p ] || { printf '#!/medaka-no-such-interpreter\\n' > $p.$$ && chmod +x $p.$$ && mv $p.$$ $p; }"))))))
(DTest false "a script whose interpreter is missing says so" (EMatch (EApp (EVar "missingInterpreterScript") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EVar "start") (ELit (LString "/tmp/medaka-process-test-missing-interpreter"))) (EVar "options")) (arm (PCon "Err" (PCon "StartRejected" (PVar "e"))) () (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: running it failed: /tmp/medaka-process-test-missing-interpreter: the file exists; the interpreter its #! line names was not found"))) (EApp (EVar "display") (EVar "e")))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a script with a missing interpreter started"))))))))
(DTest false "native process retains an owner until stdin closes and exit is reaped" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "options")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "p"))) (DoLet false false (PVar "get") (ELam (PWild) (EUnOp "!" (EVar "held")))) (DoLet false false (PVar "owners") (EListLit (EApp (EVar "get") (ELit LUnit)))) (DoLet false false PWild (EApp (EApp (EVar "arrayMake") (ELit (LInt 100000))) (ELit (LInt 123)))) (DoExpr (EMatch (EVar "owners") (arm (PList (PVar "owner")) () (EMatch (EApp (EVar "pollExit") (EVar "owner")) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "closeStdin") (EApp (EVar "get") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "exited") (EApp (EApp (EVar "waitExit") (EVar "owner")) (ELit (LInt 1000000)))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EVar "exited")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "dispose failed")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "close stdin failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "child was not live")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "owner container lost"))))))))))
(DTest false "a failed start prints as its constructors" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/medaka-no-such-image"))) (EVar "options")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectEqual") (ELit (LString "StartRejected (SpawnFailed ExecImage (IoError { kind = NotFound, code = \"ENOENT\", subject = Some \"/medaka-no-such-image\", message = \"no such file or directory\" }))"))) (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "missing image started"))))))
(DTest false "process results print as their constructors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "StartCleanupPending StillRunning <ticket>"))) (EApp (EVar "debug") (EApp (EApp (EVar "StartCleanupPending") (EVar "StillRunning")) (ELit LUnit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LaunchStarted <process>"))) (EApp (EVar "debug") (EApp (EVar "LaunchStarted") (ELit LUnit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LaunchFailed (InvalidIO \"bad\")"))) (EApp (EVar "debug") (EAnnot (EApp (EVar "LaunchFailed") (EApp (EVar "InvalidIO") (ELit (LString "bad")))) (TyApp (TyCon "LaunchProgress") (TyCon "Unit"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Signalled 9 False)"))) (EApp (EVar "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Piped"))) (EApp (EVar "debug") (EFieldAccess (EVar "options") "stdin"))) (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "==" (EApp (EVar "Exited") (ELit (LInt 0))) (EApp (EVar "Exited") (ELit (LInt 0)))) (EBinOp "/=" (EApp (EVar "Exited") (ELit (LInt 0))) (EApp (EApp (EVar "Signalled") (ELit (LInt 0))) (EVar "False"))))))))
(DTypeSig false "reap" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "reap" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "reap" ((PVar "p") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "reap") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTest false "signal on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EIf (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000))) (EMatch (ETuple (EApp (EVar "dispose") (EVar "p")) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Terminate")) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed")) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "signal after dispose was not ProcessClosed"))))) (EApp (EVar "fail") (ELit (LString "child did not exit")))))))))
(DTypeSig false "readableWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "readableWithin" ((PVar "ms") (PVar "fd")) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EApp (EVar "arrayFromList") (EListLit (EVar "fd")))) (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 1))))) (EVar "ms")) (arm (PCon "Ok" (PVar "ready")) () (EMatch (EApp (EVar "toList") (EVar "ready")) (arm (PList (PVar "bits")) () (EApp (EVar "Some") (EVar "bits"))) (arm PWild () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "exitFd is ready once the child has exited and gone once the exit is collected" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "read line")))) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "a running child has no exit descriptor")))) (arm (PCon "Ok" (PVar "fd")) () (EBlock (DoLet false false (PVar "running") (EApp (EApp (EVar "readableWithin") (ELit (LInt 0))) (EVar "fd"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EApp (EVar "readableWithin") (ELit (LInt 5000))) (EVar "fd"))) (DoLet false false (PVar "collected") (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoLet false false (PVar "gone") (EApp (EVar "exitFd") (EVar "p"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "running")) (EApp (EVar "expectTrue") (EApp (EVar "isOk") (EVar "closed"))) (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "/=" (EVar "exited") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "isSome") (EVar "exited")))) (EApp (EVar "expectTrue") (EVar "collected")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "ProcessClosed"))) (EVar "gone")))))))))))))
(DTest false "streamFd names the three pipes and no other descriptor of the child" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "isOk") (EApp (EApp (EVar "streamFd") (EVar "p")) (EVar "n"))))) (EListLit (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LInt 3)) (ELit (LInt 4))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "False") (EVar "False") (EVar "False"))) (EVar "asked")))))))))
(DTypeSig false "firstOutput" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstOutput" (PWild (PLit (LInt 0))) (EVar "None"))
(DFunDef false "firstOutput" ((PVar "p") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 64))) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EIf (EApp (EVar "B.isEmpty") (EVar "bytes")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "B.decodeUtf8Lossy") (EVar "bytes"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "firstOutput") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "pid is the number the child reports for itself" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo $$")))) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "ours") (EApp (EVar "pid") (EVar "p"))) (DoLet false false (PVar "theirs") (EBinOp "|>" (EApp (EApp (EVar "firstOutput") (EVar "p")) (ELit (LInt 1000000))) (EApp (EVar "flatMap") (ELam ((PVar "text")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "text"))))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EVar "ours") (arm (PCon "Ok" (PVar "n")) () (EBinOp ">" (EVar "n") (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "==" (EVar "ours") (EApp (EVar "Ok") (EVar "n"))))) (EVar "theirs"))))))))))))
(DTest false "pid is an error once the exit is collected" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "before") (EApp (EVar "pid") (EVar "p"))) (DoLet false false (PVar "collected") (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoLet false false (PVar "after") (EApp (EVar "pid") (EVar "p"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "pid") (EVar "p"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isOk") (EVar "before"))) (EApp (EVar "expectTrue") (EVar "collected")) (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "after"))) (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "disposed"))))))))))))
(DTypeSig false "sh" (TyFun (TyCon "String") (TyCon "RunOptions")))
(DFunDef false "sh" ((PVar "script")) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (ELit (LString "/usr/bin:/bin"))))))))
(DTypeSig false "ended" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "RunResult") (TyCon "String"))))))
(DFunDef false "ended" ((PVar "code") (PVar "o") (PVar "e")) (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (EVar "code")))) (fa "out" (EVar "o")) (fa "err" (EVar "e")))))
(DTypeSig false "timed" (TyFun (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyVar "a"))) (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyTuple (TyVar "a") (TyCon "Float")))))
(DFunDef false "timed" ((PVar "go")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "go") (ELit LUnit))) (DoExpr (ETuple (EVar "answer") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0"))))))
(DTest false "run answers the status, output and error of a program" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "a b\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/echo"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "a")) (ELit (LString "b")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 3))) (ELit (LString "out\n"))) (ELit (LString "err\n"))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo out; echo err >&2; exit 3"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False")))) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "kill -9 $$"))))))))
(DTypeSig false "streamed" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")) (TyCon "String") (TyCon "String"))))))
(DFunDef false "streamed" ((PVar "program") (PVar "opts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EVar "runStreaming") (EVar "program")) (EVar "opts")) (ELam ((PVar "stream") (PVar "bytes")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "stream") (EVar "bytes")) (EUnOp "!" (EVar "seen"))))))) (DoLet false false (PVar "pieces") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (DoExpr (ETuple (EVar "outcome") (EApp (EApp (EVar "textOf") (EVar "ChildStdout")) (EVar "pieces")) (EApp (EApp (EVar "textOf") (EVar "ChildStderr")) (EVar "pieces"))))))
(DTypeSig false "textOf" (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "OutputStream") (TyCon "B.Bytes"))) (TyCon "String"))))
(DFunDef false "textOf" ((PVar "stream") (PVar "pieces")) (EApp (EVar "B.decodeUtf8Lossy") (EApp (EVar "B.concat") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "piece")) (EBinOp "==" (EApp (EVar "fst") (EVar "piece")) (EVar "stream")))) (EVar "pieces"))))))
(DTest false "runStreaming hands on what each stream wrote and answers how the run ended" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 3))))) (ELit (LString "out\n")) (ELit (LString "err\n")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo out; echo err >&2; exit 3"))))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "hello")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hello"))))))))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "exit 0"))))))))
(DTypeSig false "alternating" (TyCon "RunOptions"))
(DFunDef false "alternating" () (EBlock (DoLet false false (PVar "opts") (EApp (EVar "sh") (ELit (LString "echo o1; echo e1 >&2; echo o2; echo e2 >&2; exit 2")))) (DoExpr (ERecordUpdate (EVar "opts") ((fa "mergeStderr" (EVar "True")))))))
(DTest false "a merged standard error arrives in standard output in the order written" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 2))) (ELit (LString "o1\ne1\no2\ne2\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "alternating"))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 2))))) (ELit (LString "o1\ne1\no2\ne2\n")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EVar "alternating"))))))
(DTest false "only standard error can be sent to standard output" (EBlock (DoLet false true (PVar "refused") (ELam ((PVar "choice")) (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "choice")) (arm (PCon "Err" (PCon "StartRejected" (PCon "InvalidSpawn" PWild))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "a stream other than standard error was sent to standard output"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "refused") (ERecordUpdate (EVar "options") ((fa "stdout" (EVar "ToStdout"))))) (EApp (EVar "refused") (ERecordUpdate (EVar "options") ((fa "stdin" (EVar "ToStdout"))))))))))
(DTest false "runStreaming hands on a megabyte from each stream" (EBlock (DoLet false false (PVar "script") (ELit (LString "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"))) (DoLet false false (PTuple (PVar "outcome") (PVar "out") (PVar "err")) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (EVar "script")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EVar "outcome")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "a")))) (EVar "out")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "b")))) (EVar "err")))))))
(DTest false "runStreaming hands a piece on when it is written, not when the run ends" (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "first") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EVar "runStreaming") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo first; sleep 1; echo second")))) (ELam (PWild PWild) (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "first"))) (EApp (EApp (EVar "$setRef") (EVar "first")) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0")))) (ELit LUnit))))) (DoLet false false (PVar "took") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EVar "outcome")) (EApp (EVar "expectTrue") (EBinOp ">=" (EVar "took") (ELit (LFloat 1.0)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EApp (EVar "optionOr") (EVar "took")) (EUnOp "!" (EVar "first"))) (EBinOp "-" (EVar "took") (ELit (LFloat 0.5))))))))))
(DTest false "runStreaming at the time limit ends the child after handing on what it wrote" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (ELit (LString "before\n")) (ELit (LString "oops\n")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo before; echo oops >&2; sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))
(DTest false "runStreaming answers a program that does not exist with an error and hands nothing on" (EBlock (DoLet false false (PTuple (PVar "outcome") (PVar "out") (PVar "err")) (EApp (EApp (EVar "streamed") (ELit (LString "/no/such/program"))) (EVar "runOptions"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "outcome"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (ETuple (EVar "out") (EVar "err"))))))))
(DTest false "run gives the child the working directory and the environment" (EMatch (EApp (EVar "workDirAt") (ELit (LString "/usr"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PCon "Ok" (PVar "usr")) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "sh") (ELit (LString "pwd; echo \"[$FOO]\""))) ((fa "workDir" (EVar "usr")) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (ELit (LString "/usr/bin:/bin"))) (ETuple (ELit (LString "FOO")) (ELit (LString "bar")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "/usr\n[bar]\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/env"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "FOO=1\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/env"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit (ETuple (ELit (LString "FOO")) (ELit (LString "1"))))))))))))))))
(DTest false "run sends the input and then closes standard input" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "hello"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hello"))))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString ""))))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "héllo→"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "héllo→"))))))))))))
(DTest false "run without input gives the child no input to read" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (EVar "runOptions"))))
(DTest false "run reads a megabyte from each stream while the child runs" (EBlock (DoLet false false (PVar "script") (ELit (LString "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (EVar "script"))) (arm (PCon "Ok" (PVar "r")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (EFieldAccess (EVar "r") "outcome")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "a")))) (EFieldAccess (EVar "r") "out")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "b")))) (EFieldAccess (EVar "r") "err"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e"))))))))
(DTest false "run writes a megabyte of input while the child writes it back" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text"))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (EFieldAccess (EVar "r") "outcome")) (EApp (EApp (EVar "expectEqualLines") (EVar "text")) (EFieldAccess (EVar "r") "out"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e"))))))))
(DTest false "run does not wait for input a child never reads" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "head -c 1 > /dev/null"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text")))))))))))))
(DTest false "run at the time limit ends the child and keeps what it wrote" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo before; echo oops >&2; sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "before\n"))) (fa "err" (ELit (LString "oops\n"))))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp ">=" (EVar "took") (ELit (LFloat 0.2)))) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "run lets a child that finishes inside the limit end by itself" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 5000)))))))))
(DTest false "a time limit at the end of Int is a limit never reached" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 4611686018427387903)))))))))
(DTest false "a time limit of zero ends the child at the first look" (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 0))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (EFieldAccess (EVar "r") "outcome"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e"))))))
(DTest false "run ends a child that never reads while its input is pending" (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "sleep 30"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))))) (fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (EFieldAccess (EVar "r") "outcome"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e"))))))
(DTest false "an output limit stops a child that never stops writing and keeps its first bytes" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "yes"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 10)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "y\ny\ny\ny\ny\n"))) (fa "err" (ELit (LString ""))))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "an output limit holds for standard error as well" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "out\n"))) (fa "err" (ELit (LString "e\ne\n"))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo out; while :; do echo e >&2; done"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 4)))))))))
(DTest false "output that reaches the limit exactly lets the child end by itself" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 6)))))))))
(DTest false "an output limit of zero stops the child at its first byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo x; sleep 30"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "runStreaming hands on no more than the output limit" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (ELit (LString "y\ny\n")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "yes"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 4)))))))))
(DTypeSig false "ownStream" (TyFun (TyCon "Int") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ownStream" ((PVar "fd")) (EApp (EApp (EVar "resultOr") (ELit (LString "/dev/null"))) (EApp (EVar "readLink") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/self/fd/")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fd")))) (ELit (LString ""))))))
(DTypeSig false "leadsTo" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "RunOptions"))))
(DFunDef false "leadsTo" ((PVar "fd") (PVar "target")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (ELit (LString "[ \"$(readlink /proc/$$/fd/")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fd")))) (ELit (LString ")\" = \"$1\" ]")))) (DoExpr (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "target"))))))))
(DTest false "runAttached gives the child this program's own three streams" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 0))) (EApp (EVar "ownStream") (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 1))) (EApp (EVar "ownStream") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 2))) (EApp (EVar "ownStream") (ELit (LInt 2)))))))))
(DTest false "runAttached answers the child's exit code" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 3)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "exit 3"))))))
(DTest false "runAttached writes the input to the child when one is given" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "read line; [ \"$line\" = hi ]"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hi\n"))))))))))
(DTest false "runAttached stops the child at the time limit" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False"))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exec sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 100)))))))))
(DTest false "runAttached refuses an output limit, having no output to bound" (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "a process error names a host error it has no words for by its number" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not collect the exit status: host error 999"))) (EApp (EVar "display") (EApp (EVar "rawError") (ETuple (ELit (LInt 5)) (ELit (LInt 999)) (ELit (LString "waitid")))))))
(DTest false "a process error without a host error number names the step" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not close a process stream: close"))) (EApp (EVar "display") (EApp (EVar "rawError") (ETuple (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LString "close")))))))
(DTest false "a host error number becomes a portable kind and the host's code" (EBlock (DoLet false false (PVar "described") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "SpawnFailed" PWild (PVar "io")) () (ETuple (EFieldAccess (EVar "io") "kind") (EFieldAccess (EVar "io") "code") (EFieldAccess (EVar "io") "subject"))) (arm PWild () (ETuple (EVar "IoError.Other") (ELit (LString "")) (EVar "None")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "IoError.PermissionDenied") (ELit (LString "EACCES")) (EVar "None")) (ETuple (EVar "IoError.TooManyOpenFiles") (ELit (LString "EMFILE")) (EVar "None")) (ETuple (EVar "IoError.Other") (ELit (LString "EUNKNOWN")) (EVar "None")) (ETuple (EVar "IoError.Other") (ELit (LString "EUNKNOWN")) (EVar "None")))) (EListLit (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 13)) (ELit (LString "child setup"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 1)) (ELit (LInt 24)) (ELit (LString "pipe2"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 2)) (ELit (LInt 999)) (ELit (LString "clone3"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LString "child setup"))))))))))
(DTest false "launchPaths names the directory or the program and leaves other errors alone" (EBlock (DoLet false false (PVar "subjectOf") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "SpawnFailed" PWild (PVar "io")) () (EFieldAccess (EVar "io") "subject")) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/work"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "/work"))) (EApp (EVar "Some") (ELit (LString "/bin/prog"))) (EVar "None"))) (EListLit (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LString "child setup")))))) (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LString "child setup")))))) (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 2)) (ELit (LInt 11)) (ELit (LString "clone3")))))))))))
(DTypeSig false "gone" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("FileRead" "Clock") None (TyCon "Bool")))))
(DFunDef false "gone" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "gone" ((PVar "pid") (PVar "tries")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/")) (EApp (EVar "$core.display") (EVar "pid"))) (ELit (LString "/stat")))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PVar "stat")) () (EIf (EApp (EApp (EVar "contains") (ELit (LString ") Z "))) (EVar "stat")) (EVar "True") (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 20)))) (DoExpr (EApp (EApp (EVar "gone") (EVar "pid")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))
(DTypeSig false "survivor" (TyFun (TyCon "String") (TyFun (TyCon "ExitStatus") (TyEffect ((atom "Exec" "/bin/sh") "Clock" "FileRead") None (TyCon "Expectation")))))
(DFunDef false "survivor" ((PVar "script") (PVar "status")) (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "r")) () (EMatch (EApp (EVar "Int.parse") (EApp (EVar "trim") (EFieldAccess (EVar "r") "out"))) (arm (PCon "None") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no process number in ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EFieldAccess (EVar "r") "out")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "pid")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EVar "status"))) (EFieldAccess (EVar "r") "outcome")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "gone") (EVar "pid")) (ELit (LInt 100)))))))))))))
(DTest false "run at the time limit ends the whole process group" (EApp (EApp (EVar "survivor") (ELit (LString "sleep 30 & echo $!; wait"))) (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False"))))
(DTest false "run kills a group that ignores the request to stop" (EApp (EApp (EVar "survivor") (ELit (LString "trap '' TERM; sleep 30 & echo $!; wait"))) (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))
(DTest false "run ends what a finished child left running in its group" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "sleep 30 & echo hi"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "hi\n"))) (ELit (LString ""))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "run answers a program that does not exist with an error" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "/medaka-no-such-image"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "relative/path"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "run looks a program name up in PATH" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 3))) (ELit (LString "out\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "sh"))) (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo out; exit 3")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "a\n"))) (ELit (LString ""))))) (EBinOp "|>" (EApp (EApp (EVar "runBytes") (ELit (LString "echo"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "a"))))))) (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "out"))) (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "err"))))))))))
(DTest false "run gives a name the child's argument zero, as a shell does" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "sh\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "sh"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo $0")))))))))
(DTest false "run answers a name PATH has no program for with an error that names it" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "medaka-no-such-program"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound")) (EBinOp "==" (EFieldAccess (EVar "e") "subject") (EApp (EVar "Some") (ELit (LString "medaka-no-such-program")))))) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString ""))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))))))
(DTypeSig false "onlyHere" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "onlyHere" (PWild) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "d=/tmp/medaka-process-test-only-here; [ -x $d/medaka-only-here ] || { mkdir -p $d && printf '#!/bin/sh\\necho ran\\n' > $d/t.$$ && chmod +x $d/t.$$ && mv $d/t.$$ $d/medaka-only-here; }"))))))
(DTest false "run does not look a name up in the child's directory or environment" (EBlock (DoLet false false (PVar "dir") (ELit (LString "/tmp/medaka-process-test-only-here"))) (DoExpr (EMatch (EApp (EVar "onlyHere") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "workDirAt") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PCon "Ok" (PVar "here")) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "here")) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "ran\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/tmp/medaka-process-test-only-here/medaka-only-here"))) (EVar "opts"))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "medaka-only-here"))) (EVar "opts")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))))))))))))))
(DTest false "start and a relative path keep the absolute-path rule" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "start") (ELit (LString "sh"))) (EVar "spawnOptions")) (arm (PCon "Err" (PCon "StartRejected" (PCon "InvalidSpawn" PWild))) () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "./sh"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "bin/sh"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "rootDir"))))) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "run answers a missing working directory with an error that names it" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: entering its working directory failed: /medaka-no-such-dir: no such file or directory"))) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/medaka-no-such-dir"))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "ran"))))))
(DTypeSig false "asked" (TyFun (TyNamed "dir" (TyCon "String")) (TyEffect ((atom "FileRead" (name "dir"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError.Kind")) (TyCon "String")))))
(DFunDef false "asked" ((PVar "dir")) (EMatch (EApp (EVar "workDirAt") (EVar "dir")) (arm (PCon "Ok" (PVar "d")) () (EApp (EVar "Ok") (EApp (EVar "workDirPath") (EVar "d")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EFieldAccess (EVar "e") "kind")))))
(DTest false "workDirAt answers a directory that exists with its path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "/usr")))) (EApp (EVar "asked") (ELit (LString "/usr")))))
(DTest false "workDirAt refuses what is not an absolute directory" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a missing path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.NotFound"))) (EApp (EVar "asked") (ELit (LString "/medaka-no-such-dir"))))) (ETuple (ELit (LString "a file")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.NotADirectory"))) (EApp (EVar "asked") (ELit (LString "/bin/sh"))))) (ETuple (ELit (LString "a relative path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.InvalidInput"))) (EApp (EVar "asked") (ELit (LString "usr"))))))))
(DTypeSig false "inTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "inTree" ((PVar "sub") (PVar "body")) (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-workdir-"))) (ELam ((PVar "made")) (EMatch (EApp (EVar "canonicalizePath") (EVar "made")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "canonicalizePath: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "makeDirAll") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "makeDirAll: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EApp (EVar "replaceAll") (EVar "base")) (ELit (LString "BASE"))) (EApp (EVar "body") (EVar "base"))))))))) (arm (PCon "Ok" (PVar "said")) () (EVar "said")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "withTempDir: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString ""))))))
(DTypeSig false "launchedAfter" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError.IoError")) (TyCon "Unit")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "launchedAfter" ((PVar "change")) (EApp (EApp (EVar "inTree") (ELit (LString "a/b"))) (ELam ((PVar "base")) (EMatch (EApp (EVar "workDirAt") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/a/b")))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "workDirAt: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PVar "here")) () (EMatch (EApp (EVar "change") (EVar "base")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "change: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "here"))))) (arm (PCon "Ok" (PVar "done")) () (EApp (EVar "trim") (EFieldAccess (EVar "done") "out"))) (arm (PCon "Err" (PCon "SpawnFailed" (PVar "step") (PVar "e"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "step")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e")))))))))))
(DTest false "workDirAt answers a path through a link with the directory it leads to" (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/real"))) (EApp (EApp (EVar "inTree") (ELit (LString "real"))) (ELam ((PVar "base")) (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "real"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "workDirAt") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "workDirPath") (EVar "here"))))))))))
(DTest false "a launch enters the directory at its path and follows no link put there since" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "nothing changed")) (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/a/b"))) (EApp (EVar "launchedAfter") (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))) (ETuple (ELit (LString "the directory itself replaced by a link")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ELOOP"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "createSymlink") (ELit (LString "/usr"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))))))))))) (ETuple (ELit (LString "a directory above it replaced by a link")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ELOOP"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "createSymlink") (ELit (LString "moved"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))))))))))) (ETuple (ELit (LString "another directory moved to the path")) (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/a/b"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "makeDirAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))))))))))) (ETuple (ELit (LString "the directory gone")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ENOENT"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved")))))))))))
(DTest false "workDirAt refuses a path that resolves to one that is not valid UTF-8" (EBlock (DoLet false false (PVar "odd") (ELit (LString "\"$(printf 'x\\377')\""))) (DoLet false true (PVar "shellIn") (ELam ((PVar "base")) (ELam ((PVar "steps")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "sh") (EVar "steps")) ((fa "arguments" (EListLit (ELit (LString "-c")) (EBinOp "++" (EBinOp "++" (ELit (LString "cd \"$0\" && ")) (EApp (EVar "$core.display") (EVar "steps"))) (ELit (LString ""))) (EVar "base")))))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "done")) () (EIf (EBinOp "==" (EFieldAccess (EVar "done") "outcome") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "")) (EFieldAccess (EVar "done") "err"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "Err InvalidData, Ok \"BASE/x�\""))) (EApp (EApp (EVar "inTree") (ELit (LString "x�"))) (ELam ((PVar "base")) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "shellIn") (EVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mkdir -p ")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d && ln -s "))) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d via"))))) (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "asked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via"))))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "asked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/x�"))))))) (ELit (LString "")))) (DoLet false false (PVar "cleared") (EApp (EApp (EVar "shellIn") (EVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rm via && rmdir ")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d "))) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "made"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "cleared"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "openDescriptors" (PWild) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/fd"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "length") (EVar "names"))) (arm (PCon "Err" PWild) () (EUnOp "-" (ELit (LInt 1))))))
(DTest false "a launch leaves no descriptor of its working directory open" (EBlock (DoLet false false (PVar "before") (EApp (EVar "openDescriptors") (ELit LUnit))) (DoLet false false (PVar "entered") (EApp (EApp (EVar "map") (ELam (PWild) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/usr"))))))) (arm (PCon "Ok" (PVar "done")) () (EApp (EVar "trim") (EFieldAccess (EVar "done") "out"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "map") (ELam (PWild) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/medaka-no-such-dir"))))))) (arm (PCon "Err" (PCon "SpawnFailed" (PVar "step") (PVar "e"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "step")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString "")))) (arm PWild () (ELit (LString "ran")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "/usr")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (EVar "entered")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "Chdir ENOENT")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (EVar "refused")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "openDescriptors") (ELit LUnit))))))))
(DTest false "ownDir is the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "workDirPath") (EApp (EVar "ownDir") (ELit LUnit)))))))
(DTest false "a launch in ownDir starts the child in the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "\n")))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "ownDir") (ELit LUnit))))))))))
(DTest false "run replaces bytes that are not UTF-8 and runBytes keeps them" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 97))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "�a"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "printf '\\377a'"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (fa "out" (EVar "raw")) (fa "err" (EVar "empty")))))) (EApp (EApp (EVar "runBytes") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "printf '\\377a'"))))))))))
(DTest false "input bytes that are not UTF-8 reach the child as they are" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 97))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (fa "out" (EVar "raw")) (fa "err" (EVar "empty")))))) (EApp (EApp (EVar "runBytes") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EVar "raw"))))))))))
(DTypeSig false "shRuns" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyCon "Unit"))))))
(DFunDef false "shRuns" ((PVar "n0") (PVar "script") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (ELit LUnit)) (clause ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "only the descriptors left behind are looked at"))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "timeoutMs" (EVar "limit"))))))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "missingRuns" (TyFun (TyCon "Int") (TyEffect ((atom "Exec" "/medaka-no-such-image") "Clock") None (TyCon "Unit"))))
(DFunDef false "missingRuns" ((PLit (LInt 0))) (ELit LUnit))
(DFunDef false "missingRuns" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "only the descriptors left behind are looked at"))) (EApp (EApp (EVar "run") (ELit (LString "/medaka-no-such-image"))) (EVar "runOptions")))) (DoExpr (EApp (EVar "missingRuns") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig false "nextFd" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh")) None (TyCon "Int"))))
(DFunDef false "nextFd" ((PLit LUnit)) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "fd") (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 1))) (arm (PCon "Ok" (PVar "n")) () (EVar "n")) (arm (PCon "Err" PWild) () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EVar "fd"))))))))
(DTest false "run releases the child's descriptors on every path" (EBlock (DoLet false false (PVar "before") (EApp (EVar "nextFd") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 60))) (ELit (LString "echo done"))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 5))) (ELit (LString "sleep 30"))) (EApp (EVar "Some") (ELit (LInt 20))))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 20))) (ELit (LString "exit 0"))) (EVar "None"))) (DoExpr (EApp (EVar "missingRuns") (ELit (LInt 20)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp ">" (EVar "before") (ELit (LInt 2)))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "nextFd") (ELit LUnit))))))))
(DTypeSig false "envValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "envValue" (PWild (PList)) (EVar "None"))
(DFunDef false "envValue" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "envValue") (EVar "name")) (EVar "rest"))))
(DTest false "inheritOptions starts the child in the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "workDirPath") (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "workDir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "\n")))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "pwd -P")))))))))))))
(DTest false "inheritOptions gives the child the program's variables and one more" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "printenv MDK_INHERIT_TEST")))) (fa "environment" (EBinOp "::" (ETuple (ELit (LString "MDK_INHERIT_TEST")) (ELit (LString "v=w"))) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "environment")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "v=w\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts"))))))
(DTest false "inheritOptions keeps the other fields of runOptions" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "arguments")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "arguments")) (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "input")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "input")) (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "timeoutMs")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "timeoutMs")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "environment") (ELit LUnit))) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "environment")))))
(DTest false "environment lists PATH with the value getEnv gives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (EApp (EApp (EVar "envValue") (ELit (LString "PATH"))) (EApp (EVar "environment") (ELit LUnit)))))
(DTest false "environment has no entry with an empty name" (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "entry")) (EBinOp "/=" (EApp (EVar "fst") (EVar "entry")) (ELit (LString ""))))) (EApp (EVar "environment") (ELit LUnit)))))
(DTypeSig false "withVariable" (TyFun (TyCon "String") (TyEffect ("Clock" (atom "Exec" "/usr/bin/true")) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")))))
(DFunDef false "withVariable" ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "result")) (EFieldAccess (EVar "result") "outcome"))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/true"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit (ETuple (EVar "name") (ELit (LString "/no/such/x"))))))))))
(DTest false "a variable that loads code into the child is refused" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EMatch (EApp (EVar "withVariable") (EVar "name")) (arm (PCon "Err" (PCon "InvalidSpawn" (PVar "why"))) () (EApp (EApp (EVar "expectTextContainsAll") (EListLit (ELit (LString "loads code")))) (EVar "why"))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))) (EListLit (ELit (LString "LD_PRELOAD")) (ELit (LString "LD_LIBRARY_PATH")) (ELit (LString "LD_AUDIT")) (ELit (LString "DYLD_INSERT_LIBRARIES")) (ELit (LString "GCONV_PATH"))))))
(DTest false "a variable that only looks like one is passed on" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EVar "withVariable") (EVar "name"))))) (EListLit (ELit (LString "LD")) (ELit (LString "LDFLAGS")) (ELit (LString "XLD_PRELOAD")) (ELit (LString "ld_preload")) (ELit (LString "GCONV_PATHS"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseName ("io_error")))
(DUse false (UseAlias ("io_error") "IoError"))
(DUse false (UseGroup ("fs") ((mem "createSymlink" false) (mem "makeDirAll" false) (mem "rename" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "OutputStream" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ProcessSignal" true) (mem "SpawnOptions" true) (mem "ProcessError" true) (mem "ProcessOperation" true) (mem "StartError" true) (mem "LaunchProgress" true) (mem "launchPaths" false) (mem "rawError" false) (mem "ExitStatus" true) (mem "RunEnd" true) (mem "RunOptions" true) (mem "RunResult" true) (mem "start" false) (mem "pollExit" false) (mem "closeStdin" false) (mem "dispose" false) (mem "signal" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pid" false) (mem "tryRead" false) (mem "run" false) (mem "runBytes" false) (mem "runStreaming" false) (mem "runAttached" false) (mem "inheritOptions" false) (mem "runOptions" false) (mem "spawnOptions" false) (mem "WorkDir" true) (mem "rootDir" false) (mem "ownDir" false) (mem "workDirAt" false) (mem "workDirPath" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "repeat" false) (mem "replaceAll" false) (mem "trim" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectEqualLines" false) (mem "expectTextContainsAll" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "read line; exit 42")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "waitExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Expectation")))))
(DFunDef false "waitExit" (PWild (PLit (LInt 0))) (EApp (EVar "fail") (ELit (LString "pollExit remained pending after 1000000 attempts"))))
(DFunDef false "waitExit" ((PVar "p") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PCon "Exited" (PLit (LInt 42))))) () (EVar "pass")) (arm (PCon "Ok" (PCon "Some" (PCon "Exited" (PVar "code")))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "pollExit returned exit code ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", expected 42"))))) (arm (PCon "Ok" (PCon "Some" (PCon "Signalled" (PVar "sig") PWild))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "pollExit returned signal ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sig")))) (ELit (LString ", expected exit 42"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "waitExit") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "pollExit returned an error while waiting for exit 42"))))))
(DTest false "process aliases share close, exit and disposal state" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "options")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "alias") (EVar "p")) (DoExpr (EMatch (ETuple (EApp (EVar "pollExit") (EVar "p")) (EApp (EVar "dispose") (EVar "alias")) (EApp (EVar "closeStdin") (EVar "p")) (EApp (EVar "closeStdin") (EVar "alias"))) (arm (PTuple (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "StillRunning")) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "exited") (EApp (EApp (EVar "waitExit") (EVar "alias")) (ELit (LInt 1000000)))) (DoExpr (EMatch (EVar "exited") (arm (PCon "Fail" PWild PWild PWild) () (EVar "exited")) (arm PWild () (EMatch (ETuple (EApp (EVar "pollExit") (EVar "p")) (EApp (EVar "dispose") (EVar "alias")) (EApp (EVar "dispose") (EVar "p")) (EApp (EVar "pollExit") (EVar "alias"))) (arm (PTuple (PCon "Ok" (PCon "Some" (PCon "Exited" (PLit (LInt 42))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "terminal alias state")))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "live alias state"))))))))))
(DTest false "missing executable is a launch error" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/medaka-no-such-image"))) (EVar "options")) (arm (PCon "Err" (PCon "StartRejected" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e")))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "IoError.NotFound") (ELit (LString "ENOENT")) (EApp (EVar "Some") (ELit (LString "/medaka-no-such-image"))))) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "code") (EFieldAccess (EVar "e") "subject")))) (arm PWild () (EApp (EVar "fail") (ELit (LString "missing image did not report ExecImage"))))))
(DTypeSig false "missingInterpreterScript" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "missingInterpreterScript" ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "p=/tmp/medaka-process-test-missing-interpreter; [ -x $p ] || { printf '#!/medaka-no-such-interpreter\\n' > $p.$$ && chmod +x $p.$$ && mv $p.$$ $p; }"))))))
(DTest false "a script whose interpreter is missing says so" (EMatch (EApp (EVar "missingInterpreterScript") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EVar "start") (ELit (LString "/tmp/medaka-process-test-missing-interpreter"))) (EVar "options")) (arm (PCon "Err" (PCon "StartRejected" (PVar "e"))) () (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: running it failed: /tmp/medaka-process-test-missing-interpreter: the file exists; the interpreter its #! line names was not found"))) (EApp (EMethodRef "display") (EVar "e")))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a script with a missing interpreter started"))))))))
(DTest false "native process retains an owner until stdin closes and exit is reaped" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "options")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "p"))) (DoLet false false (PVar "get") (ELam (PWild) (EUnOp "!" (EVar "held")))) (DoLet false false (PVar "owners") (EListLit (EApp (EVar "get") (ELit LUnit)))) (DoLet false false PWild (EApp (EApp (EVar "arrayMake") (ELit (LInt 100000))) (ELit (LInt 123)))) (DoExpr (EMatch (EVar "owners") (arm (PList (PVar "owner")) () (EMatch (EApp (EVar "pollExit") (EVar "owner")) (arm (PCon "Ok" (PCon "None")) () (EMatch (EApp (EVar "closeStdin") (EApp (EVar "get") (ELit LUnit))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "exited") (EApp (EApp (EVar "waitExit") (EVar "owner")) (ELit (LInt 1000000)))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EVar "exited")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "dispose failed")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "close stdin failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "child was not live")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "owner container lost"))))))))))
(DTest false "a failed start prints as its constructors" (EMatch (EApp (EApp (EVar "start") (ELit (LString "/medaka-no-such-image"))) (EVar "options")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EVar "expectEqual") (ELit (LString "StartRejected (SpawnFailed ExecImage (IoError { kind = NotFound, code = \"ENOENT\", subject = Some \"/medaka-no-such-image\", message = \"no such file or directory\" }))"))) (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "missing image started"))))))
(DTest false "process results print as their constructors" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "StartCleanupPending StillRunning <ticket>"))) (EApp (EMethodRef "debug") (EApp (EApp (EVar "StartCleanupPending") (EVar "StillRunning")) (ELit LUnit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LaunchStarted <process>"))) (EApp (EMethodRef "debug") (EApp (EVar "LaunchStarted") (ELit LUnit)))) (EApp (EApp (EVar "expectEqual") (ELit (LString "LaunchFailed (InvalidIO \"bad\")"))) (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "LaunchFailed") (EApp (EVar "InvalidIO") (ELit (LString "bad")))) (TyApp (TyCon "LaunchProgress") (TyCon "Unit"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Some (Signalled 9 False)"))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Piped"))) (EApp (EMethodRef "debug") (EFieldAccess (EVar "options") "stdin"))) (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "==" (EApp (EVar "Exited") (ELit (LInt 0))) (EApp (EVar "Exited") (ELit (LInt 0)))) (EBinOp "/=" (EApp (EVar "Exited") (ELit (LInt 0))) (EApp (EApp (EVar "Signalled") (ELit (LInt 0))) (EVar "False"))))))))
(DTypeSig false "reap" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "reap" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "reap" ((PVar "p") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "reap") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTest false "signal on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EIf (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000))) (EMatch (ETuple (EApp (EVar "dispose") (EVar "p")) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Terminate")) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed")) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "signal after dispose was not ProcessClosed"))))) (EApp (EVar "fail") (ELit (LString "child did not exit")))))))))
(DTypeSig false "readableWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "readableWithin" ((PVar "ms") (PVar "fd")) (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EApp (EVar "arrayFromList") (EListLit (EVar "fd")))) (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 1))))) (EVar "ms")) (arm (PCon "Ok" (PVar "ready")) () (EMatch (EApp (EMethodRef "toList") (EVar "ready")) (arm (PList (PVar "bits")) () (EApp (EVar "Some") (EVar "bits"))) (arm PWild () (EVar "None")))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "exitFd is ready once the child has exited and gone once the exit is collected" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "read line")))) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "a running child has no exit descriptor")))) (arm (PCon "Ok" (PVar "fd")) () (EBlock (DoLet false false (PVar "running") (EApp (EApp (EVar "readableWithin") (ELit (LInt 0))) (EVar "fd"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EApp (EVar "readableWithin") (ELit (LInt 5000))) (EVar "fd"))) (DoLet false false (PVar "collected") (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoLet false false (PVar "gone") (EApp (EVar "exitFd") (EVar "p"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "running")) (EApp (EVar "expectTrue") (EApp (EVar "isOk") (EVar "closed"))) (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "/=" (EVar "exited") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "isSome") (EVar "exited")))) (EApp (EVar "expectTrue") (EVar "collected")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "ProcessClosed"))) (EVar "gone")))))))))))))
(DTest false "streamFd names the three pipes and no other descriptor of the child" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "asked") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "isOk") (EApp (EApp (EVar "streamFd") (EVar "p")) (EVar "n"))))) (EListLit (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (ELit (LInt 3)) (ELit (LInt 4))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "False") (EVar "False") (EVar "False"))) (EVar "asked")))))))))
(DTypeSig false "firstOutput" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstOutput" (PWild (PLit (LInt 0))) (EVar "None"))
(DFunDef false "firstOutput" ((PVar "p") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 64))) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EIf (EApp (EVar "B.isEmpty") (EVar "bytes")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "B.decodeUtf8Lossy") (EVar "bytes"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "firstOutput") (EVar "p")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (arm (PCon "Err" PWild) () (EVar "None"))))
(DTest false "pid is the number the child reports for itself" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo $$")))) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Piped"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "ours") (EApp (EVar "pid") (EVar "p"))) (DoLet false false (PVar "theirs") (EBinOp "|>" (EApp (EApp (EVar "firstOutput") (EVar "p")) (ELit (LInt 1000000))) (EApp (EDictApp "flatMap") (ELam ((PVar "text")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "text"))))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EVar "ours") (arm (PCon "Ok" (PVar "n")) () (EBinOp ">" (EVar "n") (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "True"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "==" (EVar "ours") (EApp (EVar "Ok") (EVar "n"))))) (EVar "theirs"))))))))))))
(DTest false "pid is an error once the exit is collected" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EApp (EVar "fail") (ELit (LString "process start failed")))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "before") (EApp (EVar "pid") (EVar "p"))) (DoLet false false (PVar "collected") (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoLet false false (PVar "after") (EApp (EVar "pid") (EVar "p"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "pid") (EVar "p"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isOk") (EVar "before"))) (EApp (EVar "expectTrue") (EVar "collected")) (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "after"))) (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "disposed"))))))))))))
(DTypeSig false "sh" (TyFun (TyCon "String") (TyCon "RunOptions")))
(DFunDef false "sh" ((PVar "script")) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (ELit (LString "/usr/bin:/bin"))))))))
(DTypeSig false "ended" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "RunResult") (TyCon "String"))))))
(DFunDef false "ended" ((PVar "code") (PVar "o") (PVar "e")) (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (EVar "code")))) (fa "out" (EVar "o")) (fa "err" (EVar "e")))))
(DTypeSig false "timed" (TyFun (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyVar "a"))) (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyTuple (TyVar "a") (TyCon "Float")))))
(DFunDef false "timed" ((PVar "go")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "answer") (EApp (EVar "go") (ELit LUnit))) (DoExpr (ETuple (EVar "answer") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0"))))))
(DTest false "run answers the status, output and error of a program" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "a b\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/echo"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "a")) (ELit (LString "b")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 3))) (ELit (LString "out\n"))) (ELit (LString "err\n"))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo out; echo err >&2; exit 3"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False")))) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "kill -9 $$"))))))))
(DTypeSig false "streamed" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")) (TyCon "String") (TyCon "String"))))))
(DFunDef false "streamed" ((PVar "program") (PVar "opts")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EVar "runStreaming") (EVar "program")) (EVar "opts")) (ELam ((PVar "stream") (PVar "bytes")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "stream") (EVar "bytes")) (EUnOp "!" (EVar "seen"))))))) (DoLet false false (PVar "pieces") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (DoExpr (ETuple (EVar "outcome") (EApp (EApp (EVar "textOf") (EVar "ChildStdout")) (EVar "pieces")) (EApp (EApp (EVar "textOf") (EVar "ChildStderr")) (EVar "pieces"))))))
(DTypeSig false "textOf" (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "OutputStream") (TyCon "B.Bytes"))) (TyCon "String"))))
(DFunDef false "textOf" ((PVar "stream") (PVar "pieces")) (EApp (EVar "B.decodeUtf8Lossy") (EApp (EVar "B.concat") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "piece")) (EBinOp "==" (EApp (EVar "fst") (EVar "piece")) (EVar "stream")))) (EVar "pieces"))))))
(DTest false "runStreaming hands on what each stream wrote and answers how the run ended" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 3))))) (ELit (LString "out\n")) (ELit (LString "err\n")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo out; echo err >&2; exit 3"))))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "hello")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hello"))))))))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "exit 0"))))))))
(DTypeSig false "alternating" (TyCon "RunOptions"))
(DFunDef false "alternating" () (EBlock (DoLet false false (PVar "opts") (EApp (EVar "sh") (ELit (LString "echo o1; echo e1 >&2; echo o2; echo e2 >&2; exit 2")))) (DoExpr (ERecordUpdate (EVar "opts") ((fa "mergeStderr" (EVar "True")))))))
(DTest false "a merged standard error arrives in standard output in the order written" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 2))) (ELit (LString "o1\ne1\no2\ne2\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "alternating"))) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 2))))) (ELit (LString "o1\ne1\no2\ne2\n")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EVar "alternating"))))))
(DTest false "only standard error can be sent to standard output" (EBlock (DoLet false true (PVar "refused") (ELam ((PVar "choice")) (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "choice")) (arm (PCon "Err" (PCon "StartRejected" (PCon "InvalidSpawn" PWild))) () (EVar "pass")) (arm PWild () (EApp (EVar "fail") (ELit (LString "a stream other than standard error was sent to standard output"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "refused") (ERecordUpdate (EVar "options") ((fa "stdout" (EVar "ToStdout"))))) (EApp (EVar "refused") (ERecordUpdate (EVar "options") ((fa "stdin" (EVar "ToStdout"))))))))))
(DTest false "runStreaming hands on a megabyte from each stream" (EBlock (DoLet false false (PVar "script") (ELit (LString "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"))) (DoLet false false (PTuple (PVar "outcome") (PVar "out") (PVar "err")) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (EVar "script")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EVar "outcome")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "a")))) (EVar "out")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "b")))) (EVar "err")))))))
(DTest false "runStreaming hands a piece on when it is written, not when the run ends" (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "first") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "outcome") (EApp (EApp (EApp (EVar "runStreaming") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "echo first; sleep 1; echo second")))) (ELam (PWild PWild) (EIf (EApp (EVar "isNone") (EUnOp "!" (EVar "first"))) (EApp (EApp (EVar "$setRef") (EVar "first")) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0")))) (ELit LUnit))))) (DoLet false false (PVar "took") (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t0"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EVar "outcome")) (EApp (EVar "expectTrue") (EBinOp ">=" (EVar "took") (ELit (LFloat 1.0)))) (EApp (EVar "expectTrue") (EBinOp "<" (EApp (EApp (EVar "optionOr") (EVar "took")) (EUnOp "!" (EVar "first"))) (EBinOp "-" (EVar "took") (ELit (LFloat 0.5))))))))))
(DTest false "runStreaming at the time limit ends the child after handing on what it wrote" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (ELit (LString "before\n")) (ELit (LString "oops\n")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo before; echo oops >&2; sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))
(DTest false "runStreaming answers a program that does not exist with an error and hands nothing on" (EBlock (DoLet false false (PTuple (PVar "outcome") (PVar "out") (PVar "err")) (EApp (EApp (EVar "streamed") (ELit (LString "/no/such/program"))) (EVar "runOptions"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "isErr") (EVar "outcome"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (ETuple (EVar "out") (EVar "err"))))))))
(DTest false "run gives the child the working directory and the environment" (EMatch (EApp (EVar "workDirAt") (ELit (LString "/usr"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "Ok" (PVar "usr")) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "sh") (ELit (LString "pwd; echo \"[$FOO]\""))) ((fa "workDir" (EVar "usr")) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (ELit (LString "/usr/bin:/bin"))) (ETuple (ELit (LString "FOO")) (ELit (LString "bar")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "/usr\n[bar]\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/env"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "FOO=1\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/env"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit (ETuple (ELit (LString "FOO")) (ELit (LString "1"))))))))))))))))
(DTest false "run sends the input and then closes standard input" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "hello"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hello"))))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString ""))))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "héllo→"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "héllo→"))))))))))))
(DTest false "run without input gives the child no input to read" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (EVar "runOptions"))))
(DTest false "run reads a megabyte from each stream while the child runs" (EBlock (DoLet false false (PVar "script") (ELit (LString "head -c 1048576 /dev/zero | tr '\\0' a; head -c 1048576 /dev/zero | tr '\\0' b >&2"))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (EVar "script"))) (arm (PCon "Ok" (PVar "r")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (EFieldAccess (EVar "r") "outcome")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "a")))) (EFieldAccess (EVar "r") "out")) (EApp (EApp (EVar "expectEqualLines") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "b")))) (EFieldAccess (EVar "r") "err"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e"))))))))
(DTest false "run writes a megabyte of input while the child writes it back" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text"))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (EFieldAccess (EVar "r") "outcome")) (EApp (EApp (EVar "expectEqualLines") (EVar "text")) (EFieldAccess (EVar "r") "out"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e"))))))))
(DTest false "run does not wait for input a child never reads" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "head -c 1 > /dev/null"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EVar "text")))))))))))))
(DTest false "run at the time limit ends the child and keeps what it wrote" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo before; echo oops >&2; sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "before\n"))) (fa "err" (ELit (LString "oops\n"))))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp ">=" (EVar "took") (ELit (LFloat 0.2)))) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "run lets a child that finishes inside the limit end by itself" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 5000)))))))))
(DTest false "a time limit at the end of Int is a limit never reached" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 4611686018427387903)))))))))
(DTest false "a time limit of zero ends the child at the first look" (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 0))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (EFieldAccess (EVar "r") "outcome"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e"))))))
(DTest false "run ends a child that never reads while its input is pending" (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "sleep 30"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x")))))) (fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200))))))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (EFieldAccess (EVar "r") "outcome"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e"))))))
(DTest false "an output limit stops a child that never stops writing and keeps its first bytes" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "yes"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 10)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "y\ny\ny\ny\ny\n"))) (fa "err" (ELit (LString ""))))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "an output limit holds for standard error as well" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString "out\n"))) (fa "err" (ELit (LString "e\ne\n"))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo out; while :; do echo e >&2; done"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 4)))))))))
(DTest false "output that reaches the limit exactly lets the child end by itself" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "quick\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo quick"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 6)))))))))
(DTest false "an output limit of zero stops the child at its first byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (fa "out" (ELit (LString ""))) (fa "err" (ELit (LString ""))))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "echo x; sleep 30"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 0)))))))))
(DTest false "runStreaming hands on no more than the output limit" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EVar "OutputLimited") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False")))) (ELit (LString "y\ny\n")) (ELit (LString "")))) (EApp (EApp (EVar "streamed") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "yes"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 4)))))))))
(DTypeSig false "ownStream" (TyFun (TyCon "Int") (TyEffect ("FileRead") None (TyCon "String"))))
(DFunDef false "ownStream" ((PVar "fd")) (EApp (EApp (EVar "resultOr") (ELit (LString "/dev/null"))) (EApp (EVar "readLink") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/self/fd/")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fd")))) (ELit (LString ""))))))
(DTypeSig false "leadsTo" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "RunOptions"))))
(DFunDef false "leadsTo" ((PVar "fd") (PVar "target")) (EBlock (DoLet false false (PVar "script") (EBinOp "++" (EBinOp "++" (ELit (LString "[ \"$(readlink /proc/$$/fd/")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "fd")))) (ELit (LString ")\" = \"$1\" ]")))) (DoExpr (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "target"))))))))
(DTest false "runAttached gives the child this program's own three streams" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 0))) (EApp (EVar "ownStream") (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 1))) (EApp (EVar "ownStream") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EApp (EVar "leadsTo") (ELit (LInt 2))) (EApp (EVar "ownStream") (ELit (LInt 2)))))))))
(DTest false "runAttached answers the child's exit code" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 3)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "exit 3"))))))
(DTest false "runAttached writes the input to the child when one is given" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "read line; [ \"$line\" = hi ]"))) ((fa "input" (EApp (EVar "Some") (EApp (EVar "B.encodeUtf8") (ELit (LString "hi\n"))))))))))
(DTest false "runAttached stops the child at the time limit" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "TimedOut") (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False"))))) (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exec sleep 30"))) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 100)))))))))
(DTest false "runAttached refuses an output limit, having no output to bound" (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "runAttached") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "outputLimit" (EApp (EVar "Some") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "a process error names a host error it has no words for by its number" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not collect the exit status: host error 999"))) (EApp (EMethodRef "display") (EApp (EVar "rawError") (ETuple (ELit (LInt 5)) (ELit (LInt 999)) (ELit (LString "waitid")))))))
(DTest false "a process error without a host error number names the step" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not close a process stream: close"))) (EApp (EMethodRef "display") (EApp (EVar "rawError") (ETuple (ELit (LInt 6)) (ELit (LInt 0)) (ELit (LString "close")))))))
(DTest false "a host error number becomes a portable kind and the host's code" (EBlock (DoLet false false (PVar "described") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "SpawnFailed" PWild (PVar "io")) () (ETuple (EFieldAccess (EVar "io") "kind") (EFieldAccess (EVar "io") "code") (EFieldAccess (EVar "io") "subject"))) (arm PWild () (ETuple (EVar "IoError.Other") (ELit (LString "")) (EVar "None")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (EVar "IoError.PermissionDenied") (ELit (LString "EACCES")) (EVar "None")) (ETuple (EVar "IoError.TooManyOpenFiles") (ELit (LString "EMFILE")) (EVar "None")) (ETuple (EVar "IoError.Other") (ELit (LString "EUNKNOWN")) (EVar "None")) (ETuple (EVar "IoError.Other") (ELit (LString "EUNKNOWN")) (EVar "None")))) (EListLit (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 13)) (ELit (LString "child setup"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 1)) (ELit (LInt 24)) (ELit (LString "pipe2"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 2)) (ELit (LInt 999)) (ELit (LString "clone3"))))) (EApp (EVar "described") (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LString "child setup"))))))))))
(DTest false "launchPaths names the directory or the program and leaves other errors alone" (EBlock (DoLet false false (PVar "subjectOf") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "SpawnFailed" PWild (PVar "io")) () (EFieldAccess (EVar "io") "subject")) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/work"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LString "/work"))) (EApp (EVar "Some") (ELit (LString "/bin/prog"))) (EVar "None"))) (EListLit (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LString "child setup")))))) (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LString "child setup")))))) (EApp (EVar "subjectOf") (EApp (EApp (EApp (EVar "launchPaths") (ELit (LString "/bin/prog"))) (EVar "opts")) (EApp (EVar "rawError") (ETuple (ELit (LInt 2)) (ELit (LInt 11)) (ELit (LString "clone3")))))))))))
(DTypeSig false "gone" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("FileRead" "Clock") None (TyCon "Bool")))))
(DFunDef false "gone" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "gone" ((PVar "pid") (PVar "tries")) (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "/proc/")) (EApp (EVar "$core.display") (EVar "pid"))) (ELit (LString "/stat")))) (arm (PCon "Err" PWild) () (EVar "True")) (arm (PCon "Ok" (PVar "stat")) () (EIf (EApp (EApp (EVar "contains") (ELit (LString ") Z "))) (EVar "stat")) (EVar "True") (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 20)))) (DoExpr (EApp (EApp (EVar "gone") (EVar "pid")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))
(DTypeSig false "survivor" (TyFun (TyCon "String") (TyFun (TyCon "ExitStatus") (TyEffect ((atom "Exec" "/bin/sh") "Clock" "FileRead") None (TyCon "Expectation")))))
(DFunDef false "survivor" ((PVar "script") (PVar "status")) (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "timeoutMs" (EApp (EVar "Some") (ELit (LInt 200)))))))))) (DoExpr (EMatch (EVar "answer") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "r")) () (EMatch (EApp (EVar "Int.parse") (EApp (EVar "trim") (EFieldAccess (EVar "r") "out"))) (arm (PCon "None") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no process number in ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EFieldAccess (EVar "r") "out")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "pid")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "TimedOut") (EVar "status"))) (EFieldAccess (EVar "r") "outcome")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "gone") (EVar "pid")) (ELit (LInt 100)))))))))))))
(DTest false "run at the time limit ends the whole process group" (EApp (EApp (EVar "survivor") (ELit (LString "sleep 30 & echo $!; wait"))) (EApp (EApp (EVar "Signalled") (ELit (LInt 15))) (EVar "False"))))
(DTest false "run kills a group that ignores the request to stop" (EApp (EApp (EVar "survivor") (ELit (LString "trap '' TERM; sleep 30 & echo $!; wait"))) (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))
(DTest false "run ends what a finished child left running in its group" (EBlock (DoLet false false (PTuple (PVar "answer") (PVar "took")) (EApp (EVar "timed") (ELam (PWild) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "sleep 30 & echo hi"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "hi\n"))) (ELit (LString ""))))) (EVar "answer")) (EApp (EVar "expectTrue") (EBinOp "<" (EVar "took") (ELit (LFloat 5.0)))))))))
(DTest false "run answers a program that does not exist with an error" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "/medaka-no-such-image"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "relative/path"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "run looks a program name up in PATH" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 3))) (ELit (LString "out\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "sh"))) (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo out; exit 3")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "a\n"))) (ELit (LString ""))))) (EBinOp "|>" (EApp (EApp (EVar "runBytes") (ELit (LString "echo"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "a"))))))) (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "out"))) (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "err"))))))))))
(DTest false "run gives a name the child's argument zero, as a shell does" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "sh\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "sh"))) (ERecordUpdate (EVar "runOptions") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "echo $0")))))))))
(DTest false "run answers a name PATH has no program for with an error that names it" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "medaka-no-such-program"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound")) (EBinOp "==" (EFieldAccess (EVar "e") "subject") (EApp (EVar "Some") (ELit (LString "medaka-no-such-program")))))) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString ""))) (EVar "runOptions")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))))))
(DTypeSig false "onlyHere" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "onlyHere" (PWild) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "d=/tmp/medaka-process-test-only-here; [ -x $d/medaka-only-here ] || { mkdir -p $d && printf '#!/bin/sh\\necho ran\\n' > $d/t.$$ && chmod +x $d/t.$$ && mv $d/t.$$ $d/medaka-only-here; }"))))))
(DTest false "run does not look a name up in the child's directory or environment" (EBlock (DoLet false false (PVar "dir") (ELit (LString "/tmp/medaka-process-test-only-here"))) (DoExpr (EMatch (EApp (EVar "onlyHere") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "workDirAt") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "Ok" (PVar "here")) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "here")) (fa "environment" (EListLit (ETuple (ELit (LString "PATH")) (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "ran\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/tmp/medaka-process-test-only-here/medaka-only-here"))) (EVar "opts"))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "medaka-only-here"))) (EVar "opts")) (arm (PCon "Err" (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) () (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "IoError.NotFound"))) (arm PWild () (EVar "False")))))))))))))))
(DTest false "start and a relative path keep the absolute-path rule" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "start") (ELit (LString "sh"))) (EVar "spawnOptions")) (arm (PCon "Err" (PCon "StartRejected" (PCon "InvalidSpawn" PWild))) () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "./sh"))) (EVar "runOptions")) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))) (EApp (EVar "expectTrue") (EMatch (EApp (EApp (EVar "run") (ELit (LString "bin/sh"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "rootDir"))))) (arm (PCon "Err" (PCon "InvalidSpawn" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "run answers a missing working directory with an error that names it" (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: entering its working directory failed: /medaka-no-such-dir: no such file or directory"))) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (ELit (LString "exit 0"))) ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/medaka-no-such-dir"))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "ran"))))))
(DTypeSig false "asked" (TyFun (TyNamed "dir" (TyCon "String")) (TyEffect ((atom "FileRead" (name "dir"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError.Kind")) (TyCon "String")))))
(DFunDef false "asked" ((PVar "dir")) (EMatch (EApp (EVar "workDirAt") (EVar "dir")) (arm (PCon "Ok" (PVar "d")) () (EApp (EVar "Ok") (EApp (EVar "workDirPath") (EVar "d")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EFieldAccess (EVar "e") "kind")))))
(DTest false "workDirAt answers a directory that exists with its path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "/usr")))) (EApp (EVar "asked") (ELit (LString "/usr")))))
(DTest false "workDirAt refuses what is not an absolute directory" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "a missing path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.NotFound"))) (EApp (EVar "asked") (ELit (LString "/medaka-no-such-dir"))))) (ETuple (ELit (LString "a file")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.NotADirectory"))) (EApp (EVar "asked") (ELit (LString "/bin/sh"))))) (ETuple (ELit (LString "a relative path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "IoError.InvalidInput"))) (EApp (EVar "asked") (ELit (LString "usr"))))))))
(DTypeSig false "inTree" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "inTree" ((PVar "sub") (PVar "body")) (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-workdir-"))) (ELam ((PVar "made")) (EMatch (EApp (EVar "canonicalizePath") (EVar "made")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "canonicalizePath: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "makeDirAll") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "makeDirAll: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EApp (EVar "replaceAll") (EVar "base")) (ELit (LString "BASE"))) (EApp (EVar "body") (EVar "base"))))))))) (arm (PCon "Ok" (PVar "said")) () (EVar "said")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "withTempDir: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString ""))))))
(DTypeSig false "launchedAfter" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError.IoError")) (TyCon "Unit")))) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "launchedAfter" ((PVar "change")) (EApp (EApp (EVar "inTree") (ELit (LString "a/b"))) (ELam ((PVar "base")) (EMatch (EApp (EVar "workDirAt") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/a/b")))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "workDirAt: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PVar "here")) () (EMatch (EApp (EVar "change") (EVar "base")) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "change: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EVar "here"))))) (arm (PCon "Ok" (PVar "done")) () (EApp (EVar "trim") (EFieldAccess (EVar "done") "out"))) (arm (PCon "Err" (PCon "SpawnFailed" (PVar "step") (PVar "e"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "step")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e")))))))))))
(DTest false "workDirAt answers a path through a link with the directory it leads to" (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/real"))) (EApp (EApp (EVar "inTree") (ELit (LString "real"))) (ELam ((PVar "base")) (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "real"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via")))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "workDirAt") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via")))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "workDirPath") (EVar "here"))))))))))
(DTest false "a launch enters the directory at its path and follows no link put there since" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "nothing changed")) (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/a/b"))) (EApp (EVar "launchedAfter") (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))) (ETuple (ELit (LString "the directory itself replaced by a link")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ELOOP"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "createSymlink") (ELit (LString "/usr"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))))))))))) (ETuple (ELit (LString "a directory above it replaced by a link")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ELOOP"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "createSymlink") (ELit (LString "moved"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))))))))))) (ETuple (ELit (LString "another directory moved to the path")) (EApp (EApp (EVar "expectEqual") (ELit (LString "BASE/a/b"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "makeDirAll") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a/b")))))))))))) (ETuple (ELit (LString "the directory gone")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Chdir ENOENT"))) (EApp (EVar "launchedAfter") (ELam ((PVar "at")) (EApp (EApp (EVar "rename") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/a")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/moved")))))))))))
(DTest false "workDirAt refuses a path that resolves to one that is not valid UTF-8" (EBlock (DoLet false false (PVar "odd") (ELit (LString "\"$(printf 'x\\377')\""))) (DoLet false true (PVar "shellIn") (ELam ((PVar "base")) (ELam ((PVar "steps")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "sh") (EVar "steps")) ((fa "arguments" (EListLit (ELit (LString "-c")) (EBinOp "++" (EBinOp "++" (ELit (LString "cd \"$0\" && ")) (EApp (EVar "$core.display") (EVar "steps"))) (ELit (LString ""))) (EVar "base")))))) (DoExpr (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Ok" (PVar "done")) () (EIf (EBinOp "==" (EFieldAccess (EVar "done") "outcome") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (ELit (LString "")) (EFieldAccess (EVar "done") "err"))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "Err InvalidData, Ok \"BASE/x�\""))) (EApp (EApp (EVar "inTree") (ELit (LString "x�"))) (ELam ((PVar "base")) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "shellIn") (EVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mkdir -p ")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d && ln -s "))) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d via"))))) (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "asked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/via"))))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "asked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/x�"))))))) (ELit (LString "")))) (DoLet false false (PVar "cleared") (EApp (EApp (EVar "shellIn") (EVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rm via && rmdir ")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString "/d "))) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "made"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "cleared"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))))))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "openDescriptors" (PWild) (EMatch (EApp (EVar "listDir") (ELit (LString "/proc/self/fd"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EMethodRef "length") (EVar "names"))) (arm (PCon "Err" PWild) () (EUnOp "-" (ELit (LInt 1))))))
(DTest false "a launch leaves no descriptor of its working directory open" (EBlock (DoLet false false (PVar "before") (EApp (EVar "openDescriptors") (ELit LUnit))) (DoLet false false (PVar "entered") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/usr"))))))) (arm (PCon "Ok" (PVar "done")) () (EApp (EVar "trim") (EFieldAccess (EVar "done") "out"))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "refused") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EMatch (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "WorkDir") (ELit (LString "/medaka-no-such-dir"))))))) (arm (PCon "Err" (PCon "SpawnFailed" (PVar "step") (PVar "e"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "step")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "code"))) (ELit (LString "")))) (arm PWild () (ELit (LString "ran")))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "/usr")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (EVar "entered")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "Chdir ENOENT")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (EVar "refused")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "openDescriptors") (ELit LUnit))))))))
(DTest false "ownDir is the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "workDirPath") (EApp (EVar "ownDir") (ELit LUnit)))))))
(DTest false "a launch in ownDir starts the child in the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "\n")))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/pwd"))) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "ownDir") (ELit LUnit))))))))))
(DTest false "run replaces bytes that are not UTF-8 and runBytes keeps them" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 97))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "�a"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "printf '\\377a'"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (fa "out" (EVar "raw")) (fa "err" (EMethodRef "empty")))))) (EApp (EApp (EVar "runBytes") (ELit (LString "/bin/sh"))) (EApp (EVar "sh") (ELit (LString "printf '\\377a'"))))))))))
(DTest false "input bytes that are not UTF-8 reach the child as they are" (EBlock (DoLet false false (PVar "raw") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 255)) (ELit (LInt 0)) (ELit (LInt 97))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "RunResult" ((fa "outcome" (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0))))) (fa "out" (EVar "raw")) (fa "err" (EMethodRef "empty")))))) (EApp (EApp (EVar "runBytes") (ELit (LString "/bin/cat"))) (ERecordUpdate (EVar "runOptions") ((fa "input" (EApp (EVar "Some") (EVar "raw"))))))))))
(DTypeSig false "shRuns" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ((atom "Exec" "/bin/sh") "Clock") None (TyCon "Unit"))))))
(DFunDef false "shRuns" ((PVar "n0") (PVar "script") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (ELit LUnit)) (clause ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "only the descriptors left behind are looked at"))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "sh") (EVar "script")) ((fa "timeoutMs" (EVar "limit"))))))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "missingRuns" (TyFun (TyCon "Int") (TyEffect ((atom "Exec" "/medaka-no-such-image") "Clock") None (TyCon "Unit"))))
(DFunDef false "missingRuns" ((PLit (LInt 0))) (ELit LUnit))
(DFunDef false "missingRuns" ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "only the descriptors left behind are looked at"))) (EApp (EApp (EVar "run") (ELit (LString "/medaka-no-such-image"))) (EVar "runOptions")))) (DoExpr (EApp (EVar "missingRuns") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig false "nextFd" (TyFun (TyCon "Unit") (TyEffect ((atom "Exec" "/bin/sh")) None (TyCon "Int"))))
(DFunDef false "nextFd" ((PLit LUnit)) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 0")))) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped")) (fa "group" (EVar "OwnGroup"))))) (DoExpr (EMatch (EApp (EApp (EVar "start") (ELit (LString "/bin/sh"))) (EVar "opts")) (arm (PCon "Err" PWild) () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (arm (PCon "Ok" (PVar "p")) () (EBlock (DoLet false false (PVar "fd") (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 1))) (arm (PCon "Ok" (PVar "n")) () (EVar "n")) (arm (PCon "Err" PWild) () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoLet false false PWild (EApp (EApp (EVar "reap") (EVar "p")) (ELit (LInt 1000000)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child has exited"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EVar "fd"))))))))
(DTest false "run releases the child's descriptors on every path" (EBlock (DoLet false false (PVar "before") (EApp (EVar "nextFd") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 60))) (ELit (LString "echo done"))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 5))) (ELit (LString "sleep 30"))) (EApp (EVar "Some") (ELit (LInt 20))))) (DoExpr (EApp (EApp (EApp (EVar "shRuns") (ELit (LInt 20))) (ELit (LString "exit 0"))) (EVar "None"))) (DoExpr (EApp (EVar "missingRuns") (ELit (LInt 20)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp ">" (EVar "before") (ELit (LInt 2)))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "nextFd") (ELit LUnit))))))))
(DTypeSig false "envValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "envValue" (PWild (PList)) (EVar "None"))
(DFunDef false "envValue" ((PVar "name") (PCons (PTuple (PVar "n") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "v")) (EApp (EApp (EVar "envValue") (EVar "name")) (EVar "rest"))))
(DTest false "inheritOptions starts the child in the directory the program is in" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "workDirPath") (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "workDir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "\n")))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "pwd -P")))))))))))))
(DTest false "inheritOptions gives the child the program's variables and one more" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EApp (EVar "inheritOptions") (ELit LUnit)) ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "printenv MDK_INHERIT_TEST")))) (fa "environment" (EBinOp "::" (ETuple (ELit (LString "MDK_INHERIT_TEST")) (ELit (LString "v=w"))) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "environment")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ended") (ELit (LInt 0))) (ELit (LString "v=w\n"))) (ELit (LString ""))))) (EApp (EApp (EVar "run") (ELit (LString "/bin/sh"))) (EVar "opts"))))))
(DTest false "inheritOptions keeps the other fields of runOptions" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "arguments")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "arguments")) (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "input")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "input")) (EApp (EApp (EVar "expectEqual") (EFieldAccess (EVar "runOptions") "timeoutMs")) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "timeoutMs")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "environment") (ELit LUnit))) (EFieldAccess (EApp (EVar "inheritOptions") (ELit LUnit)) "environment")))))
(DTest false "environment lists PATH with the value getEnv gives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (EApp (EApp (EVar "envValue") (ELit (LString "PATH"))) (EApp (EVar "environment") (ELit LUnit)))))
(DTest false "environment has no entry with an empty name" (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "entry")) (EBinOp "/=" (EApp (EVar "fst") (EVar "entry")) (ELit (LString ""))))) (EApp (EVar "environment") (ELit LUnit)))))
(DTypeSig false "withVariable" (TyFun (TyCon "String") (TyEffect ("Clock" (atom "Exec" "/usr/bin/true")) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")))))
(DFunDef false "withVariable" ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "result")) (EFieldAccess (EVar "result") "outcome"))) (EApp (EApp (EVar "run") (ELit (LString "/usr/bin/true"))) (ERecordUpdate (EVar "runOptions") ((fa "environment" (EListLit (ETuple (EVar "name") (ELit (LString "/no/such/x"))))))))))
(DTest false "a variable that loads code into the child is refused" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EMatch (EApp (EVar "withVariable") (EVar "name")) (arm (PCon "Err" (PCon "InvalidSpawn" (PVar "why"))) () (EApp (EApp (EVar "expectTextContainsAll") (EListLit (ELit (LString "loads code")))) (EVar "why"))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))) (EListLit (ELit (LString "LD_PRELOAD")) (ELit (LString "LD_LIBRARY_PATH")) (ELit (LString "LD_AUDIT")) (ELit (LString "DYLD_INSERT_LIBRARIES")) (ELit (LString "GCONV_PATH"))))))
(DTest false "a variable that only looks like one is passed on" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ended") (EApp (EVar "Exited") (ELit (LInt 0)))))) (EApp (EVar "withVariable") (EVar "name"))))) (EListLit (ELit (LString "LD")) (ELit (LString "LDFLAGS")) (ELit (LString "XLD_PRELOAD")) (ELit (LString "ld_preload")) (ELit (LString "GCONV_PATHS"))))))
