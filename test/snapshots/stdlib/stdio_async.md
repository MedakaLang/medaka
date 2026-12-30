# META
source_lines=215
stages=DESUGAR,MARK
# SOURCE
{- | The program's own standard input and output as a byte channel, for
   the async scheduler.

   Use it for a program that speaks a byte protocol with whatever started
   it, such as a server driven over its standard streams. `open` takes the
   two streams, `readUntil` and `writeUntil` move bytes with a `Deadline`
   of the `async.deadline` module and a `CancelToken` of the
   `async.cancel_token` module, and `release` gives the streams back.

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
   `writeUntil`.

   This works only in a program built with `medaka build`. -}

import async.{
  Async, Wait, liftIO, attempt, awaitAny, checkpoint, waitRead, waitWrite, yield
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}
import bytes as B
import runtime.{StdioToken}
import time.duration.{millis}
import process_async.{ReadResult(..), WriteResult(..)}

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

stop : Deadline -> CancelToken -> <Clock | e> Option Bool
stop deadline token = match CancelToken.isCancelledNow token
  True => Some True
  False => if Deadline.expiredNow deadline then Some False else None

park : Deadline ->
  CancelToken ->
  List (Wait <Clock | e>) ->
  Async <Clock | e> Unit
park deadline token extra = deferThen (Deadline.after (millis 10)) (tick =>
  awaitAny
    ([Deadline.wait deadline, CancelToken.wait token, Deadline.wait tick]
      ++ extra))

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
   again for more. `limit` must be from 1 to 4096. When the token is
   cancelled, the deadline has passed and bytes are ready all at once,
   cancellation is reported first, then the deadline. -}
export
readUntil : Stdio ->
  Int ->
  Deadline ->
  CancelToken ->
  Async <Clock, Stdin | e> (Result StdioError ReadResult)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
readUntil (stdio@(Stdio token inFd _)) limit deadline cancelToken =
  deferThen
    (attempt (_ => match stop deadline cancelToken
      Some True => deferPure (Ok ReadCancelled)
      Some False => deferPure (Ok ReadTimedOut)
      None => match stdioTryReadRaw token limit
        Ok (Some block) =>
          let bytes = adoptByteBlockUnsafe block
          deferPure
            (Ok (if B.length bytes == 0 then EndOfStream else Read bytes))
        Ok None => deferThen (park deadline cancelToken [waitRead inFd]) (_ =>
          readUntil stdio limit deadline cancelToken)
        Err err => deferPure (Err (decodeError err))))
    identity

{- | Writes all of `bytes`, parking whenever standard output is full.

   Every result carries the number of bytes written so far, and so does a
   failure, in the second half of its `Err`. To resume after a write that
   stopped early, write the rest of `bytes`, from that count on. A write
   that has put every byte out answers that it finished, whatever has become
   of its deadline and its token by then. -}
export
writeUntil : Stdio ->
  Bytes ->
  Deadline ->
  CancelToken ->
  Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)
writeUntil stdio bytes deadline cancelToken =
  checkpoint (writeFrom 0 stdio bytes deadline cancelToken)

-- `rest`, the rest of a write, after a turn for the other tasks.  While
-- there is more to write the turn is a `yield`, where a cancelled task ends.
-- After the last chunk the turn tests nothing: the whole message has gone
-- out, and a task ended there would have its caller told that the write did
-- not happen.
turnWhen : Bool -> Async e a -> Async e a
turnWhen True rest = deferThen yield (_ => rest)
turnWhen False rest = deferThen (liftIO (_ => ())) (_ => rest)

-- A look of a write: an `attempt` while there is more to write, so that a
-- cancelled task writes no further chunk, and a plain call once the whole
-- message has gone out, which only answers.  It answers without asking the
-- deadline or the token, which a finalizer of the task's own cancellation may
-- have cancelled in the turns before it.
lookWhen : Bool -> (Unit -> <e> a) -> Async e a
lookWhen more act = if more then attempt act else liftIO act

-- `writeUntil` with the first `offset` bytes already written.
writeFrom : Int ->
  Stdio ->
  Bytes ->
  Deadline ->
  CancelToken ->
  Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeFrom offset (stdio@(Stdio token _ outFd)) bytes deadline cancelToken =
  deferThen
    (lookWhen (offset < B.length bytes) (_ =>
      if offset == B.length bytes then
        deferPure (Ok (Written offset))
      else match stop deadline cancelToken
        Some True => deferPure (Ok (WriteCancelled offset))
        Some False => deferPure (Ok (WriteTimedOut offset))
        None =>
          match (stdioTryWriteRaw
            token
            (lendByteBlockUnsafe bytes)
            offset
            (min 4096 (B.length bytes - offset)))
            Ok (Some n) =>
              turnWhen
                (offset + n < B.length bytes)
                (writeFrom (offset + n) stdio bytes deadline cancelToken)
            Ok None => deferThen (park deadline cancelToken [
              waitWrite outFd,
            ]) (_ =>
              writeFrom offset stdio bytes deadline cancelToken)
            Err err => deferPure (Err (decodeError err, offset))))
    identity
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("process_async") ((mem "ReadResult" true) (mem "WriteResult" true))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "stop" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (arm (PCon "True") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "False") () (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "False")) (EVar "None")))))
(DTypeSig false "park" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "++" (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")) (EApp (EVar "Deadline.wait") (EVar "tick"))) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "readUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "ReadResult"))))))))
(DFunDef false "readUntil" ((PAs "stdio" (PCon "Stdio" (PVar "token") (PVar "inFd") PWild)) (PVar "limit") (PVar "deadline") (PVar "cancelToken")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))) (DoExpr (EApp (EVar "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "stdio")) (EVar "limit")) (EVar "deadline")) (EVar "cancelToken"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))))) (EVar "identity")))
(DTypeSig true "writeUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PVar "stdio") (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken"))))
(DTypeSig false "turnWhen" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "turnWhen" ((PCon "True") (PVar "rest")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EVar "rest"))))
(DFunDef false "turnWhen" ((PCon "False") (PVar "rest")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (ELit LUnit)))) (ELam (PWild) (EVar "rest"))))
(DTypeSig false "lookWhen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "lookWhen" ((PVar "more") (PVar "act")) (EIf (EVar "more") (EApp (EVar "attempt") (EVar "act")) (EApp (EVar "liftIO") (EVar "act"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult")))))))))
(DFunDef false "writeFrom" ((PVar "offset") (PAs "stdio" (PCon "Stdio" (PVar "token") PWild (PVar "outFd"))) (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "lookWhen") (EBinOp "<" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EVar "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EVar "turnWhen") (EBinOp "<" (EBinOp "+" (EVar "offset") (EVar "n")) (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EApp (EVar "decodeError") (EVar "err")) (EVar "offset")))))))))))) (EVar "identity")))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseGroup ("process_async") ((mem "ReadResult" true) (mem "WriteResult" true))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "stop" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (arm (PCon "True") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "False") () (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "False")) (EVar "None")))))
(DTypeSig false "park" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "++" (EListLit (EApp (EVar "Deadline.wait") (EVar "deadline")) (EApp (EVar "CancelToken.wait") (EVar "token")) (EApp (EVar "Deadline.wait") (EVar "tick"))) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "readUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "ReadResult"))))))))
(DFunDef false "readUntil" ((PAs "stdio" (PCon "Stdio" (PVar "token") (PVar "inFd") PWild)) (PVar "limit") (PVar "deadline") (PVar "cancelToken")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))) (DoExpr (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "stdio")) (EVar "limit")) (EVar "deadline")) (EVar "cancelToken"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))))) (EVar "identity")))
(DTypeSig true "writeUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PVar "stdio") (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken"))))
(DTypeSig false "turnWhen" (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "turnWhen" ((PCon "True") (PVar "rest")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EVar "rest"))))
(DFunDef false "turnWhen" ((PCon "False") (PVar "rest")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (ELit LUnit)))) (ELam (PWild) (EVar "rest"))))
(DTypeSig false "lookWhen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "lookWhen" ((PVar "more") (PVar "act")) (EIf (EVar "more") (EApp (EVar "attempt") (EVar "act")) (EApp (EVar "liftIO") (EVar "act"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult")))))))))
(DFunDef false "writeFrom" ((PVar "offset") (PAs "stdio" (PCon "Stdio" (PVar "token") PWild (PVar "outFd"))) (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "lookWhen") (EBinOp "<" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EMethodRef "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EVar "turnWhen") (EBinOp "<" (EBinOp "+" (EVar "offset") (EVar "n")) (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "stdio")) (EVar "bytes")) (EVar "deadline")) (EVar "cancelToken"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EApp (EVar "decodeError") (EVar "err")) (EVar "offset")))))))))))) (EVar "identity")))
