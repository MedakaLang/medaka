# META
source_lines=589
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async(..),
  Poller(..),
  Scheduler(..),
  Semaphore(..),
  Step(..),
  Task,
  Wait(..),
  await,
  awaitAny,
  concurrent,
  concurrentAtMost,
  drive,
  endWatching,
  freeCtx,
  isEventSet,
  liftIO,
  newEvent,
  newScheduler,
  newSemaphore,
  run,
  setEventInPlace,
  sleep,
  steps,
  until,
  waitAt,
  waitEvent,
  withPermit,
  yield,
}
import array.{fromList}
import deque as D
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import list.{findIndex, reverse, sort, take}
import map as M
import time.duration.{millis}
import time.instant as Instant
import time.instant.{Instant}
import test.{
  expectAll, expectAtMost, expectEqual, expectFalse, expectNotEqual, expectTrue
}

test "expiredNow reads the clock without yielding" =
  let deadline = run (Deadline.after (millis 5))
  let _ = run (sleep (millis 20))
  expectTrue (Deadline.expiredNow deadline)

test "expiredNow does not expire the deadline that never passes" =
  expectFalse (Deadline.expiredNow Deadline.never)

-- A poller that never reports a descriptor, so that the test needs none.
silent : Poller e
silent = Poller (_ _ _ => Ok (fromList [1])) (_ => ())

-- Waits on a descriptor `n` times with a deadline already past.
glances : Instant -> Int -> Async <Clock | e> Unit
glances _ 0 = deferPure ()
glances past n = deferThen (awaitAny [WaitRead 0 silent, waitAt past]) (_ =>
  glances past (n - 1))

test "waits on a descriptor that all end by a deadline do not pile up for the poller" =
  let sched =
    newScheduler
      (steps (glances (Instant.now ()) 1000) (freeCtx ()) (_ => Stop))
  drive sched 1
  endWatching sched
  expectAtMost 70 (length !sched.changes)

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
tracked inside peak events k = deferThen
  (liftIO (u => enter inside peak events k))
  (_ => finishLater inside events k)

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
  let values = run (concurrentAtMost limit tasks)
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
  expectEqual [0, 1, 2, 3, 4] (run (concurrentAtMost 5 tasks))

test "concurrentAtMost answers values in input order when a limited pool finishes them out of order" =
  let tasks = map (k => deferThen (yieldTimes (5 - k)) (_ => Done k)) [0..=4]
  expectEqual [0, 1, 2, 3, 4] (run (concurrentAtMost 2 tasks))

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
  expectEqual ([] : List Int) (run (concurrentAtMost 3 []))

test "one task answers its value" =
  expectEqual [7] (run (concurrentAtMost 3 [Done 7]))

test "a task that finishes at once does not hold up the rest" =
  expectEqual
    [1, 2, 3]
    (run (concurrentAtMost 1 [Done 1, deferThen yield (_ => Done 2), Done 3]))

test "the same pool value run twice answers the same values" =
  let pool =
    concurrentAtMost 2 (map (k => deferThen yield (_ => Done (k * k))) [1..=5])
  expectEqual (run pool) (run pool)

test "1,000 tasks with a limit of 8 answer their values in input order" =
  let tasks = map (k => deferThen yield (_ => Done k)) [0..=999]
  expectEqual [0..=999] (run (concurrentAtMost 8 tasks))

test "a pooled run agrees with concurrent" =
  let tasks =
    map (k => deferThen (yieldTimes (k % 3)) (_ => Done (k * 2))) [0..=9]
  expectEqual (run (concurrent tasks)) (run (concurrentAtMost 4 tasks))

prop "concurrentAtMost of finished tasks answers the values of the list for any limit" (xs : List Int) (k : Int) =
  let limit = abs k % 13 - 2
  run (concurrentAtMost limit (map (x => Done x) xs)) == xs

prop "concurrentAtMost keeps input order for tasks of uneven length under any limit" (xs : List Int) (k : Int) =
  let limit = abs k % 13 - 2
  let tasks = map (x => deferThen (yieldTimes (abs x % 4)) (_ => Done x)) xs
  run (concurrentAtMost limit tasks) == xs

-- Permits: `withPermit` on a `Semaphore` made by `newSemaphore`.

-- Runs `k` tracked tasks that all take a permit of one semaphore of `n`
-- permits, and answers the values, the largest number of tasks inside at once
-- and the events in order.
semRun : Int -> Int -> (List Int, Int, List Event)
semRun n k =
  let inside = Ref 0
  let peak = Ref 0
  let events = Ref []
  let prog : Async <> (List Int) = deferThen (newSemaphore n) (sem =>
    concurrent
      (map (j => withPermit sem (tracked inside peak events j)) [0..=k - 1]))
  let values = run prog
  (values, !peak, reverse !events)

test "with one permit at most one task is inside at once" =
  expectEqual 1 (peakOf (semRun 1 6))

test "with three permits and eight tasks, three are inside at once and no more" =
  expectEqual 3 (peakOf (semRun 3 8))

test "with more permits than tasks every task is inside together" =
  expectEqual 4 (peakOf (semRun 10 4))

lineLength : Semaphore -> Int
lineLength (Semaphore _ waiting _) = D.size !waiting

-- A hundred tasks wait for the one permit, which another task holds, and are
-- cancelled there: how many the semaphore still has in line afterwards.
lineAfterCancel : Async <> Int
lineAfterCancel = scope (owner => defer
  sem <- newSemaphore 1
  hold <- liftIO (_ => newEvent ())
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (withPermit sem (awaitAny [waitEvent hold]))
  yield
  until
    (waitEvent stop)
    (scope (inner => defer
      fold
        (queued _ =>
          deferThen queued (_ => Scope.spawn inner (withPermit sem (Done ()))))
        (Done ())
        [1..=100]
      yieldTimes 4
      liftIO (_ => setEventInPlace stop)
      awaitAny [waitEvent hold]))
  left <- liftIO (_ => lineLength sem)
  liftIO (_ => setEventInPlace hold)
  Done left)

test "a semaphore's line drops the tasks that were cancelled while they waited for a permit" =
  expectEqual 0 (run lineAfterCancel)

-- How long the line is, how many of the tasks in it have given up, and the
-- count the semaphore keeps of those.
lineState : Semaphore -> (Int, Int, Int)
lineState (Semaphore _ waiting gaveUp) =
  (D.size !waiting, count isEventSet (toList !waiting), !gaveUp)

-- Waits in the line of `sem`, inside a region that `stop` cancels when `cut`
-- says so.
queuedFor : Semaphore -> Async.Event -> Bool -> Async e Unit
queuedFor sem stop True =
  deferMap (_ => ()) (until (waitEvent stop) (withPermit sem (Done ())))
queuedFor sem _ False = withPermit sem (Done ())

-- Five tasks wait for the one permit, and those numbered in `cut` are
-- cancelled there.  Answers the line as the semaphore has it then, and again
-- once the permit has gone round the tasks that were left.
lineAround : List Int -> Async <> ((Int, Int, Int), (Int, Int, Int))
lineAround cut = scope (owner => defer
  sem <- newSemaphore 1
  hold <- liftIO (_ => newEvent ())
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (withPermit sem (awaitAny [waitEvent hold]))
  yield
  fold
    (queued k => deferThen queued (_ =>
      Scope.spawn owner (queuedFor sem stop (elem k cut))))
    (Done ())
    [1..=5]
  yieldTimes 4
  liftIO (_ => setEventInPlace stop)
  yieldTimes 4
  before <- liftIO (_ => lineState sem)
  liftIO (_ => setEventInPlace hold)
  yieldTimes 40
  after <- liftIO (_ => lineState sem)
  Done (before, after))

test "a semaphore counts the tasks that gave up in its line, and forgets each as it passes it over" =
  expectEqual ((5, 1, 1), (0, 0, 0)) (run (lineAround [2]))

test "a semaphore's count of the tasks that gave up starts again when the line is rebuilt" =
  expectEqual ((2, 0, 0), (0, 0, 0)) (run (lineAround [1, 2, 3]))

test "withPermit answers the value of its task, in input order under concurrent" =
  expectEqual [0, 1, 2, 3, 4, 5] (valuesOf (semRun 2 6))

-- Which tasks reached `withPermit` and which got inside, each in order.
data Visits = Visits (List Int) (List Int)

-- A task that waits `delay` turns, then takes the permit of `sem` for `hold`
-- turns, noting in `arrived` that it is about to wait and in `entered` that it
-- got in.
arriving : Semaphore ->
  Ref (List Int) ->
  Ref (List Int) ->
  Int ->
  Int ->
  Int ->
  Async e Unit
arriving sem arrived entered delay hold k = deferThen
  (yieldTimes delay)
  (_ => deferThen (liftIO (u => arrived := k :: !arrived)) (_ =>
    withPermit
      sem
      (deferThen (liftIO (u => entered := k :: !entered)) (_ =>
        yieldTimes hold))))

-- Runs tasks given as (id, turns before waiting, turns holding the permit)
-- against one permit and answers the order they arrived and the order they
-- entered.
visitsOf : List (Int, Int, Int) -> Visits
visitsOf specs =
  let arrived = Ref []
  let entered = Ref []
  let prog : Async <> (List Unit) = deferThen (newSemaphore 1) (sem =>
    concurrent (map (s => arrivingSpec sem arrived entered s) specs))
  let _ = run prog
  Visits (reverse !arrived) (reverse !entered)

arrivingSpec : Semaphore ->
  Ref (List Int) ->
  Ref (List Int) ->
  (Int, Int, Int) ->
  Async e Unit
arrivingSpec sem arrived entered (k, delay, hold) =
  arriving sem arrived entered delay hold k

enteredOrder : List (Int, Int, Int) -> List Int
enteredOrder specs = match visitsOf specs
  Visits _ entered => entered

test "tasks that wait for one permit enter in the order they began to wait" =
  let (Visits arrived entered) =
    visitsOf [(0, 2, 20), (1, 0, 20), (2, 3, 20), (3, 1, 20), (4, 4, 20)]
  expectAll [
    expectEqual 5 (length arrived),
    expectNotEqual [0, 1, 2, 3, 4] arrived,
    expectEqual arrived entered,
  ]

test "a task arriving when a permit is given back does not enter before the task already waiting" =
  let orders =
    map (late => enteredOrder [(0, 0, 5), (1, 1, 3), (2, late, 3)]) [2..=30]
  expectEqual (map (_ => [0, 1, 2]) orders) orders

test "a permit count of 0 or less behaves as one permit" = expectAll [
  expectEqual 1 (peakOf (semRun 0 5)),
  expectEqual 1 (peakOf (semRun (-3) 5)),
  expectEqual [0, 1, 2, 3, 4] (valuesOf (semRun 0 5)),
]

-- Even ids take the first semaphore, odd ids the second.
pickSemaphore : Semaphore -> Semaphore -> Int -> Semaphore
pickSemaphore a b j = if isEven j then a else b

test "two semaphores do not share permits" =
  let inside = Ref 0
  let peak = Ref 0
  let events = Ref []
  let work =
    sems j =>
      withPermit
        (pickSemaphore (fst sems) (snd sems) j)
        (tracked inside peak events j)
  let prog : Async <> (List Int) = deferThen
    (newSemaphore 1)
    (a =>
      deferThen (newSemaphore 1) (b => concurrent (map (work (a, b)) [0..=5])))
  let values = run prog
  expectAll [expectEqual [0..=5] values, expectEqual 2 !peak]

test "one Async value that makes a semaphore behaves the same each time it runs" =
  let inside = Ref 0
  let peak = Ref 0
  let events = Ref []
  let prog = deferThen (newSemaphore 2) (sem =>
    concurrent
      (map (j => withPermit sem (tracked inside peak events j)) [0..=5]))
  let first = (run prog, !peak, reverse !events)
  peak := 0
  events := []
  let second = (run prog, !peak, reverse !events)
  expectEqual first second

-- Jobs that wait for each other, written as a script would: every job is a
-- task that first awaits the tasks it needs and only then takes a permit.
-- The jobs come with their needs earlier in the list.
data Tracker = Tracker (Ref Int) (Ref Int) (Ref (List Event))

awaitNeeds : M.Map Int (Task Int) -> List Int -> Async e Unit
awaitNeeds _ [] = Done ()
awaitNeeds tasks (n :: rest) = match M.get n tasks
  Some t => deferThen (await t) (_ => awaitNeeds tasks rest)
  None => panic "a job needs a job that was not started"

runJob : Semaphore ->
  Tracker ->
  M.Map Int (Task Int) ->
  Int ->
  List Int ->
  Async e Int
runJob sem (Tracker inside peak events) tasks job needs = deferThen
  (awaitNeeds tasks needs)
  (_ => withPermit sem (tracked inside peak events job))

startJobs : Scope ->
  Semaphore ->
  Tracker ->
  List (Int, List Int) ->
  Async e (M.Map Int (Task Int))
startJobs owner sem tracker jobs0 = go (M.fromList []) jobs0
  where
    go tasks [] = Done tasks
    go tasks ((job, needs) :: rest) = deferThen
      (Scope.spawnTask owner (runJob sem tracker tasks job needs))
      (t => go (M.insert job t tasks) rest)

-- Starts every job, then answers each job's value in the order of the list.
runJobs : Scope ->
  Tracker ->
  List (Int, List Int) ->
  Semaphore ->
  Async e (List Int)
runJobs owner tracker jobs sem = deferThen
  (startJobs owner sem tracker jobs)
  (tasks => concurrent (map (j => awaitJob tasks (fst j)) jobs))

jobRun : Int -> List (Int, List Int) -> (List Int, Int, List Event)
jobRun permits jobs =
  let tracker = Tracker (Ref 0) (Ref 0) (Ref [])
  let prog : Async <> (List Int) = scope (owner =>
    deferThen (newSemaphore permits) (runJobs owner tracker jobs))
  let values = run prog
  (values, trackerPeak tracker, reverse (trackerEvents tracker))

awaitJob : M.Map Int (Task Int) -> Int -> Async e Int
awaitJob tasks job = match M.get job tasks
  Some t => await t
  None => panic "a job was not started"

trackerPeak : Tracker -> Int
trackerPeak (Tracker _ peak _) = !peak

trackerEvents : Tracker -> List Event
trackerEvents (Tracker _ _ events) = !events

-- Whether `Event End need` came before `Event Begin job`.
finishedBeforeStart : List Event -> Int -> Int -> Bool
finishedBeforeStart events need job = match (
  findIndex (== Event End need) events,
  findIndex (== Event Begin job) events,
)
  (Some done, Some began) => done < began
  _ => False

-- The (need, job) pairs where `job` began before `need` had finished.
unmetNeeds : List (Int, List Int) -> List Event -> List (Int, Int)
unmetNeeds jobs events =
  flatMap
    (j =>
      map
        (n => (n, fst j))
        (filter (n => not (finishedBeforeStart events n (fst j))) (snd j)))
    jobs

diamond : List (Int, List Int)
diamond = [(1, []), (2, [1]), (3, [1]), (4, [2, 3])]

chain : List (Int, List Int)
chain = (0, []) :: map (k => (k, [k - 1])) [1..=50]

test "a diamond of jobs that wait for each other finishes with two permits" =
  expectEqual [1, 2, 3, 4] (valuesOf (jobRun 2 diamond))

test "a diamond of jobs runs every job once" =
  expectEqual [1, 2, 3, 4] (sort (startedIn (eventsOf (jobRun 2 diamond))))

test "a diamond of jobs never has more than its two permits inside, and uses both" =
  expectEqual 2 (peakOf (jobRun 2 diamond))

test "a diamond of jobs runs no job before the jobs it needs have finished" =
  expectEqual [] (unmetNeeds diamond (eventsOf (jobRun 2 diamond)))

test "a chain of 50 jobs that wait for each other finishes with two permits" =
  expectEqual [0..=50] (valuesOf (jobRun 2 chain))

test "a chain of 50 jobs runs every job once" =
  expectEqual [0..=50] (sort (startedIn (eventsOf (jobRun 2 chain))))

test "a chain of 50 jobs never has more than two inside" =
  expectAtMost 2 (peakOf (jobRun 2 chain))

test "a chain of 50 jobs runs no job before the job it needs has finished" =
  expectEqual [] (unmetNeeds chain (eventsOf (jobRun 2 chain)))

test "500 tasks that each yield inside one of 8 permits answer their values in input order" =
  let prog : Async <> (List Int) = deferThen (newSemaphore 8) (sem =>
    concurrent
      (map (k => withPermit sem (deferThen yield (_ => Done k))) [0..=499]))
  expectEqual [0..=499] (run prog)

prop "withPermit of finished tasks answers the values of the list for any permit count from -2 to 10" (xs : List Int) (k : Int) =
  let n = abs k % 13 - 2
  let prog = deferThen (newSemaphore n) (sem =>
    concurrent (map (x => withPermit sem (Done x)) xs))
  run prog == xs

-- ── where another task may run ─────────────────────────────────────────────

test "a read and a write in separate steps may have another task between them, in one step not" =
  let manySteps =
    cell => defer
      before <- liftIO (_ => !cell)
      one <- deferPure 1
      more <- deferPure (one - 1)
      liftIO (_ => cell := before + one + more)
  let oneStep = cell => liftIO (_ => cell := !cell + 1)
  let after =
    bump =>
      let cell = Ref 0
      let _ = run (concurrent [bump cell, bump cell])
      !cell
  expectEqual (1, 2) (after manySteps, after oneStep)

test "a line before the first step of a defer block runs when the task is built" =
  let cell = Ref 1
  let read =
    c => defer
      let before = !c
      deferPure before
  let task = read cell
  cell := 2
  expectEqual 1 (run task)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" true) (mem "Poller" true) (mem "Scheduler" true) (mem "Semaphore" true) (mem "Step" true) (mem "Task" false) (mem "Wait" true) (mem "await" false) (mem "awaitAny" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "drive" false) (mem "endWatching" false) (mem "freeCtx" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newScheduler" false) (mem "newSemaphore" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "steps" false) (mem "until" false) (mem "waitAt" false) (mem "waitEvent" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseAlias ("async") "Async"))
(DUse false (UseGroup ("array") ((mem "fromList" false))))
(DUse false (UseAlias ("deque") "D"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "expiredNow reads the clock without yielding" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTest false "expiredNow does not expire the deadline that never passes" (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "Deadline.never"))))
(DTypeSig false "silent" (TyApp (TyCon "Poller") (TyVar "e")))
(DFunDef false "silent" () (EApp (EApp (EVar "Poller") (ELam (PWild PWild PWild) (EApp (EVar "Ok") (EApp (EVar "fromList") (EListLit (ELit (LInt 1))))))) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "glances" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "glances" (PWild (PLit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)))
(DFunDef false "glances" ((PVar "past") (PVar "n")) (EApp (EApp (EVar "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EApp (EVar "WaitRead") (ELit (LInt 0))) (EVar "silent")) (EApp (EVar "waitAt") (EVar "past"))))) (ELam (PWild) (EApp (EApp (EVar "glances") (EVar "past")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTest false "waits on a descriptor that all end by a deadline do not pile up for the poller" (EBlock (DoLet false false (PVar "sched") (EApp (EVar "newScheduler") (EApp (EApp (EApp (EVar "steps") (EApp (EApp (EVar "glances") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 1000)))) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop"))))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "endWatching") (EVar "sched"))) (DoExpr (EApp (EApp (EVar "expectAtMost") (ELit (LInt 70))) (EApp (EVar "length") (EUnOp "!" (EFieldAccess (EVar "sched") "changes")))))))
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
(DFunDef false "enter" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (EApp (EApp (EVar "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "k")) (EUnOp "!" (EVar "events")))))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leave" ((PVar "inside") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "End")) (EVar "k")) (EUnOp "!" (EVar "events"))))) (DoExpr (EVar "k"))))
(DTypeSig false "poolRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "poolRun" ((PVar "limit") (PVar "n")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))) (DoLet false false (PVar "values") (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks")))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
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
(DTest false "concurrentAtMost answers values in input order when the tasks finish in reverse" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 5))) (EVar "tasks")))))))
(DTest false "concurrentAtMost answers values in input order when a limited pool finishes them out of order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EVar "tasks")))))))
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
(DTest false "the empty list answers the empty list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit)))))
(DTest false "one task answers its value" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit (EApp (EVar "Done") (ELit (LInt 7))))))))
(DTest false "a task that finishes at once does not hold up the rest" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 1))) (EListLit (EApp (EVar "Done") (ELit (LInt 1))) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (ELit (LInt 2))))) (EApp (EVar "Done") (ELit (LInt 3))))))))
(DTest false "the same pool value run twice answers the same values" (EBlock (DoLet false false (PVar "pool") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (EVar "k"))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "run") (EVar "pool"))) (EApp (EVar "run") (EVar "pool"))))))
(DTest false "1,000 tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true)) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))))))
(DTest false "a pooled run agrees with concurrent" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EVar "k") (ELit (LInt 3))))) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 9)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "run") (EApp (EVar "concurrent") (EVar "tasks")))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 4))) (EVar "tasks")))))))
(DProp false "concurrentAtMost of finished tasks answers the values of the list for any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EVar "Done") (EVar "x")))) (EVar "xs")))) (EVar "xs")))))
(DProp false "concurrentAtMost keeps input order for tasks of uneven length under any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EApp (EVar "abs") (EVar "x")) (ELit (LInt 4))))) (ELam (PWild) (EApp (EVar "Done") (EVar "x")))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks"))) (EVar "xs")))))
(DTypeSig false "semRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "semRun" ((PVar "n") (PVar "k")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (EVar "n"))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "k") (ELit (LInt 1))) true))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
(DTest false "with one permit at most one task is inside at once" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 1))) (ELit (LInt 6))))))
(DTest false "with three permits and eight tasks, three are inside at once and no more" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 3))) (ELit (LInt 8))))))
(DTest false "with more permits than tasks every task is inside together" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 10))) (ELit (LInt 4))))))
(DTypeSig false "lineLength" (TyFun (TyCon "Semaphore") (TyCon "Int")))
(DFunDef false "lineLength" ((PCon "Semaphore" PWild (PVar "waiting") PWild)) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting"))))
(DTypeSig false "lineAfterCancel" (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))
(DFunDef false "lineAfterCancel" () (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "hold")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "queued") PWild) (EApp (EApp (EVar "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit)))))))) (EApp (EVar "Done") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold")))))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineLength") (EVar "sem"))))) (ELam ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "hold"))))) (ELam (PWild) (EApp (EVar "Done") (EVar "left")))))))))))))))))))))
(DTest false "a semaphore's line drops the tasks that were cancelled while they waited for a permit" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "lineAfterCancel"))))
(DTypeSig false "lineState" (TyFun (TyCon "Semaphore") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineState" ((PCon "Semaphore" PWild (PVar "waiting") (PVar "gaveUp"))) (ETuple (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting"))) (EApp (EApp (EVar "count") (EVar "isEventSet")) (EApp (EVar "toList") (EUnOp "!" (EVar "waiting")))) (EUnOp "!" (EVar "gaveUp"))))
(DTypeSig false "queuedFor" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Async.Event") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "queuedFor" ((PVar "sem") (PVar "stop") (PCon "True")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit))))))
(DFunDef false "queuedFor" ((PVar "sem") PWild (PCon "False")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit))))
(DTypeSig false "lineAround" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lineAround" ((PVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "hold")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "queued") (PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "queuedFor") (EVar "sem")) (EVar "stop")) (EApp (EApp (EVar "elem") (EVar "k")) (EVar "cut")))))))) (EApp (EVar "Done") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineState") (EVar "sem"))))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "hold"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineState") (EVar "sem"))))) (ELam ((PVar "after")) (EApp (EVar "Done") (ETuple (EVar "before") (EVar "after"))))))))))))))))))))))))))))))))
(DTest false "a semaphore counts the tasks that gave up in its line, and forgets each as it passes it over" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EVar "run") (EApp (EVar "lineAround") (EListLit (ELit (LInt 2)))))))
(DTest false "a semaphore's count of the tasks that gave up starts again when the line is rebuilt" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EVar "run") (EApp (EVar "lineAround") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "withPermit answers the value of its task, in input order under concurrent" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "semRun") (ELit (LInt 2))) (ELit (LInt 6))))))
(DData Private "Visits" () ((variant "Visits" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DTypeSig false "arriving" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))
(DFunDef false "arriving" ((PVar "sem") (PVar "arrived") (PVar "entered") (PVar "delay") (PVar "hold") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "$setRef") (EVar "arrived")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "arrived"))))))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "entered"))))))) (ELam (PWild) (EApp (EVar "yieldTimes") (EVar "hold"))))))))))
(DTypeSig false "visitsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Visits")))
(DFunDef false "visitsOf" ((PVar "specs")) (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "entered") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "arrivingSpec") (EVar "sem")) (EVar "arrived")) (EVar "entered")) (EVar "s")))) (EVar "specs"))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Unit"))))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "Visits") (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "entered")))))))
(DTypeSig false "arrivingSpec" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "arrivingSpec" ((PVar "sem") (PVar "arrived") (PVar "entered") (PTuple (PVar "k") (PVar "delay") (PVar "hold"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "arriving") (EVar "sem")) (EVar "arrived")) (EVar "entered")) (EVar "delay")) (EVar "hold")) (EVar "k")))
(DTypeSig false "enteredOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "enteredOrder" ((PVar "specs")) (EMatch (EApp (EVar "visitsOf") (EVar "specs")) (arm (PCon "Visits" PWild (PVar "entered")) () (EVar "entered"))))
(DTest false "tasks that wait for one permit enter in the order they began to wait" (EBlock (DoLet false false (PCon "Visits" (PVar "arrived") (PVar "entered")) (EApp (EVar "visitsOf") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "length") (EVar "arrived"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "arrived")) (EApp (EApp (EVar "expectEqual") (EVar "arrived")) (EVar "entered")))))))
(DTest false "a task arriving when a permit is given back does not enter before the task already waiting" (EBlock (DoLet false false (PVar "orders") (EApp (EApp (EVar "map") (ELam ((PVar "late")) (EApp (EVar "enteredOrder") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 5))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 3))) (ETuple (ELit (LInt 2)) (EVar "late") (ELit (LInt 3))))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 30)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam (PWild) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "orders"))) (EVar "orders")))))
(DTest false "a permit count of 0 or less behaves as one permit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 0))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (EUnOp "-" (ELit (LInt 3)))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "semRun") (ELit (LInt 0))) (ELit (LInt 5))))))))
(DTypeSig false "pickSemaphore" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Semaphore") (TyFun (TyCon "Int") (TyCon "Semaphore")))))
(DFunDef false "pickSemaphore" ((PVar "a") (PVar "b") (PVar "j")) (EIf (EApp (EVar "isEven") (EVar "j")) (EVar "a") (EVar "b")))
(DTest false "two semaphores do not share permits" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (ELam ((PVar "sems") (PVar "j")) (EApp (EApp (EVar "withPermit") (EApp (EApp (EApp (EVar "pickSemaphore") (EApp (EVar "fst") (EVar "sems"))) (EApp (EVar "snd") (EVar "sems"))) (EVar "j"))) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "a")) (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "b")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (EApp (EVar "work") (ETuple (EVar "a") (EVar "b")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)) (EVar "values")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "peak"))))))))
(DTest false "one Async value that makes a semaphore behaves the same each time it runs" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 2)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))))) (DoLet false false (PVar "first") (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EListLit))) (DoLet false false (PVar "second") (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")))))
(DData Private "Tracker" () ((variant "Tracker" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event")))))) ())
(DTypeSig false "awaitNeeds" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "awaitNeeds" (PWild (PList)) (EApp (EVar "Done") (ELit LUnit)))
(DFunDef false "awaitNeeds" ((PVar "tasks") (PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "tasks")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "awaitNeeds") (EVar "tasks")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a job needs a job that was not started"))))))
(DTypeSig false "runJob" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))))
(DFunDef false "runJob" ((PVar "sem") (PCon "Tracker" (PVar "inside") (PVar "peak") (PVar "events")) (PVar "tasks") (PVar "job") (PVar "needs")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "awaitNeeds") (EVar "tasks")) (EVar "needs"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "job"))))))
(DTypeSig false "startJobs" (TyFun (TyCon "Scope") (TyFun (TyCon "Semaphore") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int")))))))))
(DFunDef false "startJobs" ((PVar "owner") (PVar "sem") (PVar "tracker") (PVar "jobs0")) (ELetGroup ((lgb "go" (clause ((PVar "tasks") (PList)) (EApp (EVar "Done") (EVar "tasks"))) (clause ((PVar "tasks") (PCons (PTuple (PVar "job") (PVar "needs")) (PVar "rest"))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "runJob") (EVar "sem")) (EVar "tracker")) (EVar "tasks")) (EVar "job")) (EVar "needs")))) (ELam ((PVar "t")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "job")) (EVar "t")) (EVar "tasks"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "M.fromList") (EListLit))) (EVar "jobs0"))))
(DTypeSig false "runJobs" (TyFun (TyCon "Scope") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "runJobs" ((PVar "owner") (PVar "tracker") (PVar "jobs") (PVar "sem")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "startJobs") (EVar "owner")) (EVar "sem")) (EVar "tracker")) (EVar "jobs"))) (ELam ((PVar "tasks")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EApp (EApp (EVar "awaitJob") (EVar "tasks")) (EApp (EVar "fst") (EVar "j"))))) (EVar "jobs"))))))
(DTypeSig false "jobRun" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "jobRun" ((PVar "permits") (PVar "jobs")) (EBlock (DoLet false false (PVar "tracker") (EApp (EApp (EApp (EVar "Tracker") (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (EVar "permits"))) (EApp (EApp (EApp (EVar "runJobs") (EVar "owner")) (EVar "tracker")) (EVar "jobs"))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EVar "values") (EApp (EVar "trackerPeak") (EVar "tracker")) (EApp (EVar "reverse") (EApp (EVar "trackerEvents") (EVar "tracker")))))))
(DTypeSig false "awaitJob" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "awaitJob" ((PVar "tasks") (PVar "job")) (EMatch (EApp (EApp (EVar "M.get") (EVar "job")) (EVar "tasks")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "await") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a job was not started"))))))
(DTypeSig false "trackerPeak" (TyFun (TyCon "Tracker") (TyCon "Int")))
(DFunDef false "trackerPeak" ((PCon "Tracker" PWild (PVar "peak") PWild)) (EUnOp "!" (EVar "peak")))
(DTypeSig false "trackerEvents" (TyFun (TyCon "Tracker") (TyApp (TyCon "List") (TyCon "Event"))))
(DFunDef false "trackerEvents" ((PCon "Tracker" PWild PWild (PVar "events"))) (EUnOp "!" (EVar "events")))
(DTypeSig false "finishedBeforeStart" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "finishedBeforeStart" ((PVar "events") (PVar "need") (PVar "job")) (EMatch (ETuple (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "Event") (EVar "End")) (EVar "need"))))) (EVar "events")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "job"))))) (EVar "events"))) (arm (PTuple (PCon "Some" (PVar "done")) (PCon "Some" (PVar "began"))) () (EBinOp "<" (EVar "done") (EVar "began"))) (arm PWild () (EVar "False"))))
(DTypeSig false "unmetNeeds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unmetNeeds" ((PVar "jobs") (PVar "events")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "j")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "fst") (EVar "j"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "finishedBeforeStart") (EVar "events")) (EVar "n")) (EApp (EVar "fst") (EVar "j")))))) (EApp (EVar "snd") (EVar "j")))))) (EVar "jobs")))
(DTypeSig false "diamond" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "diamond" () (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))
(DTypeSig false "chain" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "chain" () (EBinOp "::" (ETuple (ELit (LInt 0)) (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EListLit (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true))))
(DTest false "a diamond of jobs that wait for each other finishes with two permits" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))
(DTest false "a diamond of jobs runs every job once" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))))
(DTest false "a diamond of jobs never has more than its two permits inside, and uses both" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "peakOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))
(DTest false "a diamond of jobs runs no job before the jobs it needs have finished" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "unmetNeeds") (EVar "diamond")) (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond"))))))
(DTest false "a chain of 50 jobs that wait for each other finishes with two permits" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) true)) (EApp (EVar "valuesOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))
(DTest false "a chain of 50 jobs runs every job once" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))))
(DTest false "a chain of 50 jobs never has more than two inside" (EApp (EApp (EVar "expectAtMost") (ELit (LInt 2))) (EApp (EVar "peakOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))
(DTest false "a chain of 50 jobs runs no job before the job it needs has finished" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "unmetNeeds") (EVar "chain")) (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain"))))))
(DTest false "500 tasks that each yield inside one of 8 permits answer their values in input order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k"))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 499)) true))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 499)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DProp false "withPermit of finished tasks answers the values of the list for any permit count from -2 to 10" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "-" (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (EVar "n"))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (EVar "x"))))) (EVar "xs")))))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EVar "prog")) (EVar "xs")))))
(DTest false "a read and a write in separate steps may have another task between them, in one step not" (EBlock (DoLet false false (PVar "manySteps") (ELam ((PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "cell"))))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "deferPure") (ELit (LInt 1)))) (ELam ((PVar "one")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "deferPure") (EBinOp "-" (EVar "one") (ELit (LInt 1))))) (ELam ((PVar "more")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EBinOp "+" (EVar "before") (EVar "one")) (EVar "more"))))))))))))) (DoLet false false (PVar "oneStep") (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EUnOp "!" (EVar "cell")) (ELit (LInt 1)))))))) (DoLet false false (PVar "after") (ELam ((PVar "bump")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "concurrent") (EListLit (EApp (EVar "bump") (EVar "cell")) (EApp (EVar "bump") (EVar "cell")))))) (DoExpr (EUnOp "!" (EVar "cell")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (EApp (EVar "after") (EVar "manySteps")) (EApp (EVar "after") (EVar "oneStep")))))))
(DTest false "a line before the first step of a defer block runs when the task is built" (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (ELit (LInt 1)))) (DoLet false false (PVar "read") (ELam ((PVar "c")) (ELet false (PVar "before") (EUnOp "!" (EVar "c")) (EApp (EVar "deferPure") (EVar "before"))))) (DoLet false false (PVar "task") (EApp (EVar "read") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "run") (EVar "task"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" true) (mem "Poller" true) (mem "Scheduler" true) (mem "Semaphore" true) (mem "Step" true) (mem "Task" false) (mem "Wait" true) (mem "await" false) (mem "awaitAny" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "drive" false) (mem "endWatching" false) (mem "freeCtx" false) (mem "isEventSet" false) (mem "liftIO" false) (mem "newEvent" false) (mem "newScheduler" false) (mem "newSemaphore" false) (mem "run" false) (mem "setEventInPlace" false) (mem "sleep" false) (mem "steps" false) (mem "until" false) (mem "waitAt" false) (mem "waitEvent" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseAlias ("async") "Async"))
(DUse false (UseGroup ("array") ((mem "fromList" false))))
(DUse false (UseAlias ("deque") "D"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("list") ((mem "findIndex" false) (mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "expiredNow reads the clock without yielding" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTest false "expiredNow does not expire the deadline that never passes" (EApp (EVar "expectFalse") (EApp (EVar "Deadline.expiredNow") (EVar "Deadline.never"))))
(DTypeSig false "silent" (TyApp (TyCon "Poller") (TyVar "e")))
(DFunDef false "silent" () (EApp (EApp (EVar "Poller") (ELam (PWild PWild PWild) (EApp (EVar "Ok") (EApp (EVar "fromList") (EListLit (ELit (LInt 1))))))) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "glances" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "glances" (PWild (PLit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)))
(DFunDef false "glances" ((PVar "past") (PVar "n")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "awaitAny") (EListLit (EApp (EApp (EVar "WaitRead") (ELit (LInt 0))) (EVar "silent")) (EApp (EVar "waitAt") (EVar "past"))))) (ELam (PWild) (EApp (EApp (EVar "glances") (EVar "past")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTest false "waits on a descriptor that all end by a deadline do not pile up for the poller" (EBlock (DoLet false false (PVar "sched") (EApp (EVar "newScheduler") (EApp (EApp (EApp (EVar "steps") (EApp (EApp (EVar "glances") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 1000)))) (EApp (EVar "freeCtx") (ELit LUnit))) (ELam (PWild) (EVar "Stop"))))) (DoExpr (EApp (EApp (EVar "drive") (EVar "sched")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "endWatching") (EVar "sched"))) (DoExpr (EApp (EApp (EVar "expectAtMost") (ELit (LInt 70))) (EApp (EMethodRef "length") (EUnOp "!" (EFieldAccess (EVar "sched") "changes")))))))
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
(DFunDef false "enter" ((PVar "inside") (PVar "peak") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (EApp (EApp (EMethodRef "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "k")) (EUnOp "!" (EVar "events")))))))
(DTypeSig false "leave" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "leave" ((PVar "inside") (PVar "events") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EBinOp "::" (EApp (EApp (EVar "Event") (EVar "End")) (EVar "k")) (EUnOp "!" (EVar "events"))))) (DoExpr (EVar "k"))))
(DTypeSig false "poolRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "poolRun" ((PVar "limit") (PVar "n")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "k")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))) (DoLet false false (PVar "values") (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks")))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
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
(DTest false "concurrentAtMost answers values in input order when the tasks finish in reverse" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 5))) (EVar "tasks")))))))
(DTest false "concurrentAtMost answers values in input order when a limited pool finishes them out of order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "-" (ELit (LInt 5)) (EVar "k")))) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 4)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EVar "tasks")))))))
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
(DTest false "the empty list answers the empty list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit)))))
(DTest false "one task answers its value" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 3))) (EListLit (EApp (EVar "Done") (ELit (LInt 7))))))))
(DTest false "a task that finishes at once does not hold up the rest" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 1))) (EListLit (EApp (EVar "Done") (ELit (LInt 1))) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (ELit (LInt 2))))) (EApp (EVar "Done") (ELit (LInt 3))))))))
(DTest false "the same pool value run twice answers the same values" (EBlock (DoLet false false (PVar "pool") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 2))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (EVar "k"))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "run") (EVar "pool"))) (EApp (EVar "run") (EVar "pool"))))))
(DTest false "1,000 tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k")))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 999)) true)) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))))))
(DTest false "a pooled run agrees with concurrent" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EVar "k") (ELit (LInt 3))))) (ELam (PWild) (EApp (EVar "Done") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 9)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "run") (EApp (EVar "concurrent") (EVar "tasks")))) (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 4))) (EVar "tasks")))))))
(DProp false "concurrentAtMost of finished tasks answers the values of the list for any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EVar "Done") (EVar "x")))) (EVar "xs")))) (EVar "xs")))))
(DProp false "concurrentAtMost keeps input order for tasks of uneven length under any limit" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "limit") (EBinOp "-" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "x")) (ELit (LInt 4))))) (ELam (PWild) (EApp (EVar "Done") (EVar "x")))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EApp (EApp (EVar "concurrentAtMost") (EVar "limit")) (EVar "tasks"))) (EVar "xs")))))
(DTypeSig false "semRun" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "semRun" ((PVar "n") (PVar "k")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (EVar "n"))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "k") (ELit (LInt 1))) true))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EVar "values") (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events")))))))
(DTest false "with one permit at most one task is inside at once" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 1))) (ELit (LInt 6))))))
(DTest false "with three permits and eight tasks, three are inside at once and no more" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 3))) (ELit (LInt 8))))))
(DTest false "with more permits than tasks every task is inside together" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 10))) (ELit (LInt 4))))))
(DTypeSig false "lineLength" (TyFun (TyCon "Semaphore") (TyCon "Int")))
(DFunDef false "lineLength" ((PCon "Semaphore" PWild (PVar "waiting") PWild)) (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting"))))
(DTypeSig false "lineAfterCancel" (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyCon "Int")))
(DFunDef false "lineAfterCancel" () (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "hold")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "queued") PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit)))))))) (EApp (EVar "Done") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold")))))))))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineLength") (EVar "sem"))))) (ELam ((PVar "left")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "hold"))))) (ELam (PWild) (EApp (EVar "Done") (EVar "left")))))))))))))))))))))
(DTest false "a semaphore's line drops the tasks that were cancelled while they waited for a permit" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "run") (EVar "lineAfterCancel"))))
(DTypeSig false "lineState" (TyFun (TyCon "Semaphore") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineState" ((PCon "Semaphore" PWild (PVar "waiting") (PVar "gaveUp"))) (ETuple (EApp (EVar "D.size") (EUnOp "!" (EVar "waiting"))) (EApp (EApp (EDictApp "count") (EVar "isEventSet")) (EApp (EMethodRef "toList") (EUnOp "!" (EVar "waiting")))) (EUnOp "!" (EVar "gaveUp"))))
(DTypeSig false "queuedFor" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Async.Event") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))))
(DFunDef false "queuedFor" ((PVar "sem") (PVar "stop") (PCon "True")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit))))))
(DFunDef false "queuedFor" ((PVar "sem") PWild (PCon "False")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (ELit LUnit))))
(DTypeSig false "lineAround" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lineAround" ((PVar "cut")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "hold")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "awaitAny") (EListLit (EApp (EVar "waitEvent") (EVar "hold"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "yield")) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "queued") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "queued")) (ELam (PWild) (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EApp (EVar "queuedFor") (EVar "sem")) (EVar "stop")) (EApp (EApp (EDictApp "elem") (EVar "k")) (EVar "cut")))))))) (EApp (EVar "Done") (ELit LUnit))) (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 4)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineState") (EVar "sem"))))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "hold"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "yieldTimes") (ELit (LInt 40)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "lineState") (EVar "sem"))))) (ELam ((PVar "after")) (EApp (EVar "Done") (ETuple (EVar "before") (EVar "after"))))))))))))))))))))))))))))))))
(DTest false "a semaphore counts the tasks that gave up in its line, and forgets each as it passes it over" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EVar "run") (EApp (EVar "lineAround") (EListLit (ELit (LInt 2)))))))
(DTest false "a semaphore's count of the tasks that gave up starts again when the line is rebuilt" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EVar "run") (EApp (EVar "lineAround") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "withPermit answers the value of its task, in input order under concurrent" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "semRun") (ELit (LInt 2))) (ELit (LInt 6))))))
(DData Private "Visits" () ((variant "Visits" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DTypeSig false "arriving" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))))
(DFunDef false "arriving" ((PVar "sem") (PVar "arrived") (PVar "entered") (PVar "delay") (PVar "hold") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldTimes") (EVar "delay"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "$setRef") (EVar "arrived")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "arrived"))))))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "entered"))))))) (ELam (PWild) (EApp (EVar "yieldTimes") (EVar "hold"))))))))))
(DTypeSig false "visitsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Visits")))
(DFunDef false "visitsOf" ((PVar "specs")) (EBlock (DoLet false false (PVar "arrived") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "entered") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EVar "arrivingSpec") (EVar "sem")) (EVar "arrived")) (EVar "entered")) (EVar "s")))) (EVar "specs"))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Unit"))))) (DoLet false false PWild (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "Visits") (EApp (EVar "reverse") (EUnOp "!" (EVar "arrived")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "entered")))))))
(DTypeSig false "arrivingSpec" (TyFun (TyCon "Semaphore") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))))
(DFunDef false "arrivingSpec" ((PVar "sem") (PVar "arrived") (PVar "entered") (PTuple (PVar "k") (PVar "delay") (PVar "hold"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "arriving") (EVar "sem")) (EVar "arrived")) (EVar "entered")) (EVar "delay")) (EVar "hold")) (EVar "k")))
(DTypeSig false "enteredOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "enteredOrder" ((PVar "specs")) (EMatch (EApp (EVar "visitsOf") (EVar "specs")) (arm (PCon "Visits" PWild (PVar "entered")) () (EVar "entered"))))
(DTest false "tasks that wait for one permit enter in the order they began to wait" (EBlock (DoLet false false (PCon "Visits" (PVar "arrived") (PVar "entered")) (EApp (EVar "visitsOf") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EMethodRef "length") (EVar "arrived"))) (EApp (EApp (EVar "expectNotEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EVar "arrived")) (EApp (EApp (EVar "expectEqual") (EVar "arrived")) (EVar "entered")))))))
(DTest false "a task arriving when a permit is given back does not enter before the task already waiting" (EBlock (DoLet false false (PVar "orders") (EApp (EApp (EMethodRef "map") (ELam ((PVar "late")) (EApp (EVar "enteredOrder") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 5))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 3))) (ETuple (ELit (LInt 2)) (EVar "late") (ELit (LInt 3))))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 30)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "orders"))) (EVar "orders")))))
(DTest false "a permit count of 0 or less behaves as one permit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (ELit (LInt 0))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "peakOf") (EApp (EApp (EVar "semRun") (EUnOp "-" (ELit (LInt 3)))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "semRun") (ELit (LInt 0))) (ELit (LInt 5))))))))
(DTypeSig false "pickSemaphore" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Semaphore") (TyFun (TyCon "Int") (TyCon "Semaphore")))))
(DFunDef false "pickSemaphore" ((PVar "a") (PVar "b") (PVar "j")) (EIf (EApp (EVar "isEven") (EVar "j")) (EVar "a") (EVar "b")))
(DTest false "two semaphores do not share permits" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "work") (ELam ((PVar "sems") (PVar "j")) (EApp (EApp (EVar "withPermit") (EApp (EApp (EApp (EVar "pickSemaphore") (EApp (EVar "fst") (EVar "sems"))) (EApp (EVar "snd") (EVar "sems"))) (EVar "j"))) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "a")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 1)))) (ELam ((PVar "b")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (EApp (EVar "work") (ETuple (EVar "a") (EVar "b")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true))))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)) (EVar "values")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "peak"))))))))
(DTest false "one Async value that makes a semaphore behaves the same each time it runs" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "events") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "prog") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 2)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "j"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))))) (DoLet false false (PVar "first") (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "events")) (EListLit))) (DoLet false false (PVar "second") (ETuple (EApp (EVar "run") (EVar "prog")) (EUnOp "!" (EVar "peak")) (EApp (EVar "reverse") (EUnOp "!" (EVar "events"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")))))
(DData Private "Tracker" () ((variant "Tracker" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Event")))))) ())
(DTypeSig false "awaitNeeds" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "awaitNeeds" (PWild (PList)) (EApp (EVar "Done") (ELit LUnit)))
(DFunDef false "awaitNeeds" ((PVar "tasks") (PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "tasks")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "t"))) (ELam (PWild) (EApp (EApp (EVar "awaitNeeds") (EVar "tasks")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a job needs a job that was not started"))))))
(DTypeSig false "runJob" (TyFun (TyCon "Semaphore") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))))
(DFunDef false "runJob" ((PVar "sem") (PCon "Tracker" (PVar "inside") (PVar "peak") (PVar "events")) (PVar "tasks") (PVar "job") (PVar "needs")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "awaitNeeds") (EVar "tasks")) (EVar "needs"))) (ELam (PWild) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EApp (EVar "tracked") (EVar "inside")) (EVar "peak")) (EVar "events")) (EVar "job"))))))
(DTypeSig false "startJobs" (TyFun (TyCon "Scope") (TyFun (TyCon "Semaphore") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int")))))))))
(DFunDef false "startJobs" ((PVar "owner") (PVar "sem") (PVar "tracker") (PVar "jobs0")) (ELetGroup ((lgb "go" (clause ((PVar "tasks") (PList)) (EApp (EVar "Done") (EVar "tasks"))) (clause ((PVar "tasks") (PCons (PTuple (PVar "job") (PVar "needs")) (PVar "rest"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "runJob") (EVar "sem")) (EVar "tracker")) (EVar "tasks")) (EVar "job")) (EVar "needs")))) (ELam ((PVar "t")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "job")) (EVar "t")) (EVar "tasks"))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EApp (EVar "M.fromList") (EListLit))) (EVar "jobs0"))))
(DTypeSig false "runJobs" (TyFun (TyCon "Scope") (TyFun (TyCon "Tracker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Semaphore") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "runJobs" ((PVar "owner") (PVar "tracker") (PVar "jobs") (PVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "startJobs") (EVar "owner")) (EVar "sem")) (EVar "tracker")) (EVar "jobs"))) (ELam ((PVar "tasks")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EApp (EApp (EVar "awaitJob") (EVar "tasks")) (EApp (EVar "fst") (EVar "j"))))) (EVar "jobs"))))))
(DTypeSig false "jobRun" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Event"))))))
(DFunDef false "jobRun" ((PVar "permits") (PVar "jobs")) (EBlock (DoLet false false (PVar "tracker") (EApp (EApp (EApp (EVar "Tracker") (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit)))) (DoLet false false (PVar "prog") (EAnnot (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (EVar "permits"))) (EApp (EApp (EApp (EVar "runJobs") (EVar "owner")) (EVar "tracker")) (EVar "jobs"))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "values") (EApp (EVar "run") (EVar "prog"))) (DoExpr (ETuple (EVar "values") (EApp (EVar "trackerPeak") (EVar "tracker")) (EApp (EVar "reverse") (EApp (EVar "trackerEvents") (EVar "tracker")))))))
(DTypeSig false "awaitJob" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyApp (TyCon "Task") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int")))))
(DFunDef false "awaitJob" ((PVar "tasks") (PVar "job")) (EMatch (EApp (EApp (EVar "M.get") (EVar "job")) (EVar "tasks")) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "await") (EVar "t"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a job was not started"))))))
(DTypeSig false "trackerPeak" (TyFun (TyCon "Tracker") (TyCon "Int")))
(DFunDef false "trackerPeak" ((PCon "Tracker" PWild (PVar "peak") PWild)) (EUnOp "!" (EVar "peak")))
(DTypeSig false "trackerEvents" (TyFun (TyCon "Tracker") (TyApp (TyCon "List") (TyCon "Event"))))
(DFunDef false "trackerEvents" ((PCon "Tracker" PWild PWild (PVar "events"))) (EUnOp "!" (EVar "events")))
(DTypeSig false "finishedBeforeStart" (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "finishedBeforeStart" ((PVar "events") (PVar "need") (PVar "job")) (EMatch (ETuple (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "Event") (EVar "End")) (EVar "need"))))) (EVar "events")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "Event") (EVar "Begin")) (EVar "job"))))) (EVar "events"))) (arm (PTuple (PCon "Some" (PVar "done")) (PCon "Some" (PVar "began"))) () (EBinOp "<" (EVar "done") (EVar "began"))) (arm PWild () (EVar "False"))))
(DTypeSig false "unmetNeeds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyCon "Event")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "unmetNeeds" ((PVar "jobs") (PVar "events")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "j")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "fst") (EVar "j"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "finishedBeforeStart") (EVar "events")) (EVar "n")) (EApp (EVar "fst") (EVar "j")))))) (EApp (EVar "snd") (EVar "j")))))) (EVar "jobs")))
(DTypeSig false "diamond" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "diamond" () (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))
(DTypeSig false "chain" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "chain" () (EBinOp "::" (ETuple (ELit (LInt 0)) (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EListLit (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true))))
(DTest false "a diamond of jobs that wait for each other finishes with two permits" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "valuesOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))
(DTest false "a diamond of jobs runs every job once" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sort") (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))))
(DTest false "a diamond of jobs never has more than its two permits inside, and uses both" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "peakOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond")))))
(DTest false "a diamond of jobs runs no job before the jobs it needs have finished" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "unmetNeeds") (EVar "diamond")) (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "diamond"))))))
(DTest false "a chain of 50 jobs that wait for each other finishes with two permits" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) true)) (EApp (EVar "valuesOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))
(DTest false "a chain of 50 jobs runs every job once" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EApp (EVar "startedIn") (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))))
(DTest false "a chain of 50 jobs never has more than two inside" (EApp (EApp (EVar "expectAtMost") (ELit (LInt 2))) (EApp (EVar "peakOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain")))))
(DTest false "a chain of 50 jobs runs no job before the job it needs has finished" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "unmetNeeds") (EVar "chain")) (EApp (EVar "eventsOf") (EApp (EApp (EVar "jobRun") (ELit (LInt 2))) (EVar "chain"))))))
(DTest false "500 tasks that each yield inside one of 8 permits answer their values in input order" (EBlock (DoLet false false (PVar "prog") (EAnnot (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "Done") (EVar "k"))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 499)) true))))) (TyApp (TyApp (TyCon "Async") (TyRow () None)) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 499)) true)) (EApp (EVar "run") (EVar "prog"))))))
(DProp false "withPermit of finished tasks answers the values of the list for any permit count from -2 to 10" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "-" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 13))) (ELit (LInt 2)))) (DoLet false false (PVar "prog") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (EVar "n"))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "Done") (EVar "x"))))) (EVar "xs")))))) (DoExpr (EBinOp "==" (EApp (EVar "run") (EVar "prog")) (EVar "xs")))))
(DTest false "a read and a write in separate steps may have another task between them, in one step not" (EBlock (DoLet false false (PVar "manySteps") (ELam ((PVar "cell")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "cell"))))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.deferThen") (EApp (EMethodRef "deferPure") (ELit (LInt 1)))) (ELam ((PVar "one")) (EApp (EApp (EVar "$core.deferThen") (EApp (EMethodRef "deferPure") (EBinOp "-" (EVar "one") (ELit (LInt 1))))) (ELam ((PVar "more")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EBinOp "+" (EVar "before") (EVar "one")) (EVar "more"))))))))))))) (DoLet false false (PVar "oneStep") (ELam ((PVar "cell")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EUnOp "!" (EVar "cell")) (ELit (LInt 1)))))))) (DoLet false false (PVar "after") (ELam ((PVar "bump")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EVar "run") (EApp (EVar "concurrent") (EListLit (EApp (EVar "bump") (EVar "cell")) (EApp (EVar "bump") (EVar "cell")))))) (DoExpr (EUnOp "!" (EVar "cell")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (EApp (EVar "after") (EVar "manySteps")) (EApp (EVar "after") (EVar "oneStep")))))))
(DTest false "a line before the first step of a defer block runs when the task is built" (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (ELit (LInt 1)))) (DoLet false false (PVar "read") (ELam ((PVar "c")) (ELet false (PVar "before") (EUnOp "!" (EVar "c")) (EApp (EMethodRef "deferPure") (EVar "before"))))) (DoLet false false (PVar "task") (EApp (EVar "read") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "run") (EVar "task"))))))
