# META
source_lines=213
stages=DESUGAR,MARK
# SOURCE
{- | The program's own standard input and output as a byte channel, for
   the async scheduler.

   Use it for a program that speaks a byte protocol with whatever started
   it, such as a server driven over its standard streams. `open` takes the
   two streams, `read` and `write` move bytes, `writeAll` writes a whole
   message, and `release` gives the streams back.

   No operation here has a time limit of its own. Put `async.timeout` or
   `async.until` around one to bound it. A `read` that the task of the
   limit runs itself, and that is cut, has consumed nothing, and a `write`
   has written nothing. The limit also comes first when it is found
   together with the bytes. An operation written directly under one limit
   tries once before the limit can cut it, also when the limit was reached
   before it began; under two limits, one around the other, there is no
   such try once the outer one is reached. A read that has answered has
   consumed its bytes, also when an `async.race` or a limit that cuts a
   scope then drops the answer.

   While the channel is open, the protocol has standard output to itself.
   Anything else the program prints, with `println` for example, goes to
   standard error instead, which is why `open` lists `Stderr` among its
   effects, and the ordinary input functions such as
   `readLine` read end of input.

   A request to terminate also looks like end of input. While the channel is
   open, SIGTERM, SIGINT or SIGHUP does not end the program at once, which is
   why `open` lists `Signal`. Every
   read from then on reports end of input, whatever input is left, so the
   program can stop what it started and return. It then ends as killed by
   that signal, not with an exit code. More such signals are ignored for three seconds;
   one after that ends it at once, and SIGKILL always does. A signal that was
   ignored when the channel was opened stays ignored. A program that is not
   reading does not notice the request, not even one that waits in
   `write`.

   This works only in a program built with `medaka build`. -}

import async.{
  Async, Wait, liftIO, attempt, awaitAny, checkpoint, waitRead, waitWrite, yield
}
import async.deadline.{Deadline}
import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}
import bytes as B
import runtime.{StdioToken}
import time.duration.{millis}

{- | An open channel over the program's standard input and output, from
   `open`. A program holds at most one at a time. -}
export data Stdio = Stdio StdioToken Int Int

{- | Why a channel operation failed.

   - `StdioUnsupported`: the streams cannot carry a channel. `open` answers
     this when the program has already read standard input another way, or
     when standard error is the same file as standard input or output.
   - `StdioBusy`: a channel is already open.
   - `StdioClosed`: the channel has been released.
   - `StdioInvalid`: an argument was out of range.
   - `StdioFailed`: the host reported an error, carried as its number and
     message. -}
public export data StdioError =
  | StdioUnsupported String
  | StdioBusy
  | StdioClosed
  | StdioInvalid String
  | StdioFailed Int String

decodeError : (Int, Int, String) -> StdioError
decodeError (kind, errno, message) = match kind
  1 => StdioBusy
  2 => StdioClosed
  3 => StdioInvalid message
  5 => StdioUnsupported message
  _ => StdioFailed errno message

-- Parks until one of `extra` is ready or a tick has passed: a request to
-- terminate makes no descriptor ready, and a parked read has to see it.
park : List (Wait <Clock | e>) -> Async <Clock | e> Unit
park extra = deferThen (Deadline.after (millis 10)) (tick =>
  awaitAny (Deadline.wait tick :: extra))

{- | Opens the channel, taking over the program's standard input and
   output until `release`.

   `Err StdioBusy` when a channel is already open. `Err` with
   `StdioUnsupported` when the program has already read standard input
   another way, or when standard error is the same file as standard input
   or output. Nothing has changed in either case.

   Output printed before the call is not part of the protocol, and may
   arrive on standard output or on standard error. Call `flushStdout` first
   when the other side has to receive it. -}
export
open : Unit -> <Signal, Stderr, Stdin, Stdout> Result StdioError Stdio
open _ = match stdioOpenRaw ()
  Ok token => match (stdioFdRaw token 0, stdioFdRaw token 1)
    (Ok inFd, Ok outFd) => Ok (Stdio token inFd outFd)
    (Err e, _) | (_, Err e) =>
      bestEffort
        "the fd-query error is the one reported"
        (stdioReleaseRaw token)
      Err (decodeError e)
  Err e => Err (decodeError e)

{- | Closes the channel and gives the program its standard input and
   output back. `open` can then be called again.

   On `Err (StdioFailed _ _)` the channel is still open, and `release` can
   be called again. -}
export
release : Stdio -> <Stdin, Stdout> Result StdioError Unit
release (Stdio token _ _) = match stdioReleaseRaw token
  Ok _ => Ok ()
  Err e => Err (decodeError e)

{- | Reads one chunk of at most `limit` bytes, parking until some arrive.

   The result is whatever one read delivers, not a whole message: call it
   again for more. No bytes at all means end of input. `limit` must be from
   1 to 4096. A read that is cut has consumed nothing. -}
export
read : Stdio -> Int -> Async <Clock, Stdin | e> (Result StdioError Bytes)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
read (stdio@(Stdio token inFd _)) limit =
  deferThen
    (attempt (_ => match stdioTryReadRaw token limit
      Ok (Some block) => deferPure (Ok (adoptByteBlockUnsafe block))
      Ok None => deferThen (park [waitRead inFd]) (_ => read stdio limit)
      Err err => deferPure (Err (decodeError err))))
    identity

{- | Writes as much of `bytes` as standard output takes at once, at most
   4096 bytes, parking until it takes some.

   The result is the number of bytes written, which may be fewer than
   given; `writeAll` is the form that writes everything. A write that is
   cut has written nothing. -}
export
write : Stdio -> Bytes -> Async <Clock, Stdout | e> (Result StdioError Int)
write stdio bytes = writeSome 0 stdio bytes

-- `write` of the bytes from `offset` on.
writeSome : Int ->
  Stdio ->
  Bytes ->
  Async <Clock, Stdout | e> (Result StdioError Int)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeSome offset (stdio@(Stdio token _ outFd)) bytes =
  deferThen
    (attempt (_ =>
      if offset >= B.length bytes then
        deferPure (Ok 0)
      else match (stdioTryWriteRaw
        token
        (lendByteBlockUnsafe bytes)
        offset
        (min 4096 (B.length bytes - offset)))
        Ok (Some n) => deferPure (Ok n)
        Ok None =>
          deferThen (park [waitWrite outFd]) (_ => writeSome offset stdio bytes)
        Err err => deferPure (Err (decodeError err))))
    identity

{- | Writes all of `bytes`, parking whenever standard output is full.

   A failed write reports how many bytes had gone out, in the second half
   of its `Err`. A write that has put every byte out answers `Ok`, also
   when the task was cancelled while the last of them went.

   A write that is cut part of the way has put some of the bytes out, and
   nothing says how many: the other side holds part of a message. A caller
   that has to know writes with `write` in a loop of its own and counts. -}
export
writeAll : Stdio ->
  Bytes ->
  Async <Clock, Stdout | e> (Result (StdioError, Int) Unit)
writeAll stdio bytes = checkpoint (writeFrom 0 stdio bytes)

-- `rest`, the rest of a write, after a turn for the other tasks.  While
-- there is more to write the turn is a `yield`, where a cancelled task ends.
-- After the last chunk the turn tests nothing: the whole message has gone
-- out, and a task ended there would have its caller told that the write did
-- not happen.
turnWhen : Bool -> Async e a -> Async e a
turnWhen True rest = deferThen yield (_ => rest)
turnWhen False rest = deferThen (liftIO (_ => ())) (_ => rest)

-- `writeAll` with the first `offset` bytes already written.
writeFrom : Int ->
  Stdio ->
  Bytes ->
  Async <Clock, Stdout | e> (Result (StdioError, Int) Unit)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeFrom offset stdio bytes =
  if offset >= B.length bytes then
    deferPure (Ok ())
  else
    deferThen (writeSome offset stdio bytes) (wrote => match wrote
      Ok n =>
        turnWhen
          (offset + n < B.length bytes)
          (writeFrom (offset + n) stdio bytes)
      Err err => deferPure (Err (err, offset)))
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "extra")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EVar "tick")) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "read" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PAs "stdio" (PCon "Stdio" (PVar "token") (PVar "inFd") PWild)) (PVar "limit")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EApp (EVar "read") (EVar "stdio")) (EVar "limit"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig true "write" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Int"))))))
(DFunDef false "write" ((PVar "stdio") (PVar "bytes")) (EApp (EApp (EApp (EVar "writeSome") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes")))
(DTypeSig false "writeSome" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Int")))))))
(DFunDef false "writeSome" ((PVar "offset") (PAs "stdio" (PCon "Stdio" (PVar "token") PWild (PVar "outFd"))) (PVar "bytes")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))) (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EVar "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "n")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "stdio")) (EVar "bytes"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err")))))))))) (EVar "identity")))
(DTypeSig true "writeAll" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "writeAll" ((PVar "stdio") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes"))))
(DTypeSig false "turnWhen" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "turnWhen" ((PCon "True") (PVar "rest")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EVar "rest"))))
(DFunDef false "turnWhen" ((PCon "False") (PVar "rest")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (ELit LUnit)))) (ELam (PWild) (EVar "rest"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "stdio") (PVar "bytes")) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "stdio")) (EVar "bytes"))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Ok" (PVar "n")) () (EApp (EApp (EVar "turnWhen") (EBinOp "<" (EBinOp "+" (EVar "offset") (EVar "n")) (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "stdio")) (EVar "bytes")))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset"))))))))))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "extra")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EVar "tick")) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "read" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PAs "stdio" (PCon "Stdio" (PVar "token") (PVar "inFd") PWild)) (PVar "limit")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EApp (EVar "read") (EVar "stdio")) (EVar "limit"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig true "write" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Int"))))))
(DFunDef false "write" ((PVar "stdio") (PVar "bytes")) (EApp (EApp (EApp (EVar "writeSome") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes")))
(DTypeSig false "writeSome" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Int")))))))
(DFunDef false "writeSome" ((PVar "offset") (PAs "stdio" (PCon "Stdio" (PVar "token") PWild (PVar "outFd"))) (PVar "bytes")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))) (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EMethodRef "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "n")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "stdio")) (EVar "bytes"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err")))))))))) (EVar "identity")))
(DTypeSig true "writeAll" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "writeAll" ((PVar "stdio") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes"))))
(DTypeSig false "turnWhen" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "turnWhen" ((PCon "True") (PVar "rest")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EVar "rest"))))
(DFunDef false "turnWhen" ((PCon "False") (PVar "rest")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (ELit LUnit)))) (ELam (PWild) (EVar "rest"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "stdio") (PVar "bytes")) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "stdio")) (EVar "bytes"))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Ok" (PVar "n")) () (EApp (EApp (EVar "turnWhen") (EBinOp "<" (EBinOp "+" (EVar "offset") (EVar "n")) (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "stdio")) (EVar "bytes")))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset"))))))))))
