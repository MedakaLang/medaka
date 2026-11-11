# META
source_lines=131
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async, Wait, liftIO, awaitAny, deadlineAfter, expiredNow, waitRead, waitWrite,
  yield
}
import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}
import bytes as B
import runtime.{StdioToken}
import time.{millis}
import process_async.{
  Deadline, CancelToken, ReadResult(..), WriteResult(..), cancelled, cancelWait,
  deadlineWait
}

{- | A lease on the process's own stdin and stdout as a byte channel. The
descriptors are fetched once at `open`, because the fd query performs both
`Stdin` and `Stdout` and a reader or writer row carries only one. -}
export data Stdio = Stdio StdioToken Int Int

{- | Why a channel operation failed. `StdioUnsupported` means the process or
endpoint cannot host a channel: `open` refuses it when legacy input already
read stdin, or when stderr is the same file as stdout or stdin. -}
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

stop : Deadline e -> CancelToken -> <e> Option Bool
stop deadline token = match cancelled token
  True => Some True
  False => if expiredNow (deadlineWait deadline) then Some False else None

park : Deadline <Clock | e> ->
  CancelToken ->
  List (Wait <Clock | e>) ->
  Async <Clock | e> Unit
park deadline token extra = deferThen (deadlineAfter (millis 10)) (tick =>
  awaitAny ([deadlineWait deadline, cancelWait token, tick] ++ extra))

{- | Takes the process's stdin and stdout as a channel. A second open before
`release` is `StdioBusy`. Legacy stdin must not have been read, and stdout and
stderr must be different files; otherwise the result is `StdioUnsupported` and
nothing has changed. Bytes written to stdout before `open` are not part of the
protocol and may reach stdout or stderr, depending on buffer state and
endpoint; flush first if they must reach the client. -}
export
open : Unit -> <Stdin, Stdout> Result StdioError Stdio
open _ = match stdioOpenRaw ()
  Ok token => match (stdioFdRaw token 0, stdioFdRaw token 1)
    (Ok inFd, Ok outFd) => Ok (Stdio token inFd outFd)
    (Err e, _) | (_, Err e) =>
      bestEffort
        "the fd-query error is the one reported"
        (stdioReleaseRaw token)
      Err (decodeError e)
  Err e => Err (decodeError e)

{- | Ends the lease so the channel can be opened again. -}
export
release : Stdio -> <Stdin, Stdout> Result StdioError Unit
release (Stdio token _ _) = match stdioReleaseRaw token
  Ok _ => Ok ()
  Err e => Err (decodeError e)

{- | Reads one chunk of at most `limit` bytes, stopping on cancellation or
deadline. Cancellation wins over expiry, which wins over I/O. -}
export
readUntil : Stdio ->
  Int ->
  Deadline <Clock, Stdin | e> ->
  CancelToken ->
  Async <Clock, Stdin | e> (Result StdioError ReadResult)
readUntil (Stdio token inFd _) limit deadline cancelToken = go ()
  where
    go _ =
      deferThen
        (liftIO (_ => match stop deadline cancelToken
          Some True => deferPure (Ok ReadCancelled)
          Some False => deferPure (Ok ReadTimedOut)
          None => match stdioTryReadRaw token limit
            Ok (Some block) =>
              let bytes = adoptByteBlockUnsafe block
              deferPure
                (Ok (if B.length bytes == 0 then EndOfStream else Read bytes))
            Ok None =>
              deferThen (park deadline cancelToken [waitRead inFd]) (_ => go ())
            Err err => deferPure (Err (decodeError err))))
        identity

{- | Writes all of `bytes` in chunks, stopping on cancellation or deadline.
The count of bytes already committed is never replayed; it is carried in every
result and error. A `WriteCancelled n` or `WriteTimedOut n` with `n` equal to
the length of `bytes` means every byte was committed, so compare the count to
the length. -}
export
writeUntil : Stdio ->
  Bytes ->
  Deadline <Clock, Stdout | e> ->
  CancelToken ->
  Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)
writeUntil (Stdio token _ outFd) bytes deadline cancelToken = go 0
  where
    go offset =
      deferThen
        (liftIO (_ => match stop deadline cancelToken
          Some True => deferPure (Ok (WriteCancelled offset))
          Some False => deferPure (Ok (WriteTimedOut offset))
          None =>
            if offset == B.length bytes then
              deferPure (Ok (Written offset))
            else match (stdioTryWriteRaw
              token
              (lendByteBlockUnsafe bytes)
              offset
              (min 4096 (B.length bytes - offset)))
              Ok (Some n) => deferThen yield (_ => go (offset + n))
              Ok None => deferThen (park deadline cancelToken [
                waitWrite outFd,
              ]) (_ =>
                go offset)
              Err err => deferPure (Err (decodeError err, offset))))
        identity
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "awaitAny" false) (mem "deadlineAfter" false) (mem "expiredNow" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time") ((mem "millis" false))))
(DUse false (UseGroup ("process_async") ((mem "Deadline" false) (mem "CancelToken" false) (mem "ReadResult" true) (mem "WriteResult" true) (mem "cancelled" false) (mem "cancelWait" false) (mem "deadlineWait" false))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "stop" (TyFun (TyApp (TyCon "Deadline") (TyVar "e")) (TyFun (TyCon "CancelToken") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "cancelled") (EVar "token")) (arm (PCon "True") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "False") () (EIf (EApp (EVar "expiredNow") (EApp (EVar "deadlineWait") (EVar "deadline"))) (EApp (EVar "Some") (EVar "False")) (EVar "None")))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock") (Some "e"))) (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EVar "deferThen") (EApp (EVar "deadlineAfter") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "++" (EListLit (EApp (EVar "deadlineWait") (EVar "deadline")) (EApp (EVar "cancelWait") (EVar "token")) (EVar "tick")) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "readUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" "Stdin") (Some "e"))) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "ReadResult"))))))))
(DFunDef false "readUntil" ((PCon "Stdio" (PVar "token") (PVar "inFd") PWild) (PVar "limit") (PVar "deadline") (PVar "cancelToken")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))) (DoExpr (EApp (EVar "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EVar "go") (ELit LUnit))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))))) (EVar "identity"))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "writeUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" "Stdout") (Some "e"))) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PCon "Stdio" (PVar "token") PWild (PVar "outFd")) (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (ELetGroup ((lgb "go" (clause ((PVar "offset")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EVar "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "offset") (EVar "n")))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EVar "go") (EVar "offset"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EApp (EVar "decodeError") (EVar "err")) (EVar "offset")))))))))))) (EVar "identity"))))) (EApp (EVar "go") (ELit (LInt 0)))))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "awaitAny" false) (mem "deadlineAfter" false) (mem "expiredNow" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "yield" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("runtime") ((mem "StdioToken" false))))
(DUse false (UseGroup ("time") ((mem "millis" false))))
(DUse false (UseGroup ("process_async") ((mem "Deadline" false) (mem "CancelToken" false) (mem "ReadResult" true) (mem "WriteResult" true) (mem "cancelled" false) (mem "cancelWait" false) (mem "deadlineWait" false))))
(DData Abstract "Stdio" () ((variant "Stdio" (ConPos (TyCon "StdioToken") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "StdioError" () ((variant "StdioUnsupported" (ConPos (TyCon "String"))) (variant "StdioBusy" (ConPos)) (variant "StdioClosed" (ConPos)) (variant "StdioInvalid" (ConPos (TyCon "String"))) (variant "StdioFailed" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "decodeError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "StdioError")))
(DFunDef false "decodeError" ((PTuple (PVar "kind") (PVar "errno") (PVar "message"))) (EMatch (EVar "kind") (arm (PLit (LInt 1)) () (EVar "StdioBusy")) (arm (PLit (LInt 2)) () (EVar "StdioClosed")) (arm (PLit (LInt 3)) () (EApp (EVar "StdioInvalid") (EVar "message"))) (arm (PLit (LInt 5)) () (EApp (EVar "StdioUnsupported") (EVar "message"))) (arm PWild () (EApp (EApp (EVar "StdioFailed") (EVar "errno")) (EVar "message")))))
(DTypeSig false "stop" (TyFun (TyApp (TyCon "Deadline") (TyVar "e")) (TyFun (TyCon "CancelToken") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EMatch (EApp (EVar "cancelled") (EVar "token")) (arm (PCon "True") () (EApp (EVar "Some") (EVar "True"))) (arm (PCon "False") () (EIf (EApp (EVar "expiredNow") (EApp (EVar "deadlineWait") (EVar "deadline"))) (EApp (EVar "Some") (EVar "False")) (EVar "None")))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock") (Some "e"))) (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "deadlineAfter") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "++" (EListLit (EApp (EVar "deadlineWait") (EVar "deadline")) (EApp (EVar "cancelWait") (EVar "token")) (EVar "tick")) (EVar "extra"))))))
(DTypeSig true "open" (TyFun (TyCon "Unit") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Stdio")))))
(DFunDef false "open" (PWild) (EMatch (EApp (EVar "stdioOpenRaw") (ELit LUnit)) (arm (PCon "Ok" (PVar "token")) () (EMatch (ETuple (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 0))) (EApp (EApp (EVar "stdioFdRaw") (EVar "token")) (ELit (LInt 1)))) (arm (PTuple (PCon "Ok" (PVar "inFd")) (PCon "Ok" (PVar "outFd"))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Stdio") (EVar "token")) (EVar "inFd")) (EVar "outFd")))) (arm (POr (PTuple (PCon "Err" (PVar "e")) PWild) (PTuple PWild (PCon "Err" (PVar "e")))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the fd-query error is the one reported"))) (EApp (EVar "stdioReleaseRaw") (EVar "token")))) (DoExpr (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e")))))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "release" (TyFun (TyCon "Stdio") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "Unit")))))
(DFunDef false "release" ((PCon "Stdio" (PVar "token") PWild PWild)) (EMatch (EApp (EVar "stdioReleaseRaw") (EVar "token")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "e"))))))
(DTypeSig true "readUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" "Stdin") (Some "e"))) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdin") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "StdioError")) (TyCon "ReadResult"))))))))
(DFunDef false "readUntil" ((PCon "Stdio" (PVar "token") (PVar "inFd") PWild) (PVar "limit") (PVar "deadline") (PVar "cancelToken")) (ELetGroup ((lgb "go" (clause (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "stdioTryReadRaw") (EVar "token")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "block"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "adoptByteBlockUnsafe") (EVar "block"))) (DoExpr (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitRead") (EVar "inFd"))))) (ELam (PWild) (EApp (EVar "go") (ELit LUnit))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "decodeError") (EVar "err"))))))))))) (EVar "identity"))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "writeUntil" (TyFun (TyCon "Stdio") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" "Stdout") (Some "e"))) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" "Stdout") (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "StdioError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PCon "Stdio" (PVar "token") PWild (PVar "outFd")) (PVar "bytes") (PVar "deadline") (PVar "cancelToken")) (ELetGroup ((lgb "go" (clause ((PVar "offset")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "cancelToken")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EApp (EApp (EVar "stdioTryWriteRaw") (EVar "token")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EApp (EApp (EMethodRef "min") (ELit (LInt 4096))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "offset") (EVar "n")))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "cancelToken")) (EListLit (EApp (EVar "waitWrite") (EVar "outFd"))))) (ELam (PWild) (EApp (EVar "go") (EVar "offset"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EApp (EVar "decodeError") (EVar "err")) (EVar "offset")))))))))))) (EVar "identity"))))) (EApp (EVar "go") (ELit (LInt 0)))))
