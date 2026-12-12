# META
source_lines=177
stages=DESUGAR,MARK
# SOURCE
{- | Tests for `net_async`'s dial of a name that resolves to more than one
   address, on the loopback.

   Each row dials `localhost` with `connectWithin` and opens its listener
   on one of the addresses `localhost` resolves to. A host where `localhost`
   resolves to fewer than two addresses, or where a listener cannot be
   opened on the address a row needs, skips the row and prints why.

   Runs natively: the interpreter binds no socket extern. -}

import async.{Async, runAsync}
import net as N
import net.{Connection}
import net_async as A
import test.{Expectation, expectAll, expectEach, expectEqual, pass}
import time.{Duration, millis, seconds}

-- # Helpers

-- How long a dial that should reach its listener may take.
dialWait : Duration
dialWait = seconds 5

-- A row that cannot run on this host says why and passes.
skipped : String -> <Stdout> Expectation
skipped why =
  println "skipped: \{why}"
  pass

-- Why `localhost` cannot take a dial past its first address here, if it
-- cannot: it must resolve to two different addresses.
singleAddress : Unit -> <Net "localhost"> Option String
singleAddress () = match N.resolve "localhost"
  Err why => Some "localhost does not resolve here: \{why}"
  Ok (first :: second :: _) =>
    if first == second then
      Some "localhost resolves to one address twice"
    else
      None
  Ok _ => Some "localhost resolves to one address here"

-- What a dial of `localhost` at `port` within `wait` gives, with the
-- connection closed when it was made.
dialLocalhost : Duration -> Int -> <Clock, Net "localhost"> Result String Unit
dialLocalhost wait port =
  map
    (conn =>
      bestEffort "a test connection is gone with its process" (N.close conn))
    (runAsync (A.connectWithin wait "localhost" port))

-- What a dial of `localhost` gives when the one listener at its port is open
-- on `address` and never accepts. `Err` when no listener can be opened there.
dialWithListenerOn : String -> <Clock, Net> Result String (Result String Unit)
dialWithListenerOn address = match N.listen address 0
  Err why => Err "no listener can be opened on \{address}: \{why}"
  Ok lis =>
    let dialed = map (port => dialLocalhost dialWait port) (N.listenPort lis)
    bestEffort
      "the listener of a test is gone with its process"
      (N.closeListener lis)
    dialed

reachedThrough : String -> <Clock, Net, Stdout> Expectation
reachedThrough address = match singleAddress ()
  Some why => skipped why
  None => match dialWithListenerOn address
    Err why => skipped why
    Ok dialed => expectEqual (Ok ()) dialed

-- The descriptors this process holds.
openDescriptors : Unit -> <FileRead "/proc/self/fd"> Result String Int
openDescriptors () = map length (listDir "/proc/self/fd")

-- What `work` gave, and the descriptors the process held before and after
-- it. `Err` when the descriptors cannot be listed.
withDescriptorsCounted : (Unit -> <e> a) ->
  <FileRead "/proc/self/fd" | e> Result String (a, Int, Int)
withDescriptorsCounted work = match openDescriptors ()
  Err why => Err "the descriptors of this process cannot be listed: \{why}"
  Ok before =>
    let got = work ()
    map (after => (got, before, after)) (openDescriptors ())

-- A port nothing listens on: a listener's on `127.0.0.1`, opened and closed.
closedPort : Unit -> <Net "127.0.0.1"> Result String Int
closedPort () = match N.listen "127.0.0.1" 0
  Err why => Err "no listener can be opened on 127.0.0.1: \{why}"
  Ok lis =>
    let port = N.listenPort lis
    bestEffort
      "a closed listener is gone with its process"
      (N.closeListener lis)
    port

-- Dials `address` at `port` until a dial gives up, and gives back every
-- connection made. Nothing accepts there, so the listener's accept queue is
-- then full and drops the next dial unanswered. At most `limit` dials are
-- made.
fillQueue : (address : String) ->
  Int ->
  Int ->
  Async <Clock, Net address | e> (List (Connection address))
fillQueue address port limit = go limit []
  where
    go left held =
      if left <= 0 then
        deferPure held
      else defer
        dialed <- A.connectWithin (millis 200) address port
        match dialed
          Ok conn => go (left - 1) (conn :: held)
          Err _ => deferPure held

-- Far more dials than the accept queue of a listener holds (the runtime
-- listens with a backlog of 128), so the queue is full before they run out.
dialsToFill : Int
dialsToFill = 4096

-- A dial of `localhost` within a short wait while the listener on `address`
-- has a full accept queue, so that address never answers, and nothing
-- listens on the other: the dial is still in flight when the wait ends.
abandonedWithQueueFullOn : String ->
  <Clock, Net, FileRead "/proc/self/fd", Stdout> Expectation
abandonedWithQueueFullOn address = match N.listen address 0
  Err why => skipped "no listener can be opened on \{address}: \{why}"
  Ok lis => match N.listenPort lis
    Err why => skipped "the listener on \{address} has no port: \{why}"
    Ok port =>
      let held = runAsync (fillQueue address port dialsToFill)
      let counted =
        withDescriptorsCounted (_ => dialLocalhost (millis 300) port)
      each
        (c =>
          bestEffort "a test connection is gone with its process" (N.close c))
        held
      bestEffort
        "the listener of a test is gone with its process"
        (N.closeListener lis)
      match counted
        Err why => skipped why
        Ok (dialed, before, after) => expectAll [
          expectEqual (Err "EAGAIN: timed out") dialed,
          expectEqual before after,
        ]

-- # Rows

-- Of the two rows that follow, the one whose listener is on the address
-- `localhost` gives second is reached only by a dial that moves on from a
-- refused first address.
test "a name is reached when its only listener is on 127.0.0.1" =
  reachedThrough "127.0.0.1"

test "a name is reached when its only listener is on ::1" = reachedThrough "::1"

test "a dial no address of a name answers fails with the refusal and closes its socket" =
  match singleAddress ()
    Some why => skipped why
    None => match closedPort ()
      Err why => skipped why
      Ok port => match withDescriptorsCounted (_ => dialLocalhost dialWait port)
        Err why => skipped why
        Ok (dialed, before, after) => expectAll [
          expectEqual (Err "ECONNREFUSED: Connection refused") dialed,
          expectEqual before after,
        ]

-- Whichever address `localhost` gives first, one of the two parts gives up
-- while the first address is still in flight, with the second untried, and
-- the other after moving on to the second.
test "a dial the deadline gives up on mid-walk closes its socket" =
  match singleAddress ()
    Some why => skipped why
    None => expectEach [
      ("never answered on 127.0.0.1", abandonedWithQueueFullOn "127.0.0.1"),
      ("never answered on ::1", abandonedWithQueueFullOn "::1"),
    ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "runAsync" false))))
(DUse false (UseAlias ("net") "N"))
(DUse false (UseGroup ("net") ((mem "Connection" false))))
(DUse false (UseAlias ("net_async") "A"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "pass" false))))
(DUse false (UseGroup ("time") ((mem "Duration" false) (mem "millis" false) (mem "seconds" false))))
(DTypeSig false "dialWait" (TyCon "Duration"))
(DFunDef false "dialWait" () (EApp (EVar "seconds") (ELit (LInt 5))))
(DTypeSig false "skipped" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Expectation"))))
(DFunDef false "skipped" ((PVar "why")) (EBlock (DoExpr (EApp (EVar "println") (EBinOp "++" (EBinOp "++" (ELit (LString "skipped: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass"))))
(DTypeSig false "singleAddress" (TyFun (TyCon "Unit") (TyEffect ((atom "Net" "localhost")) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "singleAddress" ((PLit LUnit)) (EMatch (EApp (EVar "N.resolve") (ELit (LString "localhost"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "localhost does not resolve here: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCons (PVar "first") (PCons (PVar "second") PWild))) () (EIf (EBinOp "==" (EVar "first") (EVar "second")) (EApp (EVar "Some") (ELit (LString "localhost resolves to one address twice"))) (EVar "None"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ELit (LString "localhost resolves to one address here"))))))
(DTypeSig false "dialLocalhost" (TyFun (TyCon "Duration") (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Net" "localhost")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "dialLocalhost" ((PVar "wait") (PVar "port")) (EApp (EApp (EVar "map") (ELam ((PVar "conn")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a test connection is gone with its process"))) (EApp (EVar "N.close") (EVar "conn"))))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "A.connectWithin") (EVar "wait")) (ELit (LString "localhost"))) (EVar "port")))))
(DTypeSig false "dialWithListenerOn" (TyFun (TyCon "String") (TyEffect ("Clock" "Net") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "dialWithListenerOn" ((PVar "address")) (EMatch (EApp (EApp (EVar "N.listen") (EVar "address")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EBlock (DoLet false false (PVar "dialed") (EApp (EApp (EVar "map") (ELam ((PVar "port")) (EApp (EApp (EVar "dialLocalhost") (EVar "dialWait")) (EVar "port")))) (EApp (EVar "N.listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener of a test is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EVar "dialed"))))))
(DTypeSig false "reachedThrough" (TyFun (TyCon "String") (TyEffect ("Clock" "Net" "Stdout") None (TyCon "Expectation"))))
(DFunDef false "reachedThrough" ((PVar "address")) (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "dialWithListenerOn") (EVar "address")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PVar "dialed")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "dialed")))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ((atom "FileRead" "/proc/self/fd")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "openDescriptors" ((PLit LUnit)) (EApp (EApp (EVar "map") (EVar "length")) (EApp (EVar "listDir") (ELit (LString "/proc/self/fd")))))
(DTypeSig false "withDescriptorsCounted" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ((atom "FileRead" "/proc/self/fd")) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyVar "a") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "withDescriptorsCounted" ((PVar "work")) (EMatch (EApp (EVar "openDescriptors") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the descriptors of this process cannot be listed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "before")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "after")) (ETuple (EVar "got") (EVar "before") (EVar "after")))) (EApp (EVar "openDescriptors") (ELit LUnit))))))))
(DTypeSig false "closedPort" (TyFun (TyCon "Unit") (TyEffect ((atom "Net" "127.0.0.1")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "closedPort" ((PLit LUnit)) (EMatch (EApp (EApp (EVar "N.listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on 127.0.0.1: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EBlock (DoLet false false (PVar "port") (EApp (EVar "N.listenPort") (EVar "lis"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a closed listener is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EVar "port"))))))
(DTypeSig false "fillQueue" (TyFun (TyNamed "address" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "address"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Connection") (TyVar "address"))))))))
(DFunDef false "fillQueue" ((PVar "address") (PVar "port") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "held")) (EIf (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EApp (EVar "deferPure") (EVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.connectWithin") (EApp (EVar "millis") (ELit (LInt 200)))) (EVar "address")) (EVar "port"))) (ELam ((PVar "dialed")) (EMatch (EVar "dialed") (arm (PCon "Ok" (PVar "conn")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "conn") (EVar "held")))) (arm (PCon "Err" PWild) () (EApp (EVar "deferPure") (EVar "held")))))))))) (EApp (EApp (EVar "go") (EVar "limit")) (EListLit))))
(DTypeSig false "dialsToFill" (TyCon "Int"))
(DFunDef false "dialsToFill" () (ELit (LInt 4096)))
(DTypeSig false "abandonedWithQueueFullOn" (TyFun (TyCon "String") (TyEffect ("Clock" "Net" (atom "FileRead" "/proc/self/fd") "Stdout") None (TyCon "Expectation"))))
(DFunDef false "abandonedWithQueueFullOn" ((PVar "address")) (EMatch (EApp (EApp (EVar "N.listen") (EVar "address")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EMatch (EApp (EVar "N.listenPort") (EVar "lis")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the listener on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString " has no port: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "port")) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "fillQueue") (EVar "address")) (EVar "port")) (EVar "dialsToFill")))) (DoLet false false (PVar "counted") (EApp (EVar "withDescriptorsCounted") (ELam (PWild) (EApp (EApp (EVar "dialLocalhost") (EApp (EVar "millis") (ELit (LInt 300)))) (EVar "port"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a test connection is gone with its process"))) (EApp (EVar "N.close") (EVar "c"))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener of a test is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EMatch (EVar "counted") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "dialed") (PVar "before") (PVar "after"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EAGAIN: timed out")))) (EVar "dialed")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))))))))))))
(DTest false "a name is reached when its only listener is on 127.0.0.1" (EApp (EVar "reachedThrough") (ELit (LString "127.0.0.1"))))
(DTest false "a name is reached when its only listener is on ::1" (EApp (EVar "reachedThrough") (ELit (LString "::1"))))
(DTest false "a dial no address of a name answers fails with the refusal and closes its socket" (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "closedPort") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PVar "port")) () (EMatch (EApp (EVar "withDescriptorsCounted") (ELam (PWild) (EApp (EApp (EVar "dialLocalhost") (EVar "dialWait")) (EVar "port")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "dialed") (PVar "before") (PVar "after"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ECONNREFUSED: Connection refused")))) (EVar "dialed")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))))))))))
(DTest false "a dial the deadline gives up on mid-walk closes its socket" (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "never answered on 127.0.0.1")) (EApp (EVar "abandonedWithQueueFullOn") (ELit (LString "127.0.0.1")))) (ETuple (ELit (LString "never answered on ::1")) (EApp (EVar "abandonedWithQueueFullOn") (ELit (LString "::1")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "runAsync" false))))
(DUse false (UseAlias ("net") "N"))
(DUse false (UseGroup ("net") ((mem "Connection" false))))
(DUse false (UseAlias ("net_async") "A"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "pass" false))))
(DUse false (UseGroup ("time") ((mem "Duration" false) (mem "millis" false) (mem "seconds" false))))
(DTypeSig false "dialWait" (TyCon "Duration"))
(DFunDef false "dialWait" () (EApp (EVar "seconds") (ELit (LInt 5))))
(DTypeSig false "skipped" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Expectation"))))
(DFunDef false "skipped" ((PVar "why")) (EBlock (DoExpr (EApp (EDictApp "println") (EBinOp "++" (EBinOp "++" (ELit (LString "skipped: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass"))))
(DTypeSig false "singleAddress" (TyFun (TyCon "Unit") (TyEffect ((atom "Net" "localhost")) None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "singleAddress" ((PLit LUnit)) (EMatch (EApp (EVar "N.resolve") (ELit (LString "localhost"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "localhost does not resolve here: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PCons (PVar "first") (PCons (PVar "second") PWild))) () (EIf (EBinOp "==" (EVar "first") (EVar "second")) (EApp (EVar "Some") (ELit (LString "localhost resolves to one address twice"))) (EVar "None"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ELit (LString "localhost resolves to one address here"))))))
(DTypeSig false "dialLocalhost" (TyFun (TyCon "Duration") (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Net" "localhost")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "dialLocalhost" ((PVar "wait") (PVar "port")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "conn")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a test connection is gone with its process"))) (EApp (EVar "N.close") (EVar "conn"))))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "A.connectWithin") (EVar "wait")) (ELit (LString "localhost"))) (EVar "port")))))
(DTypeSig false "dialWithListenerOn" (TyFun (TyCon "String") (TyEffect ("Clock" "Net") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "dialWithListenerOn" ((PVar "address")) (EMatch (EApp (EApp (EVar "N.listen") (EVar "address")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EBlock (DoLet false false (PVar "dialed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "port")) (EApp (EApp (EVar "dialLocalhost") (EVar "dialWait")) (EVar "port")))) (EApp (EVar "N.listenPort") (EVar "lis")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener of a test is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EVar "dialed"))))))
(DTypeSig false "reachedThrough" (TyFun (TyCon "String") (TyEffect ("Clock" "Net" "Stdout") None (TyCon "Expectation"))))
(DFunDef false "reachedThrough" ((PVar "address")) (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "dialWithListenerOn") (EVar "address")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PVar "dialed")) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "dialed")))))))
(DTypeSig false "openDescriptors" (TyFun (TyCon "Unit") (TyEffect ((atom "FileRead" "/proc/self/fd")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "openDescriptors" ((PLit LUnit)) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EVar "listDir") (ELit (LString "/proc/self/fd")))))
(DTypeSig false "withDescriptorsCounted" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ((atom "FileRead" "/proc/self/fd")) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyVar "a") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "withDescriptorsCounted" ((PVar "work")) (EMatch (EApp (EVar "openDescriptors") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the descriptors of this process cannot be listed: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "before")) () (EBlock (DoLet false false (PVar "got") (EApp (EVar "work") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "after")) (ETuple (EVar "got") (EVar "before") (EVar "after")))) (EApp (EVar "openDescriptors") (ELit LUnit))))))))
(DTypeSig false "closedPort" (TyFun (TyCon "Unit") (TyEffect ((atom "Net" "127.0.0.1")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "closedPort" ((PLit LUnit)) (EMatch (EApp (EApp (EVar "N.listen") (ELit (LString "127.0.0.1"))) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on 127.0.0.1: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EBlock (DoLet false false (PVar "port") (EApp (EVar "N.listenPort") (EVar "lis"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a closed listener is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EVar "port"))))))
(DTypeSig false "fillQueue" (TyFun (TyNamed "address" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Net" (name "address"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Connection") (TyVar "address"))))))))
(DFunDef false "fillQueue" ((PVar "address") (PVar "port") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "held")) (EIf (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (EVar "held")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "A.connectWithin") (EApp (EVar "millis") (ELit (LInt 200)))) (EVar "address")) (EVar "port"))) (ELam ((PVar "dialed")) (EMatch (EVar "dialed") (arm (PCon "Ok" (PVar "conn")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EVar "conn") (EVar "held")))) (arm (PCon "Err" PWild) () (EApp (EMethodRef "deferPure") (EVar "held")))))))))) (EApp (EApp (EVar "go") (EVar "limit")) (EListLit))))
(DTypeSig false "dialsToFill" (TyCon "Int"))
(DFunDef false "dialsToFill" () (ELit (LInt 4096)))
(DTypeSig false "abandonedWithQueueFullOn" (TyFun (TyCon "String") (TyEffect ("Clock" "Net" (atom "FileRead" "/proc/self/fd") "Stdout") None (TyCon "Expectation"))))
(DFunDef false "abandonedWithQueueFullOn" ((PVar "address")) (EMatch (EApp (EApp (EVar "N.listen") (EVar "address")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no listener can be opened on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "lis")) () (EMatch (EApp (EVar "N.listenPort") (EVar "lis")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the listener on ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString " has no port: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "port")) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "fillQueue") (EVar "address")) (EVar "port")) (EVar "dialsToFill")))) (DoLet false false (PVar "counted") (EApp (EVar "withDescriptorsCounted") (ELam (PWild) (EApp (EApp (EVar "dialLocalhost") (EApp (EVar "millis") (ELit (LInt 300)))) (EVar "port"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a test connection is gone with its process"))) (EApp (EVar "N.close") (EVar "c"))))) (EVar "held"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the listener of a test is gone with its process"))) (EApp (EVar "N.closeListener") (EVar "lis")))) (DoExpr (EMatch (EVar "counted") (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "dialed") (PVar "before") (PVar "after"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EAGAIN: timed out")))) (EVar "dialed")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))))))))))))
(DTest false "a name is reached when its only listener is on 127.0.0.1" (EApp (EVar "reachedThrough") (ELit (LString "127.0.0.1"))))
(DTest false "a name is reached when its only listener is on ::1" (EApp (EVar "reachedThrough") (ELit (LString "::1"))))
(DTest false "a dial no address of a name answers fails with the refusal and closes its socket" (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EVar "closedPort") (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PVar "port")) () (EMatch (EApp (EVar "withDescriptorsCounted") (ELam (PWild) (EApp (EApp (EVar "dialLocalhost") (EVar "dialWait")) (EVar "port")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "dialed") (PVar "before") (PVar "after"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ECONNREFUSED: Connection refused")))) (EVar "dialed")) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))))))))))
(DTest false "a dial the deadline gives up on mid-walk closes its socket" (EMatch (EApp (EVar "singleAddress") (ELit LUnit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "skipped") (EVar "why"))) (arm (PCon "None") () (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "never answered on 127.0.0.1")) (EApp (EVar "abandonedWithQueueFullOn") (ELit (LString "127.0.0.1")))) (ETuple (ELit (LString "never answered on ::1")) (EApp (EVar "abandonedWithQueueFullOn") (ELit (LString "::1")))))))))
