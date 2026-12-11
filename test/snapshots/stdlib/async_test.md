# META
source_lines=198
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async(..),
  concurrent,
  concurrentAtMost,
  deadlineAfter,
  expiredNow,
  liftIO,
  runAsync,
  sleep,
  waitFlag,
  yield,
}
import list.{reverse, take}
import time.{millis}
import test.{expectAll, expectEqual, expectFalse, expectTrue}

test "expiredNow checks the carried timer without yielding" =
  let wait = runAsync (deadlineAfter (millis 5))
  let _ = runAsync (sleep (millis 20))
  expectTrue (expiredNow wait)

test "expiredNow does not expire a flag wait" =
  expectFalse (expiredNow (waitFlag (Ref True)))

-- What a pooled task did and when: the order of these events across all the
-- tasks of a run is what the limit tests read.
data Phase = Begin | End deriving (Eq, Debug)

data Event = Event Phase Int deriving (Eq, Debug)

-- Yields `n` times, so a task that yields more finishes later than one that
-- yields less when both are running.
yieldTimes : Int -> Async e Unit
yieldTimes n =
  if n <= 0 then Done () else deferThen yield (_ => yieldTimes (n - 1))

-- A task `k` that records its start and finish, counts itself in `inside`
-- while it runs, and yields 20 times in between.  Starting the workers of a
-- pool takes the scheduler several steps each, so a task must outlast them for
-- the workers to be inside together.
tracked : Ref Int -> Ref Int -> Ref (List Event) -> Int -> Async e Int
tracked inside peak events k = deferThen (liftIO (u =>
  enter inside peak events k)) (_ =>
  finishLater inside events k)

finishLater : Ref Int -> Ref (List Event) -> Int -> Async e Int
finishLater inside events k =
  deferThen (yieldTimes 20) (_ => liftIO (u => leave inside events k))

enter : Ref Int -> Ref Int -> Ref (List Event) -> Int -> Unit
enter inside peak events k =
  inside := !inside + 1
  peak := max !peak !inside
  events := Event Begin k :: !events

leave : Ref Int -> Ref (List Event) -> Int -> Int
leave inside events k =
  inside := !inside - 1
  events := Event End k :: !events
  k

-- Runs `n` tracked tasks under `limit` and answers the values, the largest
-- number of tasks that were inside at once, and the events in order.
poolRun : Int -> Int -> (List Int, Int, List Event)
poolRun limit n =
  let inside = Ref 0
  let peak = Ref 0
  let events = Ref []
  let tasks = map (k => tracked inside peak events k) [0..=n - 1]
  let values = runAsync (concurrentAtMost limit tasks)
  (values, !peak, reverse !events)

peakOf : (List Int, Int, List Event) -> Int
peakOf (_, peak, _) = peak

valuesOf : (List Int, Int, List Event) -> List Int
valuesOf (values, _, _) = values

eventsOf : (List Int, Int, List Event) -> List Event
eventsOf (_, _, events) = events

startedIn : List Event -> List Int
startedIn events = flatMap beginOf events

beginOf : Event -> List Int
beginOf (Event Begin k) = [k]
beginOf _ = []

-- The tasks that started before `k - limit + 1` tasks had finished, which a
-- pool of `limit` workers never does; `finished` counts the finishes so far.
startedTooEarly : Int -> Int -> List Event -> List Int
startedTooEarly _ _ [] = []
startedTooEarly limit finished ((Event End _) :: rest) =
  startedTooEarly limit (finished + 1) rest
startedTooEarly limit finished ((Event Begin k) :: rest) =
  if finished > k - limit then
    startedTooEarly limit finished rest
  else
    k :: startedTooEarly limit finished rest

test "concurrentAtMost answers values in input order when the tasks finish in reverse" =
  let tasks = map (k => deferThen (yieldTimes (5 - k)) (_ => Done k)) [0..=4]
  expectEqual [0, 1, 2, 3, 4] (runAsync (concurrentAtMost 5 tasks))

test "concurrentAtMost answers values in input order when a limited pool finishes them out of order" =
  let tasks = map (k => deferThen (yieldTimes (5 - k)) (_ => Done k)) [0..=4]
  expectEqual [0, 1, 2, 3, 4] (runAsync (concurrentAtMost 2 tasks))

test "with limit 1 at most one task is inside at once" =
  expectEqual 1 (peakOf (poolRun 1 6))

test "with limit 3 at most three tasks are inside at once, and three are" =
  expectEqual 3 (peakOf (poolRun 3 8))

test "a limit larger than the list runs every task together" = expectAll [
  expectEqual 4 (peakOf (poolRun 10 4)),
  expectEqual [0, 1, 2, 3] (valuesOf (poolRun 10 4)),
]

test "a limit equal to the length of the list runs every task together" =
  expectEqual 4 (peakOf (poolRun 4 4))

test "with limit 1 the tasks run one after another in input order" =
  expectEqual
    [
      Event Begin 0,
      Event End 0,
      Event Begin 1,
      Event End 1,
      Event Begin 2,
      Event End 2,
    ]
    (eventsOf (poolRun 1 3))

test "tasks start in input order" =
  expectEqual [0, 1, 2, 3, 4, 5, 6] (startedIn (eventsOf (poolRun 3 7)))

test "a task starts only after enough earlier tasks have finished" =
  let events = eventsOf (poolRun 3 9)
  expectAll [
    expectEqual 18 (length events),
    expectEqual [] (startedTooEarly 3 0 events),
  ]

test "the first limit tasks start before any of them finishes" =
  let events = eventsOf (poolRun 3 6)
  expectEqual [Event Begin 0, Event Begin 1, Event Begin 2] (take 3 events)

test "a limit of 0 runs the tasks one at a time" =
  let run = poolRun 0 5
  expectAll [
    expectEqual 1 (peakOf run),
    expectEqual [0, 1, 2, 3, 4] (valuesOf run),
  ]

test "a negative limit runs the tasks one at a time" =
  let run = poolRun (-4) 5
  expectAll [
    expectEqual 1 (peakOf run),
    expectEqual [0, 1, 2, 3, 4] (valuesOf run),
  ]

test "the empty list answers the empty list" =
  expectEqual ([] : List Int) (runAsync (concurrentAtMost 3 []))

test "one task answers its value" =
  expectEqual [7] (runAsync (concurrentAtMost 3 [Done 7]))

test "a task that finishes at once does not hold up the rest" =
  expectEqual
    [1, 2, 3]
    (runAsync
      (concurrentAtMost 1 [Done 1, deferThen yield (_ => Done 2), Done 3]))

test "the same pool value run twice answers the same values" =
  let pool =
    concurrentAtMost 2 (map (k => deferThen yield (_ => Done (k * k))) [1..=5])
  expectEqual (runAsync pool) (runAsync pool)

test "1,000 tasks with a limit of 8 answer their values in input order" =
  let tasks = map (k => deferThen yield (_ => Done k)) [0..=999]
  expectEqual [0..=999] (runAsync (concurrentAtMost 8 tasks))

test "a pooled run agrees with concurrent" =
  let tasks =
    map (k => deferThen (yieldTimes (k % 3)) (_ => Done (k * 2))) [0..=9]
  expectEqual
    (runAsync (concurrent tasks))
    (runAsync (concurrentAtMost 4 tasks))

prop "concurrentAtMost of finished tasks answers the values of the list for any limit" (xs : List Int) (k : Int) =
  let limit = abs k % 13 - 2
  runAsync (concurrentAtMost limit (map (x => Done x) xs)) == xs

prop "concurrentAtMost keeps input order for tasks of uneven length under any limit" (xs : List Int) (k : Int) =
  let limit = abs k % 13 - 2
  let tasks = map (x => deferThen (yieldTimes (abs x % 4)) (_ => Done x)) xs
  runAsync (concurrentAtMost limit tasks) == xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" true) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "deadlineAfter" false) (mem "expiredNow" false) (mem "liftIO" false) (mem "runAsync" false) (mem "sleep" false) (mem "waitFlag" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("time") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTest false "expiredNow checks the carried timer without yielding" (EBlock (DoLet false false (PVar "wait") (EApp (EVar "runAsync") (EApp (EVar "deadlineAfter") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoLet false false PWild (EApp (EVar "runAsync") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "expiredNow") (EVar "wait"))))))
(DTest false "expiredNow does not expire a flag wait" (EApp (EVar "expectFalse") (EApp (EVar "expiredNow") (EApp (EVar "waitFlag") (EApp (EVar "Ref") (EVar "True"))))))
(DData Private "Phase" () ((variant "Begin" (ConPos)) (variant "End" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Phase")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Begin") (PCon "Begin")) () (EVar "True")) (arm (PTuple (PCon "End") (PCon "End")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Phase")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Begin") () (ELit (LString "Begin"))) (arm (PCon "End") () (ELit (LString "End")))))))
(DData Private "Event" () ((variant "Event" (ConPos (TyCon "Phase") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Event")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Event" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Event" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Event")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Event" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Event ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig false "yieldTimes" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldTimes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Done") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldTimes") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "tracked" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))))
(DFunDef false "tracked" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "enter") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "finishLater") (EVar "inside")) (EVar "events")) (EVar "k")))))
(DTypeSig false "finishLater" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "finishLater" ((PVar "inside") (PVar "events") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "leave") (EVar "inside")) (EVar "events")) (EVar "k")))))))
(DTypeSig false "enter" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "enter" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "peak")) (EApp (EApp (EVar "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "k")) (EUnOp "!" (EVar "events")))))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leave" ((PVar "inside") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "End")) (EVar "k")) (EUnOp "!" (EVar "events"))))) (DoExpr (EVar "k"))))
(DTypeSig false "poolRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "poolRun" ((PVar "limit") (PVar "n")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks")))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
(DTypeSig false "peakOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyCon "Int")))
(DFunDef false "peakOf" ((PTuple PWild (PVar "peak") PWild)) (EVar "peak"))
(DTypeSig false "valuesOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "valuesOf" ((PTuple (PVar "values") PWild PWild)) (EVar "values"))
(DTypeSig false "eventsOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyApp (TyCon "List") (TyCon "Event"))))
(DFunDef false "eventsOf" ((PTuple PWild PWild (PVar "events"))) (EVar "events"))
(DTypeSig false "startedIn" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "startedIn" ((PVar "events")) (EApp (EApp (EVar "flatMap") (EVar "beginOf")) (EVar "events")))
(DTypeSig false "beginOf" (TyFun (TyCon "Event") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "beginOf" ((PCon "Event" (PCon "Begin") (PVar "k"))) (EListLit (EVar "k")))
(DFunDef false "beginOf" (PWild) (EListLit))
(DTypeSig false "startedTooEarly" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "startedTooEarly" (PWild PWild (PList)) (EListLit))
(DFunDef false "startedTooEarly" ((PVar "limit") (PVar "finished") (PCons (PCon "Event" (PCon "End") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EBinOp "+" (EVar "finished") (ELit (LInt 1)))) (EVar "rest")))
(DFunDef false "startedTooEarly" ((PVar "limit") (PVar "finished") (PCons (PCon "Event" (PCon "Begin") (PVar "k")) (PVar "rest"))) (EIf (EBinOp ">" (EVar "finished") (EBinOp "-" (EVar "k") (EVar "limit"))) (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EVar "finished")) (EVar "rest")) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EVar "finished")) (EVar "rest")))))
(DTest false "concurrentAtMost answers values in input order when the tasks finish in reverse" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 5))) (EVar "tasks")))))))
(DTest false "concurrentAtMost answers values in input order when a limited pool finishes them out of order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EVar "tasks")))))))
(DTest false "with limit 1 at most one task is inside at once" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 1))) (ELit (LInt 6))))))
(DTest false "with limit 3 at most three tasks are inside at once, and three are" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 8))))))
(DTest false "a limit larger than the list runs every task together" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 10))) (ELit (LInt 4))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 10))) (ELit (LInt 4))))))))
(DTest false "a limit equal to the length of the list runs every task together" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 4))) (ELit (LInt 4))))))
(DTest false "with limit 1 the tasks run one after another in input order" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 2))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 2))))) (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 1))) (ELit (LInt 3))))))
(DTest false "tasks start in input order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 7)))))))
(DTest false "a task starts only after enough earlier tasks have finished" (EBlock (DoLet false false (PVar "events") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 9))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 18))) (EApp (EVar "length") (EVar "events"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EApp (EVar "startedTooEarly") (ELit (LInt 3))) (ELit (LInt 0))) (EVar "events"))))))))
(DTest false "the first limit tasks start before any of them finishes" (EBlock (DoLet false false (PVar "events") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 6))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 2))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "events"))))))
(DTest false "a limit of 0 runs the tasks one at a time" (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "poolRun") (ELit (LInt 0))) (ELit (LInt 5)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EVar "run"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EVar "run"))))))))
(DTest false "a negative limit runs the tasks one at a time" (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "poolRun") (EUnOp "-" (ELit (LInt 4)))) (ELit (LInt 5)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EVar "run"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EVar "run"))))))))
(DTest false "the empty list answers the empty list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit)))))
(DTest false "one task answers its value" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit (EApp (EVar "Done") (ELit (LInt 7))))))))
(DTest false "a task that finishes at once does not hold up the rest" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 1))) (EListLit (EApp (EVar "Done") (ELit (LInt 1))) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (ELit (LInt 2))))) (EApp (EVar "Done") (ELit (LInt 3))))))))
(DTest false "the same pool value run twice answers the same values" (EBlock (DoLet false false (PVar "pool") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (EVar "k"))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "runAsync") (EVar "pool"))) (EApp (EVar "runAsync") (EVar "pool"))))))
(DTest false "1,000 tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true)) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))))))
(DTest false "a pooled run agrees with concurrent" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EVar "k") (ELit (LInt 3))))) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 9)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "runAsync") (EApp (EVar "concurrent") (EVar "tasks")))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 4))) (EVar "tasks")))))))
(DProp false "concurrentAtMost of finished tasks answers the values of the list for any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoExpr (EBinOp "==" (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EVar "Done") (EVar "x")))) (EVar "xs")))) (EVar "xs")))))
(DProp false "concurrentAtMost keeps input order for tasks of uneven length under any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EApp (EVar "abs") (EVar "x")) (ELit (LInt 4))))) (ELam (PWild) (EApp (EVar "Done") (EVar "x")))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks"))) (EVar "xs")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" true) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "deadlineAfter" false) (mem "expiredNow" false) (mem "liftIO" false) (mem "runAsync" false) (mem "sleep" false) (mem "waitFlag" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("time") ((mem "millis" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DTest false "expiredNow checks the carried timer without yielding" (EBlock (DoLet false false (PVar "wait") (EApp (EVar "runAsync") (EApp (EVar "deadlineAfter") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoLet false false PWild (EApp (EVar "runAsync") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "expiredNow") (EVar "wait"))))))
(DTest false "expiredNow does not expire a flag wait" (EApp (EVar "expectFalse") (EApp (EVar "expiredNow") (EApp (EVar "waitFlag") (EApp (EVar "Ref") (EVar "True"))))))
(DData Private "Phase" () ((variant "Begin" (ConPos)) (variant "End" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Phase")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Begin") (PCon "Begin")) () (EVar "True")) (arm (PTuple (PCon "End") (PCon "End")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Phase")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Begin") () (ELit (LString "Begin"))) (arm (PCon "End") () (ELit (LString "End")))))))
(DData Private "Event" () ((variant "Event" (ConPos (TyCon "Phase") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Event")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Event" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Event" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Event")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Event" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Event ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig false "yieldTimes" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldTimes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Done") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldTimes") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "tracked" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))))
(DFunDef false "tracked" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "enter") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "finishLater") (EVar "inside")) (EVar "events")) (EVar "k")))))
(DTypeSig false "finishLater" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "finishLater" ((PVar "inside") (PVar "events") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 20)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EApp (EVar "leave") (EVar "inside")) (EVar "events")) (EVar "k")))))))
(DTypeSig false "enter" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "enter" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "peak")) (EApp (EApp (EMethodRef "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "k")) (EUnOp "!" (EVar "events")))))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leave" ((PVar "inside") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "End")) (EVar "k")) (EUnOp "!" (EVar "events"))))) (DoExpr (EVar "k"))))
(DTypeSig false "poolRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "poolRun" ((PVar "limit") (PVar "n")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks")))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
(DTypeSig false "peakOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyCon "Int")))
(DFunDef false "peakOf" ((PTuple PWild (PVar "peak") PWild)) (EVar "peak"))
(DTypeSig false "valuesOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "valuesOf" ((PTuple (PVar "values") PWild PWild)) (EVar "values"))
(DTypeSig false "eventsOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))) (TyApp (TyCon "List") (TyCon "Event"))))
(DFunDef false "eventsOf" ((PTuple PWild PWild (PVar "events"))) (EVar "events"))
(DTypeSig false "startedIn" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "startedIn" ((PVar "events")) (EApp (EApp (EDictApp "flatMap") (EVar "beginOf")) (EVar "events")))
(DTypeSig false "beginOf" (TyFun (TyCon "Event") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "beginOf" ((PCon "Event" (PCon "Begin") (PVar "k"))) (EListLit (EVar "k")))
(DFunDef false "beginOf" (PWild) (EListLit))
(DTypeSig false "startedTooEarly" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "startedTooEarly" (PWild PWild (PList)) (EListLit))
(DFunDef false "startedTooEarly" ((PVar "limit") (PVar "finished") (PCons (PCon "Event" (PCon "End") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EBinOp "+" (EVar "finished") (ELit (LInt 1)))) (EVar "rest")))
(DFunDef false "startedTooEarly" ((PVar "limit") (PVar "finished") (PCons (PCon "Event" (PCon "Begin") (PVar "k")) (PVar "rest"))) (EIf (EBinOp ">" (EVar "finished") (EBinOp "-" (EVar "k") (EVar "limit"))) (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EVar "finished")) (EVar "rest")) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "startedTooEarly") (EVar "limit")) (EVar "finished")) (EVar "rest")))))
(DTest false "concurrentAtMost answers values in input order when the tasks finish in reverse" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 5))) (EVar "tasks")))))))
(DTest false "concurrentAtMost answers values in input order when a limited pool finishes them out of order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EVar "tasks")))))))
(DTest false "with limit 1 at most one task is inside at once" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 1))) (ELit (LInt 6))))))
(DTest false "with limit 3 at most three tasks are inside at once, and three are" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 8))))))
(DTest false "a limit larger than the list runs every task together" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 10))) (ELit (LInt 4))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 10))) (ELit (LInt 4))))))))
(DTest false "a limit equal to the length of the list runs every task together" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 4))) (ELit (LInt 4))))))
(DTest false "with limit 1 the tasks run one after another in input order" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 2))) (EApp (EApp (EVar "Event") (EVar "End")) (ELit (LInt 2))))) (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 1))) (ELit (LInt 3))))))
(DTest false "tasks start in input order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 7)))))))
(DTest false "a task starts only after enough earlier tasks have finished" (EBlock (DoLet false false (PVar "events") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 9))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 18))) (EApp (EMethodRef "length") (EVar "events"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EApp (EVar "startedTooEarly") (ELit (LInt 3))) (ELit (LInt 0))) (EVar "events"))))))))
(DTest false "the first limit tasks start before any of them finishes" (EBlock (DoLet false false (PVar "events") (EApp (EVar "eventsOf") (EApp (EApp (EVar "poolRun") (ELit (LInt 3))) (ELit (LInt 6))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 0))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 1))) (EApp (EApp (EVar "Event") (EVar "Begin")) (ELit (LInt 2))))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EVar "events"))))))
(DTest false "a limit of 0 runs the tasks one at a time" (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "poolRun") (ELit (LInt 0))) (ELit (LInt 5)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EVar "run"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EVar "run"))))))))
(DTest false "a negative limit runs the tasks one at a time" (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "poolRun") (EUnOp "-" (ELit (LInt 4)))) (ELit (LInt 5)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EVar "run"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EVar "run"))))))))
(DTest false "the empty list answers the empty list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit)))))
(DTest false "one task answers its value" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit (EApp (EVar "Done") (ELit (LInt 7))))))))
(DTest false "a task that finishes at once does not hold up the rest" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 1))) (EListLit (EApp (EVar "Done") (ELit (LInt 1))) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (ELit (LInt 2))))) (EApp (EVar "Done") (ELit (LInt 3))))))))
(DTest false "the same pool value run twice answers the same values" (EBlock (DoLet false false (PVar "pool") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (EVar "k"))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "runAsync") (EVar "pool"))) (EApp (EVar "runAsync") (EVar "pool"))))))
(DTest false "1,000 tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true)) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))))))
(DTest false "a pooled run agrees with concurrent" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EVar "k") (ELit (LInt 3))))) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 9)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "runAsync") (EApp (EVar "concurrent") (EVar "tasks")))) (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 4))) (EVar "tasks")))))))
(DProp false "concurrentAtMost of finished tasks answers the values of the list for any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoExpr (EBinOp "==" (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EVar "Done") (EVar "x")))) (EVar "xs")))) (EVar "xs")))))
(DProp false "concurrentAtMost keeps input order for tasks of uneven length under any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "x")) (ELit (LInt 4))))) (ELam (PWild) (EApp (EVar "Done") (EVar "x")))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks"))) (EVar "xs")))))
