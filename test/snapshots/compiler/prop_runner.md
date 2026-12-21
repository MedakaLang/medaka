# META
source_lines=1877
stages=DESUGAR,MARK
# SOURCE
-- Self-hosted property-test runner.
--
-- For each `prop "name" (x : T) (y : U) … = body` declaration: generate random
-- inputs for each parameter (structurally, from the type), evaluate the body in
-- an environment extended with those bindings, and check it returns True for
-- max_tests draws.  On the first failing draw, greedily shrink the
-- counterexample and report it.
--
-- Generation draws from the shared structural RNG policy, seeded by
-- `--seed`/`seedPropRng` and isolated from the program under test — it does
-- NOT go through eval.mdk's `randomInt`/`randomBool` externs, which use a
-- separate SplitMix64 generator for the program's own `random*` calls.  A
-- Structural draws and structural shrink candidates use the same policy as the
-- native property probe. Custom Arbitrary methods remain program code and may
-- consume their own program RNG state.

import frontend.ast.{
  Decl(..),
  Expr,
  PropParam(..),
  Ty(..),
}
import eval.eval.{
  Value(..), EvalEnv(..), EnvFrame(..), apply, eval, extendEnv, envFrameCells,
  force, lookupEnv, lookupRuntimeBinding, ppValue, readOutput,
  recordCreateValue, resetOutput
}
import tools.doctest.{printedUnder}
import types.program_facts.{ProgramFacts}
import support.util.{joinWith, listLen, lookupAssoc, isEmptyL, startsWith}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import tools.prop_plan.{
  deleteEach,
  prepend,
  prependBefore,
  PlanEnv(..),
  PlanError,
  PlanModule(..),
  TypeKey(..),
  GenPlan(..),
  CustomPlan(..),
  PlanDef(..),
  PlanCtor(..),
  PlanVisibility(..),
  planFor,
  planErrorText,
  planDef,
  instantiateCtor,
  buildPlanEnv,
  buildPlanEnvModules,
  listLengthBound,
  ctorWeights,
  optionWeights,
  resultWeights,
  intMin,
  intMax,
  structuralRngSeed,
  structuralRngAdvance,
  structuralRngMix,
  structuralRngRange,
  structuralRngChoose,
  customPlansReachable,
  ShrinkAction(..),
  shrinkActions,
  IntShrinkStep(..),
  intShrinkSteps,
}

-- `medaka test --filter <substring>`: does `needle` occur anywhere in
-- `haystack`? Same tiny definition as `test_cmd.mdk`'s copy — not shared via
-- support/util.mdk to keep this slice's snapshot bless scoped to the files it
-- names.
substringMatch : String -> String -> Bool
substringMatch needle haystack = isSome (stringIndexOf needle haystack)

-- ── RNG wrappers (call the eval externs through tiny Medaka shims) ───────────
-- The externs are bound by name in the eval frame, but prop_runner runs OUTSIDE
-- the evaluated program — so we re-implement the same LCG draws here over a
-- PRIVATE ref (`propRngStateRef`), NOT `eval.mdk`'s `rngStateRef`.
--
-- `rngStateRef` is the SAME ref the evaluated program's own
-- `randomInt`/`randomBool` externs draw from — sharing it here would mean
-- `medaka test --seed <n>` perturbs the interpreter's supposedly-independent
-- random draws for a program under test, which contradicts the settled "the
-- interpreter is a pure deterministic oracle" decision (a --seed run of one
-- prop must not change what a DIFFERENT prop or the program itself draws).
-- Same initial value (123456789) as `rngStateRef`, so an UNSEEDED run is
-- byte-identical to before this split whenever the program under test makes no
-- random draws of its own (the overwhelming majority of props) — this is a
-- behavior-preserving refactor except for the exact perturbation case it closes.
propRngStateRef : Ref Int
propRngStateRef = Ref 123456789

propSeedRef : Ref Int
propSeedRef = Ref 123456789

-- Custom Arbitrary implementations run program code and may call random*. Keep
-- their full SplitMix64 state separate from both the law body and this runner's
-- structural LCG. A `(hi, lo)` pair is the evaluator representation of U64.
customRngStateRef : Ref (Int, Int)
customRngStateRef = Ref (0, 0)

customRngReadyRef : Ref Bool
customRngReadyRef = Ref False

customSeedRef : Ref Int
customSeedRef = Ref 123456789

-- `--seed <n>`: reseed the prop runner's own RNG before running. Never touches
-- `rngStateRef`. The shared policy reduces the draw state into its safe
-- 31-bit range; replay metadata retains the original integer seed.
export
seedPropRng : Int -> Unit
seedPropRng n =
  let normalized = structuralRngSeed n
  propRngStateRef := normalized
  propSeedRef := n
  customSeedRef := normalized
  customRngReadyRef := False

beginCustomPropStream : Int -> Unit
beginCustomPropStream seed =
  customSeedRef := seed
  customRngReadyRef := False

export
propSeedValue : Unit -> Int
propSeedValue _ = !propSeedRef

rngNextLocal : Unit -> Int
rngNextLocal _ =
  let s = structuralRngAdvance !propRngStateRef
  propRngStateRef := s
  structuralRngMix s

randIntRange : Int -> Int -> Int
randIntRange lo hi = structuralRngRange (rngNextLocal ()) lo hi

-- Exported so a distribution regression test can seed the runner's private
-- RNG (`seedPropRng`) and draw a raw sequence directly, without going through
-- a `prop`'s randomized-length `List Bool` generation.
randBoolL : Unit -> Bool
randBoolL _ = structuralRngChoose (rngNextLocal ()) 2 == 1

-- ── what a draw may consult ─────────────────────────────────────────────────
-- The shared PlanEnv makes every structural and capability decision. GenEnv
-- maps a selected custom carrier to compiler-typed helper bindings.
public export data PropHelper = PropHelper String String String
export data GenEnv = GenEnv PlanEnv (OrdMap PropHelper)
export
buildGenEnv : List Decl -> List Decl -> GenEnv
buildGenEnv _ allDecls = GenEnv (buildPlanEnv allDecls) omEmpty

buildGenEnvWithPlan : List Decl -> PlanEnv -> GenEnv
buildGenEnvWithPlan _ planEnv = GenEnv planEnv omEmpty

export
buildGenEnvWithHelpers : List Decl -> PlanEnv -> List PropHelper -> GenEnv
buildGenEnvWithHelpers _ planEnv helpers =
  GenEnv planEnv (helperMap helpers omEmpty)

helperMap : List PropHelper -> OrdMap PropHelper -> OrdMap PropHelper
helperMap [] acc = acc
helperMap ((helper@(PropHelper word _ _)) :: rest) acc =
  helperMap rest (omInsert word helper acc)

genFloat : Unit -> <e> Value e
genFloat _ =
  let r = structuralRngChoose (rngNextLocal ()) 2000001
  VFloat (intToFloat r * (1.0 / 1000000.0) - 1.0)

genCharStr : Unit -> String
genCharStr _ =
  match charFromCode (32 + structuralRngChoose (rngNextLocal ()) 95)
    Some c => charToStr c
    None => " "

-- random String of printable ASCII, length 0..10
genString : Unit -> String
genString _ = stringConcat (genStringGo (randIntRange 0 10))

genStringGo : Int -> List String
genStringGo 0 = []
genStringGo n = genCharStr () :: genStringGo (n - 1)

shrinkInt : Int -> List (Value e)
shrinkInt 0 = []
shrinkInt n = map (step => VInt (intShrinkCandidate n step)) intShrinkSteps

intShrinkCandidate : Int -> IntShrinkStep -> Int
intShrinkCandidate _ IntToZero = 0
intShrinkCandidate n IntHalf = n / 2
intShrinkCandidate n IntTowardZero = n + (if n > 0 then -1 else 1)

-- ── prop evaluation ──────────────────────────────────────────────────────────
-- evalEnv is the program's binding environment (List (String, Value)); each
-- prop body is evaluated in a frame extending it with the generated inputs.

checkProp : EvalEnv (Value e) -> Expr -> List (String, Value e) -> <e> Bool
checkProp rootEnv body inputs =
  let env = extendEnv rootEnv inputs
  match force (eval env body)
    VBool b => b
    _ => False

-- ── one prop run ─────────────────────────────────────────────────────────────

-- parameterized over the value type (v := Value e) — see the kind-inference
-- note on eval.mdk's `Value`
-- `PropFailed run shrunk fuelExhausted` — `fuelExhausted` is #1307's shrink
-- fuel cap firing: True means shrinkLoopFuel hit the cap before a shrink arm
-- returned None on its own, so `shrunk` may not be minimal and (per the
-- issue's own severity rule: loud->silent is a regression) that must be
-- reported on the same channel as the counterexample, not swallowed.
public export data PropOutcome v =
  | PropPassed
  | PropFailed Int (List (String, v)) Bool

-- #2293/#2295 (a): every prop's output now carries `file:line` — the same
-- caller-supplied line-lookup a `test "…"` decl uses (name-matched against a
-- POSITION-preserving reparse; test_cmd.mdk's `propLineTests`), since a
-- `DProp`'s elaborated body loses its ELoc the same way a DTest's does.  `0`
-- (name not found in the lookup) omits the location rather than printing a
-- misleading `:0`.
lineOfPropName : String -> List (String, Int) -> Int
lineOfPropName name propLines = optionOr 0 (lookupAssoc name propLines)

propLocPrefix : String -> Int -> String
propLocPrefix _ 0 = ""
propLocPrefix target line = "\{target}:\{intToString line}: "

runProp : ProgramFacts ->
  GenEnv ->
  List (String, Value e) ->
  Decl ->
  Int ->
  String ->
  List (String, Int) ->
  <IO | e> Bool
runProp facts genEnv evalEnv (DProp _ name params body) maxTests target propLines =
  let line = lineOfPropName name propLines
  putStr "\{propLocPrefix target line}Testing \{escStrLocal name} ... "
  -- #2295: capture the prop's OWN RNG state at the moment it starts drawing
  -- (before any generation for this prop happens) — reseeding to this exact
  -- value via `--seed` reproduces this prop's draws byte-for-byte regardless
  -- of what ran before it, so it is the number to print on failure.
  let seedAtStart = !propRngStateRef
  let rootEnv = extendEnv (EvalEnv facts [ScanFrame []]) evalEnv
  match planPropParams (genEnvPlan genEnv) name params
    Err e =>
      putStrLn ("ERROR: " ++ planErrorText e)
      False
    Ok plans => match helperFailure genEnv rootEnv plans
      Some detail =>
        putStrLn ("ERROR: " ++ detail)
        False
      None =>
        beginCustomPropStream seedAtStart
        match findFailure genEnv rootEnv params body maxTests 1
          PropPassed =>
            putStrLn ("OK (" ++ intToString maxTests ++ " tests)")
            True
          PropFailed run shrunk fuelExhausted =>
            putStrLn
              "FAILED after \{intToString run}\{if run == 1 then " test" else " tests"}"
            let _ =
              if fuelExhausted then
                putStrLn
                  "  WARNING: shrink fuel exhausted after \{intToString shrinkFuel} steps; the counterexample below may not be minimal, and a shrink arm is probably cycling (see #1307)."
            putStrLn
              "  Seed: \{intToString seedAtStart} (rerun with: medaka test --seed \{intToString seedAtStart} --filter \{escStrLocal name} <file>)"
            putStrLn "  Counterexample:"
            printCounterexample shrunk
            False
runProp _facts _genEnv _evalEnv _decl _maxTests _target _propLines = True

findFailure : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  Expr ->
  Int ->
  Int ->
  <e> PropOutcome (Value e)
findFailure genEnv evalEnv params body maxTests run
  | run > maxTests = PropPassed
  | otherwise =
    let inputs = genInputs genEnv evalEnv params
    findFailureStep
      genEnv
      evalEnv
      params
      body
      maxTests
      run
      inputs
      (checkProp evalEnv body inputs)

findFailurePlanned : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  List GenPlan ->
  Expr ->
  Int ->
  Int ->
  <e> PropOutcome (Value e)
findFailurePlanned genEnv evalEnv params plans body maxTests run0 = go run0
  where
    go run
      | run > maxTests = PropPassed
      | otherwise =
        let inputs = genInputsPlanned genEnv evalEnv params plans
        if checkProp evalEnv body inputs then
          go (run + 1)
        else
          let (shrunk, fuelExhausted) =
            shrinkLoop genEnv evalEnv params body inputs
          PropFailed run shrunk fuelExhausted

findFailureStep : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  Expr ->
  Int ->
  Int ->
  List (String, Value e) ->
  Bool ->
  <e> PropOutcome (Value e)
findFailureStep genEnv evalEnv params body maxTests run _ True =
  findFailure genEnv evalEnv params body maxTests (run + 1)
findFailureStep genEnv evalEnv params body _ run inputs False =
  let (shrunk, fuelExhausted) = shrinkLoop genEnv evalEnv params body inputs
  PropFailed run shrunk fuelExhausted

genInputs : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  <e> List (String, Value e)
genInputs genEnv evalEnv params = go params
  where
    go [] = []
    go ((PropParam x _ _ ty) :: rest) =
      (x, genParam genEnv evalEnv ty) :: go rest

genInputsPlanned : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  List GenPlan ->
  <e> List (String, Value e)
genInputsPlanned genEnv evalEnv params0 plans0 = go params0 plans0
  where
    go [] [] = []
    go ((PropParam x _ _ _) :: rest) (plan :: plans) =
      (x, genFromPlan genEnv evalEnv 0 plan) :: go rest plans
    go _ _ = panic "property runner: prepared parameter plan mismatch"

genParam : GenEnv -> EvalEnv (Value e) -> Ty -> <e> Value e
genParam (ge@(GenEnv planEnv _)) evalEnv ty =
  match planFor planEnv "" "property parameter" ty
    Ok plan => genFromPlan ge evalEnv 0 plan
    Err e => panic (planErrorText e)

-- Interpret the same finite plan the native runner renders. Imported nominals
-- resolve through PlanEnv by TypeKey, never through a spelling-only registry.
genFromPlan : GenEnv -> EvalEnv (Value e) -> Int -> GenPlan -> <e> Value e
genFromPlan _ _ _ GInt = VInt (randIntRange intMin intMax)
genFromPlan _ _ _ GBool = VBool (randBoolL ())
genFromPlan _ _ _ GFloat = genFloat ()
genFromPlan _ _ _ GChar = VChar (genCharStr ())
genFromPlan _ _ _ GString = VString (genString ())
genFromPlan _ _ _ GUnit = VUnit
genFromPlan ge env depth (GList plan) =
  VList
    (genPlanList
      ge
      env
      depth
      plan
      (randIntRange 0 (listLengthBound (genEnvPlan ge) depth plan)))
genFromPlan ge env depth (GArray plan) =
  VArray
    (arrayFromList
      (genPlanList
        ge
        env
        depth
        plan
        (randIntRange 0 (listLengthBound (genEnvPlan ge) depth plan))))
genFromPlan ge env depth (GOption plan) =
  chooseOption ge env depth plan (optionWeights (genEnvPlan ge) depth plan)
genFromPlan ge env depth (GResult err ok) =
  chooseResult ge env depth err ok (resultWeights (genEnvPlan ge) depth err ok)
genFromPlan ge env depth (GTuple plans) =
  VTuple (map (genFromPlan ge env depth) plans)
genFromPlan ge env depth (nominal@(GNominal key _)) =
  match planDef (genEnvPlan ge) key
    Ok (PlanDef _ _ _ _ ctors) =>
      genPlannedCtor
        ge
        env
        depth
        nominal
        (choosePlanCtor ctors (ctorWeights (genEnvPlan ge) nominal depth))
    Err e => panic (planErrorText e)
genFromPlan ge env _ (custom@(GCustom _)) = drawCustomArbitrary ge env custom

genEnvPlan : GenEnv -> PlanEnv
genEnvPlan (GenEnv planEnv _) = planEnv

-- Swap the evaluated program's complete U64 RNG state around one custom draw.
-- `randomState`/`restoreRandomState` are invoked through the same evaluator
-- environment as the property, so this keeps all three engines' public RNG
-- contract rather than reaching into an interpreter-global ref.
drawCustomArbitrary : GenEnv -> EvalEnv (Value e) -> GenPlan -> <e> Value e
drawCustomArbitrary ge env custom =
  let programState = readRandomState env
  ensureCustomRandomState env
  let (hi, lo) = !customRngStateRef
  restoreRandomStateValue env (VU64 hi lo)
  let value = match customHelper ge custom
    Some (PropHelper _ genName _) =>
      force (apply (force (lookupEnv env genName)) VUnit)
    None => panic "property runner: missing selected typed custom helper"
  let customState = readRandomState env
  customRngStateRef := u64Pair customState
  restoreRandomStateValue env programState
  value

customHelper : GenEnv -> GenPlan -> Option PropHelper
customHelper (GenEnv _ helpers) (GCustom (CustomPlan _ _ word)) =
  omLookup word helpers
customHelper _ _ = None

-- Before a property starts, validate every helper the selected plans can call.
-- A caller may therefore return a normal protocol/runtime result rather than
-- entering generation and tripping an evaluator panic for an absent helper.
helperFailure : GenEnv -> EvalEnv (Value e) -> List GenPlan -> Option String
helperFailure ge env plans =
  helperFailureCustoms
    ge
    (envBindingNames env)
    (customPlansReachable (genEnvPlan ge) plans)

helperFailureCustoms : GenEnv -> OrdMap Unit -> List CustomPlan -> Option String
helperFailureCustoms ge names xs0 = go xs0
  where
    go [] = None
    go (custom :: rest) = match customHelper ge (GCustom custom)
      Some (PropHelper _ genName shrinkName) => match (
        omHasKey genName names,
        omHasKey shrinkName names,
      )
        (True, True) => go rest
        _ => Some "selected typed custom helper binding is unavailable"
      None => Some "selected typed custom helper is unavailable"

-- This deliberately records names only: validating helpers must observe the
-- caller's original cells without forcing or rebuilding its root environment.
envBindingNames : EvalEnv (Value e) -> OrdMap Unit
envBindingNames env = bindingNamesFrames (envFrameCells env) omEmpty

bindingNamesFrames : List (List (String, Ref (Value e))) ->
  OrdMap Unit ->
  OrdMap Unit
bindingNamesFrames [] names = names
bindingNamesFrames (frame :: rest) names =
  bindingNamesFrames rest (bindingNamesFrame frame names)

bindingNamesFrame : List (String, Ref (Value e)) -> OrdMap Unit -> OrdMap Unit
bindingNamesFrame [] names = names
bindingNamesFrame ((name, _) :: rest) names =
  bindingNamesFrame rest (omInsert name () names)

ensureCustomRandomState : EvalEnv (Value e) -> <e> Unit
ensureCustomRandomState env =
  if !customRngReadyRef then
    ()
  else
    let programState = readRandomState env
    callRandomSetSeed env !customSeedRef
    let seeded = readRandomState env
    customRngStateRef := u64Pair seeded
    restoreRandomStateValue env programState
    customRngReadyRef := True

readRandomState : EvalEnv (Value e) -> <e> Value e
readRandomState env =
  force (apply (force (lookupRuntimeBinding env "randomState")) VUnit)

restoreRandomStateValue : EvalEnv (Value e) -> Value e -> <e> Unit
restoreRandomStateValue env state =
  match (force
    (apply (force (lookupRuntimeBinding env "restoreRandomState")) state))
    VUnit => ()
    _ => panic "property runner: restoreRandomState returned a non-Unit value"

callRandomSetSeed : EvalEnv (Value e) -> Int -> <e> Unit
callRandomSetSeed env seed =
  match force (apply (force (lookupRuntimeBinding env "setSeed")) (VInt seed))
    VUnit => ()
    _ => panic "property runner: setSeed returned a non-Unit value"

u64Pair : Value e -> (Int, Int)
u64Pair (VU64 hi lo) = (hi, lo)
u64Pair _ = panic "property runner: randomState returned a non-U64 value"

genPlanList : GenEnv ->
  EvalEnv (Value e) ->
  Int ->
  GenPlan ->
  Int ->
  <e> List (Value e)
genPlanList ge env depth plan n0 = go n0
  where
    go 0 = []
    go n = genFromPlan ge env depth plan :: go (n - 1)

chooseOption : GenEnv ->
  EvalEnv (Value e) ->
  Int ->
  GenPlan ->
  List Int ->
  <e> Value e
chooseOption ge env depth plan weights =
  if chooseWeight weights then
    VCon "None" []
  else
    VCon "Some" [genFromPlan ge env depth plan]

chooseResult : GenEnv ->
  EvalEnv (Value e) ->
  Int ->
  GenPlan ->
  GenPlan ->
  List Int ->
  <e> Value e
chooseResult ge env depth err ok weights =
  if chooseWeight weights then
    VCon "Err" [genFromPlan ge env depth err]
  else
    VCon "Ok" [genFromPlan ge env depth ok]

-- All branch and constructor weights originate in prop_plan. A zero total is
-- an internal invariant breach: planFor has already established a finite path.
chooseWeight : List Int -> Bool
chooseWeight (first :: second :: _) =
  let total = first + second
  if total <= 0 then
    panic "property runner: planner produced no finite branch"
  else
    randIntRange 0 (total - 1) < first
chooseWeight _ =
  panic "property runner: planner returned malformed branch weights"

choosePlanCtor : List PlanCtor -> List Int -> PlanCtor
choosePlanCtor [] _ = panic "property runner: nominal type has no constructors"
choosePlanCtor ctors weights =
  let total = sumWeights weights
  if total <= 0 then
    panic "property runner: planner produced no finite constructor"
  else
    choosePlanCtorAt ctors weights (randIntRange 0 (total - 1))

choosePlanCtorAt : List PlanCtor -> List Int -> Int -> PlanCtor
choosePlanCtorAt (ctor :: _) [] _ = ctor
choosePlanCtorAt (ctor :: _) (weight :: _) n
  | n < weight = ctor
choosePlanCtorAt (_ :: ctors) (weight :: weights) n =
  choosePlanCtorAt ctors weights (n - weight)
choosePlanCtorAt [] _ _ =
  panic "property runner: constructor weights were empty"

sumWeights : List Int -> Int
sumWeights [] = 0
sumWeights (n :: rest) = n + sumWeights rest

nthList : List a -> Int -> a
nthList (x :: _) 0 = x
nthList (_ :: rest) n = nthList rest (n - 1)
nthList [] _ = panic "property runner: index out of range"

genPlannedCtor : GenEnv ->
  EvalEnv (Value e) ->
  Int ->
  GenPlan ->
  PlanCtor ->
  <e> Value e
genPlannedCtor ge env depth nominal (ctor@(PlanCtor _ runtime _)) =
  match instantiateCtor (genEnvPlan ge) nominal ctor
    Ok fields =>
      plannedCtorValue runtime (genPlannedFields ge env (depth + 1) fields)
    Err e => panic (planErrorText e)

genPlannedFields : GenEnv ->
  EvalEnv (Value e) ->
  Int ->
  List (Option String, GenPlan) ->
  <e> List (Option String, Value e)
genPlannedFields ge env depth fields = go fields
  where
    go [] = []
    go ((name, plan) :: rest) = (name, genFromPlan ge env depth plan) :: go rest

plannedCtorValue : String -> List (Option String, Value e) -> Value e
plannedCtorValue runtime [] = VCon runtime []
plannedCtorValue runtime ((Some name, value) :: rest) =
  recordCreateValue runtime ((name, value) :: namedPlanFields rest)
plannedCtorValue runtime ((None, value) :: rest) =
  VCon runtime (value :: positionalPlanFields rest)

namedPlanFields : List (Option String, Value e) -> List (String, Value e)
namedPlanFields [] = []
namedPlanFields ((Some name, value) :: rest) =
  (name, value) :: namedPlanFields rest
namedPlanFields ((None, _) :: _) =
  panic "property runner: mixed positional and named constructor fields"

positionalPlanFields : List (Option String, Value e) -> List (Value e)
positionalPlanFields [] = []
positionalPlanFields ((None, value) :: rest) =
  value :: positionalPlanFields rest
positionalPlanFields ((Some _, _) :: _) =
  panic "property runner: mixed positional and named constructor fields"

shrinkForParam : GenEnv ->
  EvalEnv (Value e) ->
  Ty ->
  Value e ->
  <e> List (Value e)
shrinkForParam ge env ty value =
  match planFor (genEnvPlan ge) "" "property parameter" ty
    Ok (custom@(GCustom _)) => match customHelper ge custom
      Some (PropHelper _ _ shrinkName) =>
        match force (apply (force (lookupEnv env shrinkName)) value)
          VList smaller => smaller
          _ =>
            panic
              "property runner: typed custom shrink returned a non-List value"
      None => panic "property runner: missing selected typed custom helper"
    Ok plan => structuralShrink ge env plan value
    Err e => panic (planErrorText e)

shrinkCustom : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  Value e ->
  <e> List (Value e)
shrinkCustom ge env custom value = match customHelper ge custom
  Some (PropHelper _ _ shrinkName) =>
    match force (apply (force (lookupEnv env shrinkName)) value)
      VList smaller => smaller
      _ =>
        panic "property runner: typed custom shrink returned a non-List value"
  None => panic "property runner: missing selected typed custom helper"

-- Interpret the planner's structural order for evaluator values.  The action
-- algebra supplies deletion/child ordering; constructor replacement is kept
-- ahead of fields, so native and eval take the same greedy path.
structuralShrink : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  Value e ->
  <e> List (Value e)
structuralShrink _ _ GInt (VInt n) = shrinkInt n
structuralShrink _ _ GBool (VBool True) = [VBool False]
structuralShrink _ _ GBool _ = []
structuralShrink _ _ GFloat (VFloat x) =
  if x == 0.0 then [] else [VFloat 0.0, VFloat (x / 2.0)]
structuralShrink _ _ GString (VString s) =
  if s == "" then [] else [VString (stringSlice 0 (stringLength s / 2) s)]
structuralShrink _ _ GChar (VChar _) = []
structuralShrink _ _ GUnit _ = []
structuralShrink ge env (GList plan) (VList values) =
  shrinkListByActions ge env plan values (shrinkActions (GList plan))
structuralShrink ge env (GArray plan) (VArray values) =
  shrinkArrayByActions ge env plan (toList values) (shrinkActions (GArray plan))
structuralShrink ge env (GOption plan) (VCon "Some" [value]) =
  shrinkOptionByActions ge env plan value (shrinkActions (GOption plan))
structuralShrink _ _ (GOption _) _ = []
structuralShrink ge env (result@(GResult err _)) (VCon "Err" [value]) =
  shrinkResultByActions ge env err "Err" value (shrinkActions result)
structuralShrink ge env (result@(GResult _ ok)) (VCon "Ok" [value]) =
  shrinkResultByActions ge env ok "Ok" value (shrinkActions result)
structuralShrink _ _ (GResult _ _) _ = []
structuralShrink ge env (GTuple plans) (VTuple values) =
  shrinkTupleByActions ge env plans values (shrinkActions (GTuple plans))
structuralShrink ge env (nominal@(GNominal key _)) value =
  shrinkNominal ge env nominal key value
structuralShrink ge env (custom@(GCustom _)) value =
  shrinkCustom ge env custom value
structuralShrink _ _ _ _ = []

shrinkListByActions : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  List (Value e) ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkListByActions ge env plan values actions0 = go actions0
  where
    go [] = []
    go (DeleteElements :: actions) = map VList (deleteEach values) ++ go actions
    go (ShrinkChildren :: actions) =
      map VList (shrinkElements ge env plan values) ++ go actions
    go (_ :: actions) = go actions

shrinkArrayByActions : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  List (Value e) ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkArrayByActions ge env plan values actions0 = go actions0
  where
    go [] = []
    go (DeleteElements :: actions) =
      map (xs => VArray (arrayFromList xs)) (deleteEach values) ++ go actions
    go (ShrinkChildren :: actions) =
      map (xs => VArray (arrayFromList xs)) (shrinkElements ge env plan values)
        ++ go actions
    go (_ :: actions) = go actions

shrinkOptionByActions : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  Value e ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkOptionByActions ge env plan value actions0 = go actions0
  where
    go [] = []
    go (ReplaceEarlierNullary :: actions) = VCon "None" [] :: go actions
    go (ShrinkChildren :: actions) =
      map (v => VCon "Some" [v]) (structuralShrink ge env plan value)
        ++ go actions
    go (_ :: actions) = go actions

shrinkResultByActions : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  String ->
  Value e ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkResultByActions ge env plan tag value actions0 = go actions0
  where
    go [] = []
    go (ShrinkChildren :: actions) =
      map (v => VCon tag [v]) (structuralShrink ge env plan value) ++ go actions
    go (_ :: actions) = go actions

shrinkTupleByActions : GenEnv ->
  EvalEnv (Value e) ->
  List GenPlan ->
  List (Value e) ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkTupleByActions ge env plans values actions0 = go actions0
  where
    go [] = []
    go (ShrinkChildren :: actions) =
      map VTuple (shrinkPlanValues ge env plans values) ++ go actions
    go (_ :: actions) = go actions

shrinkElements : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  List (Value e) ->
  <e> List (List (Value e))
shrinkElements ge env plan values0 = go values0
  where
    go [] = []
    go (value :: values) =
      let here = map (prependBefore values) (structuralShrink ge env plan value)
      here ++ map (prepend value) (go values)

shrinkPlanValues : GenEnv ->
  EvalEnv (Value e) ->
  List GenPlan ->
  List (Value e) ->
  <e> List (List (Value e))
shrinkPlanValues ge env plans0 values0 = go plans0 values0
  where
    go [] _ = []
    go _ [] = []
    go (plan :: plans) (value :: values) =
      map (prependBefore values) (structuralShrink ge env plan value)
        ++ map (prepend value) (go plans values)

shrinkNominal : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  TypeKey ->
  Value e ->
  <e> List (Value e)
shrinkNominal ge env nominal key value = match planDef (genEnvPlan ge) key
  Ok (PlanDef _ _ _ _ ctors) =>
    shrinkNominalByActions ge env nominal ctors value (shrinkActions nominal)
  Err _ => []

shrinkNominalByActions : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  List PlanCtor ->
  Value e ->
  List ShrinkAction ->
  <e> List (Value e)
shrinkNominalByActions ge env nominal ctors value actions0 = go actions0
  where
    go [] = []
    go (ReplaceEarlierNullary :: actions) =
      earlierNullaryCtorValue ctors value ++ go actions
    go (ShrinkChildren :: actions) =
      shrinkNominalFields ge env nominal ctors value ++ go actions
    go (_ :: actions) = go actions

earlierNullaryCtorValue : List PlanCtor -> Value e -> List (Value e)
earlierNullaryCtorValue ctors value = match nominalRuntime value
  None => []
  Some runtime => match earlierNullaryCtor ctors runtime None
    None => []
    Some (PlanCtor _ earlierRuntime []) => [VCon earlierRuntime []]
    Some _ => []

nominalRuntime : Value e -> Option String
nominalRuntime (VCon runtime _) = Some runtime
nominalRuntime (VRecord runtime _) = Some runtime
nominalRuntime _ = None

-- The first nullary constructor before the current constructor gives every
-- replacement a smaller declaration-order rank.  Never offering the current
-- constructor prevents the old nullary self-cycle from spending shrink fuel.
earlierNullaryCtor : List PlanCtor ->
  String ->
  Option PlanCtor ->
  Option PlanCtor
earlierNullaryCtor [] _ earlier = earlier
earlierNullaryCtor ((ctor@(PlanCtor _ runtime [])) :: rest) current None =
  if runtime == current then
    None
  else
    earlierNullaryCtor rest current (Some ctor)
earlierNullaryCtor ((PlanCtor _ runtime _) :: rest) current earlier =
  if runtime == current then
    earlier
  else
    earlierNullaryCtor rest current earlier

shrinkNominalFields : GenEnv ->
  EvalEnv (Value e) ->
  GenPlan ->
  List PlanCtor ->
  Value e ->
  <e> List (Value e)
shrinkNominalFields ge env nominal ctors (VCon runtime values) =
  match planCtorRuntime runtime ctors
    Some ctor => match instantiateCtor (genEnvPlan ge) nominal ctor
      Ok fields =>
        map
          (vs => VCon runtime vs)
          (shrinkPlanValues ge env (fieldPlans fields) values)
      Err _ => []
    None => []
shrinkNominalFields ge env nominal ctors (VRecord runtime fields) =
  match planCtorRuntime runtime ctors
    Some ctor => match instantiateCtor (genEnvPlan ge) nominal ctor
      Ok plans =>
        map
          (vs => VRecord runtime (zipNames (fieldNames fields) vs))
          (shrinkPlanValues ge env (fieldPlans plans) (fieldValues fields))
      Err _ => []
    None => []
shrinkNominalFields _ _ _ _ _ = []

planCtorRuntime : String -> List PlanCtor -> Option PlanCtor
planCtorRuntime _ [] = None
planCtorRuntime runtime ((ctor@(PlanCtor _ actual _)) :: rest) =
  if runtime == actual then Some ctor else planCtorRuntime runtime rest

fieldPlans : List (Option String, GenPlan) -> List GenPlan
fieldPlans [] = []
fieldPlans ((_, plan) :: rest) = plan :: fieldPlans rest

fieldNames : List (String, Value e) -> List String
fieldNames [] = []
fieldNames ((name, _) :: rest) = name :: fieldNames rest

fieldValues : List (String, Value e) -> List (Value e)
fieldValues [] = []
fieldValues ((_, value) :: rest) = value :: fieldValues rest

zipNames : List String -> List (Value e) -> List (String, Value e)
zipNames [] _ = []
zipNames _ [] = []
zipNames (name :: names) (value :: values) =
  (name, value) :: zipNames names values

printCounterexample : List (String, Value e) -> <IO> Unit
printCounterexample [] = ()
printCounterexample ((x, v) :: rest) =
  putStrLn "    \{x} = \{ppValue v}"
  printCounterexample rest

escStrLocal : String -> String
escStrLocal s = "\"" ++ s ++ "\""

-- ── greedy shrink ───────────────────────────────────────────────────────────

-- Fuel cap: defense-in-depth against a future shrink arm reintroducing a
-- non-decreasing candidate (as `shrinkInt` did before this cap existed — see
-- #1307). A correct arm never comes close to this many steps; if one ever
-- cycles again, shrinking now stops and reports the best candidate found so
-- far instead of hanging forever.
shrinkFuel : Int
shrinkFuel = 10000

-- Returns (candidate, fuelExhausted) rather than printing directly:
-- shrinkLoop/shrinkLoopFuel stay effect-POLYMORPHIC (<e>, whatever the prop
-- body under test performs — NOT necessarily <IO>), mirroring every other
-- helper in this shrink chain (tryShrinkOne, findSmaller, checkProp all call
-- `eval`, whose effect is the tested program's, not this tool's). Forcing
-- <IO> here to print inline broke that polymorphism (a concrete effect
-- can't be woven into an otherwise-generalized recursive effect variable —
-- confirmed: `test_main` failed to typecheck with "declared with <> but
-- also performs <IO>" when tried). The exhaustion flag is instead reported
-- by the caller, `runProp`, which is unconditionally <IO> already.
shrinkLoop : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  Expr ->
  List (String, Value e) ->
  <e> (List (String, Value e), Bool)
shrinkLoop genEnv evalEnv params body candidate =
  shrinkLoopFuel genEnv evalEnv params body candidate shrinkFuel

shrinkLoopFuel : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  Expr ->
  List (String, Value e) ->
  Int ->
  <e> (List (String, Value e), Bool)
shrinkLoopFuel genEnv evalEnv params body candidate0 fuel0 = go candidate0 fuel0
  where
    go candidate 0 = (candidate, True)
    go candidate fuel =
      match tryShrinkOne genEnv evalEnv params body candidate 0
        Some better => go better (fuel - 1)
        None => (candidate, False)

-- Try each param in order; return the first candidate where some smaller value
-- still fails the prop.
tryShrinkOne : GenEnv ->
  EvalEnv (Value e) ->
  List PropParam ->
  Expr ->
  List (String, Value e) ->
  Int ->
  <e> Option (List (String, Value e))
tryShrinkOne genEnv evalEnv params body candidate i0 = go i0
  where
    go i
      | i >= listLen params = None
      | otherwise =
        let (PropParam x _ _ ty) = nthList params i
        let currentV = assocVal x candidate
        let smaller = shrinkForParam genEnv evalEnv ty currentV
        match findSmaller evalEnv body candidate x smaller
          Some better => Some better
          None => go (i + 1)

findSmaller : EvalEnv (Value e) ->
  Expr ->
  List (String, Value e) ->
  String ->
  List (Value e) ->
  <e> Option (List (String, Value e))
findSmaller evalEnv body candidate x arg40 = go arg40
  where
    go [] = None
    go (sv :: rest) =
      let candidate2 = replaceVal x sv candidate
      if checkProp evalEnv body candidate2 then go rest else Some candidate2

assocVal : String -> List (String, Value e) -> Value e
assocVal x kvs = match lookupAssoc x kvs
  Some v => v
  None => panic ("prop shrink: missing binding " ++ x)

replaceVal : String ->
  Value e ->
  List (String, Value e) ->
  List (String, Value e)
replaceVal x sv vals = go vals
  where
    go [] = []
    go ((k, v) :: rest)
      | k == x = (k, sv) :: go rest
      | otherwise = (k, v) :: go rest

-- ── run all props in a program ───────────────────────────────────────────────

isProp : Decl -> Bool
isProp (DProp _ _ _ _) = True
isProp (DAttrib _ d) = isProp d
isProp _ = False

export
filterProps : List Decl -> List Decl
filterProps decls = filterDecls isProp decls

filterDecls : (Decl -> Bool) -> List Decl -> List Decl
filterDecls _ [] = []
filterDecls p (d :: rest)
  | p d = d :: filterDecls p rest
  | otherwise = filterDecls p rest

-- `medaka test --filter <substring>` (#2295): keep only props whose name
-- contains that substring. `None` (no `--filter` given) is a no-op.
export
filterPropsByName : Option String -> List Decl -> List Decl
filterPropsByName None decls = decls
filterPropsByName (Some sub) decls = filterDecls (propNameMatches sub) decls

propNameMatches : String -> Decl -> Bool
propNameMatches sub (DProp _ name _ _) = substringMatch sub name
propNameMatches _ _ = False

-- Run every prop; print the trailing summary; return True iff all passed.
-- Output: no leading line; one
-- `Testing … OK/FAILED` per prop; a blank line then `N passed, M failed`.
-- `cases` overrides the hardcoded 100-draw sample count (`medaka test --cases
-- <n>`, #2295); `filterOpt` restricts to props whose name contains a
-- substring (`--filter`).
-- `target`/`propLines` (#2293/#2295 (a)): the file path and a name-keyed
-- line lookup (test_cmd.mdk's `propLineTests`) so every prop's output carries
-- `file:line` — see `runProp`.
export
runAllProps : ProgramFacts ->
  Int ->
  Option String ->
  String ->
  List (String, Int) ->
  List (String, Value e) ->
  List Decl ->
  List Decl ->
  <IO | e> Bool
runAllProps facts cases filterOpt target propLines evalEnv program allDecls =
  let props = filterPropsByName filterOpt (filterProps program)
  if isEmptyL props then
    True
  else
    let genEnv = buildGenEnv program allDecls
    let results = runEach facts cases target propLines genEnv evalEnv props
    let nPass = countTrue results
    let nFail = listLen results - nPass
    putStrLn "\n\{intToString nPass} passed, \{intToString nFail} failed"
    nFail == 0

runEach : ProgramFacts ->
  Int ->
  String ->
  List (String, Int) ->
  GenEnv ->
  List (String, Value e) ->
  List Decl ->
  <IO | e> List Bool
runEach facts cases target propLines genEnv evalEnv props = go props
  where
    go [] = []
    go (p :: rest) =
      runProp facts genEnv evalEnv p cases target propLines :: go rest

countTrue : List Bool -> Int
countTrue [] = 0
countTrue (True :: rest) = 1 + countTrue rest
countTrue (False :: rest) = countTrue rest

-- ── structured (non-printing) results — for `medaka mcp`'s medaka_test (#252) ──
-- Mirror runAllProps' discovery + per-prop `findFailure`, but return a plain,
-- effect-free `PropResult` per prop instead of PRINTING.  The human `medaka test`
-- path (runAllProps above) is untouched — this is a parallel, silent reporter.
-- ⚠️ A PASSING prop's detail is deterministic ("100 tests"); a FAILING prop's
-- shrunk counterexample is RNG-dependent and diverges across the three runners
-- (see the module header), so a consumer must treat the counterexample text as
-- non-portable — do not bake a failing-prop counterexample into a golden.
-- The engine is data rather than an ambient CLI label: the JSON/MCP consumers
-- must not silently present an interpreter result as a native result when a
-- caller asks for both engines.
public export data PropStatus =
  | PropPassedResult
  | PropFailedResult
  | PropErroredResult

public export data PropFailureKind =
  | PropLawFalse
  | PropCapabilityError
  | PropBuildError
  | PropRuntimeError
  | PropProtocolError
  | PropTypeError

public export data PropRequest = PropRequest String Int Int

export
propRequestName : PropRequest -> String
propRequestName (PropRequest name _ _) = name

export
propRequestSeed : PropRequest -> Int
propRequestSeed (PropRequest _ seed _) = seed

export
propRequestCases : PropRequest -> Int
propRequestCases (PropRequest _ _ cases) = cases

public export data PropResult =
  PropResult String String PropStatus (Option PropFailureKind) String Int Int
--                                          name   ok   detail

public export data PreparedPropRequest =
  | PreparedRun PropRequest Decl (List GenPlan)
  | PreparedResult PropResult

export
propResultName : PropResult -> String
propResultName (PropResult _ n _ _ _ _ _) = n

export
propResultEngine : PropResult -> String
propResultEngine (PropResult e _ _ _ _ _ _) = e

export
propResultPassed : PropResult -> Bool
propResultPassed (PropResult _ _ PropPassedResult _ _ _ _) = True
propResultPassed _ = False

export
propResultDetail : PropResult -> String
propResultDetail (PropResult _ _ _ _ d _ _) = d

export
propResultStatus : PropResult -> PropStatus
propResultStatus (PropResult _ _ s _ _ _ _) = s

export
propResultFailureKind : PropResult -> Option PropFailureKind
propResultFailureKind (PropResult _ _ _ kind _ _ _) = kind

export
propResultSeed : PropResult -> Int
propResultSeed (PropResult _ _ _ _ _ seed _) = seed

export
propResultCases : PropResult -> Int
propResultCases (PropResult _ _ _ _ _ _ cases) = cases

-- Run every prop and return one PropResult each, in source order.  No output.
-- Same `cases`/`filterOpt` knobs as `runAllProps` (F-3: both hardcoded-100
-- sites move together, or `--cases` would silently affect only the human
-- `medaka test` path and not this structured/MCP one).
-- `propLines` (#2293/#2295 (a)): threaded into `PropResult`'s failing-case
-- detail string the same way `runProp` threads it into its printed output —
-- see `lineOfPropName`.  No file path here: this structured path (medaka
-- mcp's medaka_test, and `medaka test --json`) already reports `file` once
-- at the top level, so only the line is folded into `detail`.
export
runAllPropsResults : ProgramFacts ->
  Int ->
  Option String ->
  List (String, Int) ->
  List (String, Value e) ->
  List Decl ->
  List Decl ->
  <e> List PropResult
runAllPropsResults facts cases filterOpt propLines evalEnv program allDecls =
  let props = filterPropsByName filterOpt (filterProps program)
  let rootEnv = extendEnv (EvalEnv facts [ScanFrame []]) evalEnv
  if isEmptyL props then
    []
  else
    runEachResult
      cases
      propLines
      (buildGenEnv program allDecls)
      evalEnv
      rootEnv
      props

-- Request-driven structured execution is the command layer's raw contract.  A
-- pin may supply its own replay seed and case budget, so deriving these from a
-- process-global default would make a known-red witness non-reproducible.  The
-- request list is therefore authoritative and its order (including duplicates)
-- is preserved.  A declaration name is NOT an identity: duplicate root names
-- are a protocol error for every matching request, never "first one wins".
export
runAllPropRequestsResults : ProgramFacts ->
  List PropRequest ->
  List (String, Int) ->
  List (String, Value e) ->
  List Decl ->
  List Decl ->
  <e> List PropResult
runAllPropRequestsResults facts requests propLines evalEnv program allDecls =
  runPropRequests
    facts
    requests
    propLines
    (buildGenEnv program allDecls)
    evalEnv
    (filterProps program)

-- The command path supplies the paired raw/elaborated graph retained by its
-- loader.  Keep the historical entry above for direct callers, while making
-- identity/visibility decisions from the graph rather than a spelling scan.
export
runAllPlannedPropRequestsResults : String ->
  List PlanModule ->
  List PropRequest ->
  List (String, Int) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
runAllPlannedPropRequestsResults root modules requests propLines evalEnv program =
  match buildPlanEnvModules root modules
    Ok planEnv =>
      runPropRequestsInEnv
        requests
        propLines
        (buildGenEnvWithPlan (runtimeModuleDecls modules) planEnv)
        evalEnv
        (filterProps program)
    Err err => map (requestPlanError err) requests

export
preparePlannedPropRequests : String ->
  List PlanModule ->
  List PropRequest ->
  List Decl ->
  Result PlanError (PlanEnv, List PreparedPropRequest)
preparePlannedPropRequests root modules requests rootProps =
  map
    (env =>
      (env, prepareRequests env requests requests (filterProps rootProps)))
    (buildPlanEnvModules root modules)

prepareRequests : PlanEnv ->
  List PropRequest ->
  List PropRequest ->
  List Decl ->
  List PreparedPropRequest
prepareRequests env all requests0 props = go requests0
  where
    go [] = []
    go ((request@(PropRequest name seed cases)) :: rest) =
      let row =
        if requestNameRepeated name all then
          PreparedResult (duplicateRequest name seed cases)
        else if cases <= 0 then
          PreparedResult
            (PropResult
              "eval"
              name
              PropErroredResult
              (Some PropProtocolError)
              "property request has a non-positive case count"
              seed
              cases)
        else match propsNamed name props
          [decl@(DProp _ _ params _)] => match planPropParams env name params
            Ok plans => PreparedRun request decl plans
            Err e => PreparedResult (capabilityResult name seed cases e)
          [] => PreparedResult (missingRequest request)
          _ =>
            PreparedResult
              (PropResult
                "eval"
                name
                PropErroredResult
                (Some PropProtocolError)
                "property request is ambiguous: the root module declares '\{name}' more than once"
                seed
                cases)
      row :: go rest

export
runPreparedPropRequestsResults : PlanEnv ->
  List PropHelper ->
  List PreparedPropRequest ->
  List (String, Int) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
runPreparedPropRequestsResults planEnv helpers rows propLines evalEnv runtimeDecls = runPreparedRows
  (buildGenEnvWithHelpers runtimeDecls planEnv helpers)
  0
  rows
  propLines
  evalEnv
  (_ _ => ())

-- [onRow i row] runs the moment request [i]'s row is known and before the next
-- request starts, so a caller that watches the process sees every row that
-- finished ahead of a panic.
export
streamPreparedPropRequests : PlanEnv ->
  List PropHelper ->
  List PreparedPropRequest ->
  List (String, Int) ->
  EvalEnv (Value e) ->
  List Decl ->
  (Int -> PropResult -> <e> Unit) ->
  <e> Unit
streamPreparedPropRequests planEnv helpers rows propLines evalEnv runtimeDecls onRow =
  let _ =
    runPreparedRows
      (buildGenEnvWithHelpers runtimeDecls planEnv helpers)
      0
      rows
      propLines
      evalEnv
      onRow
  ()

runPreparedRows : GenEnv ->
  Int ->
  List PreparedPropRequest ->
  List (String, Int) ->
  EvalEnv (Value e) ->
  (Int -> PropResult -> <e> Unit) ->
  <e> List PropResult
runPreparedRows genEnv i0 rows propLines evalEnv onRow = go i0 rows
  where
    go _ [] = []
    go i ((PreparedResult result) :: rest) =
      onRow i result
      result :: go (i + 1) rest
    go i ((PreparedRun (PropRequest name seed cases) (DProp _ _ params body) plans) :: rest) =
      seedPropRng seed
      let result = runPlannedProp
        genEnv
        evalEnv
        body
        plans
        name
        seed
        cases
        propLines
        (_ => findFailurePlanned genEnv evalEnv params plans body cases 1)
      onRow i result
      result :: go (i + 1) rest
    go i (_ :: rest) = go i rest

export
runAllPlannedPropRequestsWithHelpersResults : String ->
  List PlanModule ->
  List PropHelper ->
  List PropRequest ->
  List (String, Int) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
runAllPlannedPropRequestsWithHelpersResults root modules helpers requests propLines evalEnv program =
  match buildPlanEnvModules root modules
    Ok planEnv =>
      runPropRequestsInEnv
        requests
        propLines
        (buildGenEnvWithHelpers (runtimeModuleDecls modules) planEnv helpers)
        evalEnv
        (filterProps program)
    Err err => map (requestPlanError err) requests

runtimeModuleDecls : List PlanModule -> List Decl
runtimeModuleDecls [] = []
runtimeModuleDecls ((PlanModule _ _ runtime) :: rest) =
  runtime ++ runtimeModuleDecls rest

requestPlanError : PlanError -> PropRequest -> PropResult
requestPlanError err (PropRequest name seed cases) =
  capabilityResult name seed cases err

runPropRequests : ProgramFacts ->
  List PropRequest ->
  List (String, Int) ->
  GenEnv ->
  List (String, Value e) ->
  List Decl ->
  <e> List PropResult
runPropRequests facts requests propLines genEnv evalEnv props =
  let rootEnv = extendEnv (EvalEnv facts [ScanFrame []]) evalEnv
  runPropRequestsChecked
    requests
    requests
    propLines
    genEnv
    evalEnv
    rootEnv
    props

runPropRequestsInEnv : List PropRequest ->
  List (String, Int) ->
  GenEnv ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
runPropRequestsInEnv requests propLines genEnv rootEnv props =
  runPropRequestsChecked requests requests propLines genEnv [] rootEnv props

runPropRequestsChecked : List PropRequest ->
  List PropRequest ->
  List (String, Int) ->
  GenEnv ->
  List (String, Value e) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
-- Bound: a where-local go would take seven parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
runPropRequestsChecked _ [] _ _ _ _ _ = []
runPropRequestsChecked all ((request@(PropRequest name seed cases)) :: rest) propLines genEnv evalEnv rootEnv props =
  let result =
    if requestNameRepeated name all then
      duplicateRequest name seed cases
    else
      runPropRequest request propLines genEnv evalEnv rootEnv props
  result
    :: runPropRequestsChecked all rest propLines genEnv evalEnv rootEnv props

requestNameRepeated : String -> List PropRequest -> Bool
requestNameRepeated name requests = requestNameCount name requests > 1

requestNameCount : String -> List PropRequest -> Int
requestNameCount _ [] = 0
requestNameCount name ((PropRequest actual _ _) :: rest) =
  (if name == actual then 1 else 0) + requestNameCount name rest

duplicateRequest : String -> Int -> Int -> PropResult
duplicateRequest name seed cases =
  PropResult
    "eval"
    name
    PropErroredResult
    (Some PropProtocolError)
    "property request names '\{name}' more than once"
    seed
    cases

runPropRequest : PropRequest ->
  List (String, Int) ->
  GenEnv ->
  List (String, Value e) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> PropResult
runPropRequest (request@(PropRequest name seed cases)) propLines genEnv _ rootEnv props =
  let matches = propsNamed name props
  if cases <= 0 then
    PropResult
      "eval"
      name
      PropErroredResult
      (Some PropProtocolError)
      "property request has a non-positive case count"
      seed
      cases
  else if listLen matches == 1 then
    seedPropRng seed
    match matches
      [DProp _ _ params body] =>
        match planPropParams (genEnvPlan genEnv) name params
          Err e => capabilityResult name seed cases e
          Ok plans => runPlannedProp
            genEnv
            rootEnv
            body
            plans
            name
            seed
            cases
            propLines
            (_ => findFailure genEnv rootEnv params body cases 1)
      _ => missingRequest request
  else if listLen matches == 0 then
    missingRequest request
  else
    PropResult
      "eval"
      name
      PropErroredResult
      (Some PropProtocolError)
      "property request is ambiguous: the root module declares '\{name}' more than once"
      seed
      cases

propsNamed : String -> List Decl -> List Decl
propsNamed _ [] = []
propsNamed wanted ((d@(DProp _ name _ _)) :: rest)
  | wanted == name = d :: propsNamed wanted rest
  | otherwise = propsNamed wanted rest
propsNamed wanted (_ :: rest) = propsNamed wanted rest

missingRequest : PropRequest -> PropResult
missingRequest (PropRequest name seed cases) =
  PropResult
    "eval"
    name
    PropErroredResult
    (Some PropProtocolError)
    "property request names no root declaration '\{name}'"
    seed
    cases

runEachResult : Int ->
  List (String, Int) ->
  GenEnv ->
  List (String, Value e) ->
  EvalEnv (Value e) ->
  List Decl ->
  <e> List PropResult
runEachResult cases propLines genEnv _evalEnv rootEnv decls = go decls
  where
    go [] = []
    go ((DProp _ name params body) :: rest) =
      let seedAtStart = !propRngStateRef
      (match planPropParams (genEnvPlan genEnv) name params
          Err e => capabilityResult name seedAtStart cases e
          Ok plans => runPlannedProp
            genEnv
            rootEnv
            body
            plans
            name
            seedAtStart
            cases
            propLines
            (_ => findFailure genEnv rootEnv params body cases 1))
        :: go rest
    go (_ :: rest) = go rest

planPropParams : PlanEnv ->
  String ->
  List PropParam ->
  Result PlanError (List GenPlan)
planPropParams planEnv propName params0 = go params0
  where
    go [] = Ok []
    go ((PropParam param _ _ ty) :: rest) = match (
      planFor planEnv propName param ty,
      go rest,
    )
      (Ok plan, Ok plans) => Ok (plan :: plans)
      (Err e, _) => Err e
      (_, Err e) => Err e

capabilityResult : String -> Int -> Int -> PlanError -> PropResult
capabilityResult name seed cases err =
  PropResult
    "eval"
    name
    PropErroredResult
    (Some PropCapabilityError)
    (planErrorText err)
    seed
    cases

runtimeResult : String -> Int -> Int -> String -> PropResult
runtimeResult name seed cases detail =
  PropResult
    "eval"
    name
    PropErroredResult
    (Some PropRuntimeError)
    detail
    seed
    cases

-- Runs one planned prop: an unusable helper binding is the row, otherwise
-- [finder] runs after the custom stream is seeded, so the draws it makes start
-- from [seed].  A law that fails is run once more on the counterexample it
-- shrank to, and what that run printed goes under the row's detail: the cases
-- before it, the shrinking steps included, printed for inputs no one reads.
runPlannedProp : GenEnv ->
  EvalEnv (Value e) ->
  Expr ->
  List GenPlan ->
  String ->
  Int ->
  Int ->
  List (String, Int) ->
  (Unit -> <e> PropOutcome (Value e)) ->
  <e> PropResult
runPlannedProp genEnv env body plans name seed cases propLines finder =
  match helperFailure genEnv env plans
    Some detail => runtimeResult name seed cases detail
    None =>
      beginCustomPropStream seed
      let outcome = finder ()
      let row =
        propResultOf
          (genEnvPlan genEnv)
          plans
          cases
          seed
          (lineOfPropName name propLines)
          name
          outcome
      match outcome
        PropFailed _ shrunk _ =>
          resetOutput ()
          let _ = checkProp env body shrunk
          withReplayPrinted (readOutput ()) row
        PropPassed => row

-- [row] with what the replay of its counterexample printed on standard output
-- under its detail.
withReplayPrinted : String -> PropResult -> PropResult
withReplayPrinted out (PropResult engine name status kind detail seed cases) =
  PropResult engine name status kind (printedUnder detail out "") seed cases

propResultOf : PlanEnv ->
  List GenPlan ->
  Int ->
  Int ->
  Int ->
  String ->
  PropOutcome (Value e) ->
  PropResult
propResultOf _ _ cases seed _line name PropPassed =
  PropResult
    "eval"
    name
    PropPassedResult
    None
    "\{intToString cases} tests passed"
    seed
    cases
propResultOf planEnv plans cases seed line name (PropFailed run shrunk fuelExhausted) =
  PropResult
    "eval"
    name
    PropFailedResult
    (Some PropLawFalse)
    (stringConcat [
      lineDetailPrefix line,
      "failed after ",
      intToString run,
      if run == 1 then
        " test; counterexample: "
      else
        " tests; counterexample: ",
      renderCounterexample planEnv plans shrunk,
      if fuelExhausted then
        " (WARNING: shrink fuel exhausted, counterexample may not be minimal — see #1307)"
      else
        "",
    ])
    seed
    cases

lineDetailPrefix : Int -> String
lineDetailPrefix 0 = ""
lineDetailPrefix line = "line \{intToString line}: "

renderCounterexample : PlanEnv ->
  List GenPlan ->
  List (String, Value e) ->
  String
renderCounterexample _ _ [] = ""
renderCounterexample env (plan :: _plans) [(name, value)] =
  "\{name} = \{renderPlanValue env plan value}"
renderCounterexample env (plan :: plans) ((name, value) :: rest) = stringConcat
  [
    name,
    " = ",
    renderPlanValue env plan value,
    ", ",
    renderCounterexample env plans rest,
  ]
renderCounterexample _ _ [(name, _)] = name ++ " = <unplanned>"
renderCounterexample env [] ((name, _) :: rest) =
  "\{name} = <unplanned>, \{renderCounterexample env [] rest}"

-- A witness is written as `debug` writes the value. A piece that is a
-- constructor applied to something, or a negative number, is `Applied`: it
-- takes parentheses where it is a constructor argument and nowhere else.
-- lint-disable-next-line rule-clone-type
data Shown = Atom String | Applied String

shownText : Shown -> String
shownText (Atom text) = text
shownText (Applied text) = text

shownArg : Shown -> String
shownArg (Atom text) = text
shownArg (Applied text) = "(" ++ text ++ ")"

renderPlanValue : PlanEnv -> GenPlan -> Value e -> String
renderPlanValue env plan value = shownText (renderShown env plan value)

renderShown : PlanEnv -> GenPlan -> Value e -> Shown
renderShown _ GInt value = shownNumber value
renderShown _ GBool (VBool True) = Atom "True"
renderShown _ GBool (VBool False) = Atom "False"
renderShown _ GBool value = Atom (ppValue value)
renderShown _ GFloat value = shownNumber value
renderShown _ GChar (VChar c) =
  Atom (debugCharLit (arrayGetUnsafe 0 (stringToChars c)))
renderShown _ GChar value = Atom (ppValue value)
renderShown _ GString (VString s) = Atom (debugStringLit s)
renderShown _ GString value = Atom (ppValue value)
renderShown _ GUnit value = Atom (ppValue value)
renderShown env (GList plan) (VList values) =
  Atom ("[" ++ renderPlanValues env plan values ++ "]")
renderShown env (GArray plan) (VArray values) =
  Atom ("[|" ++ renderPlanValues env plan (arrayValues values) ++ "|]")
renderShown _ (GOption _) (VCon "None" []) = Atom "None"
renderShown env (GOption plan) (VCon "Some" [value]) =
  Applied ("Some " ++ shownArg (renderShown env plan value))
renderShown env (GResult err _) (VCon "Err" [value]) =
  Applied ("Err " ++ shownArg (renderShown env err value))
renderShown env (GResult _ ok) (VCon "Ok" [value]) =
  Applied ("Ok " ++ shownArg (renderShown env ok value))
renderShown env (GTuple plans) (VTuple values) =
  Atom ("(" ++ renderPlanValuePairs env plans values ++ ")")
renderShown env (nominal@(GNominal key _)) value =
  renderNominalValue env nominal key value
renderShown env (GCustom (CustomPlan key carrier _)) value =
  match displayCarrierPlans env (carrierArgs carrier)
    Some args => renderNominalValue env (GNominal key args) key value
    None => hiddenType key
renderShown _ _ _ = Atom "<value>"

-- A number renders as `debug` does, in parentheses when it is negative.
shownNumber : Value e -> Shown
shownNumber value =
  let text = ppValue value
  if startsWith "-" text then Applied text else Atom text

renderPlanValues : PlanEnv -> GenPlan -> List (Value e) -> String
renderPlanValues env plan xs0 = go xs0
  where
    go [] = ""
    go [value] = renderPlanValue env plan value
    go (value :: rest) = "\{renderPlanValue env plan value}, \{go rest}"

arrayValues : Array a -> List a
arrayValues values = arrayValuesGo values 0 (arrayLength values)

arrayValuesGo : Array a -> Int -> Int -> List a
arrayValuesGo values index0 size = go index0
  where
    go index
      | index >= size = []
      | otherwise = arrayGetUnsafe index values :: go (index + 1)

renderPlanValuePairs : PlanEnv -> List GenPlan -> List (Value e) -> String
renderPlanValuePairs _ [] [] = ""
renderPlanValuePairs env (plan :: plans) (value :: values) =
  let rendered = renderPlanValue env plan value
  if isEmptyL plans || isEmptyL values then
    rendered
  else
    "\{rendered}, \{renderPlanValuePairs env plans values}"
renderPlanValuePairs _ _ _ = "<value>"

renderNominalValue : PlanEnv -> GenPlan -> TypeKey -> Value e -> Shown
renderNominalValue env nominal key value = match planDef env key
  Ok (PlanDef _ owner _ visibility ctors) =>
    if nominalVisible env owner visibility then
      renderVisibleNominal env nominal key ctors value
    else
      hiddenType key
  Err _ => hiddenType key

nominalVisible : PlanEnv -> String -> PlanVisibility -> Bool
nominalVisible _ _ PlanPublicCtors = True
nominalVisible (PlanEnv root _ _ _ _) owner PlanLocal = owner == root
nominalVisible (PlanEnv root _ _ _ _) owner PlanAbstract = owner == root

hiddenType : TypeKey -> Shown
hiddenType (TypeKey name _) = Atom ("<" ++ name ++ ">")

renderVisibleNominal : PlanEnv ->
  GenPlan ->
  TypeKey ->
  List PlanCtor ->
  Value e ->
  Shown
renderVisibleNominal env nominal key ctors (VCon runtime values) =
  match runtimeCtor runtime ctors
    Some ctor => match instantiateCtor env nominal ctor
      Ok (fields@((Some _, _) :: _)) =>
        renderNamedCtor env ctor fields (zipNames (filterMap fst fields) values)
      Ok fields => renderPositionalCtor env ctor fields values
      Err _ => hiddenType key
    None => hiddenType key
renderVisibleNominal env nominal key ctors (VRecord runtime values) =
  match runtimeCtor runtime ctors
    Some ctor => match instantiateCtor env nominal ctor
      Ok fields => renderNamedCtor env ctor fields values
      Err _ => hiddenType key
    None => hiddenType key
renderVisibleNominal _ _ key _ _ = hiddenType key

runtimeCtor : String -> List PlanCtor -> Option PlanCtor
runtimeCtor _ [] = None
runtimeCtor runtime ((ctor@(PlanCtor _ actual _)) :: rest)
  | runtime == actual = Some ctor
  | otherwise = runtimeCtor runtime rest

renderPositionalCtor : PlanEnv ->
  PlanCtor ->
  List (Option String, GenPlan) ->
  List (Value e) ->
  Shown
renderPositionalCtor _ (PlanCtor source _ _) [] [] = Atom source
renderPositionalCtor env (PlanCtor source _ _) fields values =
  match renderArgs env fields values
    Some args => Applied (joinWith " " (source :: args))
    None => Atom "<value>"

renderNamedCtor : PlanEnv ->
  PlanCtor ->
  List (Option String, GenPlan) ->
  List (String, Value e) ->
  Shown
renderNamedCtor env (PlanCtor source _ _) fields values =
  Applied "\{source} { \{renderNamedFields env fields values} }"

-- The constructor arguments, each parenthesised where `debug` parenthesises it;
-- `None` when the fields and the values disagree in number.
renderArgs : PlanEnv ->
  List (Option String, GenPlan) ->
  List (Value e) ->
  Option (List String)
renderArgs _ [] [] = Some []
renderArgs env ((_, plan) :: plans) (value :: values) =
  map (shownArg (renderShown env plan value) :: _) (renderArgs env plans values)
renderArgs _ _ _ = None

renderNamedFields : PlanEnv ->
  List (Option String, GenPlan) ->
  List (String, Value e) ->
  String
renderNamedFields env xs0 values = go xs0
  where
    go [] = ""
    go ((Some name, plan) :: rest) = match lookupAssoc name values
      Some value =>
        let rendered = "\{name} = \{renderPlanValue env plan value}"
        if isEmptyL rest then rendered else "\{rendered}, \{go rest}"
      None => name ++ " = <value>"
    go ((None, _) :: _) = "<value>"

carrierArgs : Ty -> List Ty
carrierArgs carrier = carrierArgsGo [] carrier

carrierArgsGo : List Ty -> Ty -> List Ty
carrierArgsGo acc (TyApp head arg) = carrierArgsGo (arg :: acc) head
carrierArgsGo acc _ = acc

displayCarrierPlans : PlanEnv -> List Ty -> Option (List GenPlan)
displayCarrierPlans _ [] = Some []
displayCarrierPlans env (ty :: rest) = match (
  planFor env "" "display" ty,
  displayCarrierPlans env rest,
)
  (Ok plan, Some plans) => Some (plan :: plans)
  _ => None

export
hasProps : List Decl -> Bool
hasProps decls = anyDecl isProp decls

anyDecl : (Decl -> Bool) -> List Decl -> Bool
anyDecl _ [] = False
anyDecl p (d :: rest) = p d || anyDecl p rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "PropParam" true) (mem "Ty" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true) (mem "apply" false) (mem "eval" false) (mem "extendEnv" false) (mem "envFrameCells" false) (mem "force" false) (mem "lookupEnv" false) (mem "lookupRuntimeBinding" false) (mem "ppValue" false) (mem "readOutput" false) (mem "recordCreateValue" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "printedUnder" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "isEmptyL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "deleteEach" false) (mem "prepend" false) (mem "prependBefore" false) (mem "PlanEnv" true) (mem "PlanError" false) (mem "PlanModule" true) (mem "TypeKey" true) (mem "GenPlan" true) (mem "CustomPlan" true) (mem "PlanDef" true) (mem "PlanCtor" true) (mem "PlanVisibility" true) (mem "planFor" false) (mem "planErrorText" false) (mem "planDef" false) (mem "instantiateCtor" false) (mem "buildPlanEnv" false) (mem "buildPlanEnvModules" false) (mem "listLengthBound" false) (mem "ctorWeights" false) (mem "optionWeights" false) (mem "resultWeights" false) (mem "intMin" false) (mem "intMax" false) (mem "structuralRngSeed" false) (mem "structuralRngAdvance" false) (mem "structuralRngMix" false) (mem "structuralRngRange" false) (mem "structuralRngChoose" false) (mem "customPlansReachable" false) (mem "ShrinkAction" true) (mem "shrinkActions" false) (mem "IntShrinkStep" true) (mem "intShrinkSteps" false))))
(DTypeSig false "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig false "propRngStateRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "propRngStateRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig false "propSeedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "propSeedRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig false "customRngStateRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "customRngStateRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig false "customRngReadyRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "customRngReadyRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "customSeedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "customSeedRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig true "seedPropRng" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "seedPropRng" ((PVar "n")) (EBlock (DoLet false false (PVar "normalized") (EApp (EVar "structuralRngSeed") (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propRngStateRef")) (EVar "normalized"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propSeedRef")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customSeedRef")) (EVar "normalized"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "False")))))
(DTypeSig false "beginCustomPropStream" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "beginCustomPropStream" ((PVar "seed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customSeedRef")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "False")))))
(DTypeSig true "propSeedValue" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "propSeedValue" (PWild) (EUnOp "!" (EVar "propSeedRef")))
(DTypeSig false "rngNextLocal" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "rngNextLocal" (PWild) (EBlock (DoLet false false (PVar "s") (EApp (EVar "structuralRngAdvance") (EUnOp "!" (EVar "propRngStateRef")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propRngStateRef")) (EVar "s"))) (DoExpr (EApp (EVar "structuralRngMix") (EVar "s")))))
(DTypeSig false "randIntRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "randIntRange" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "structuralRngRange") (EApp (EVar "rngNextLocal") (ELit LUnit))) (EVar "lo")) (EVar "hi")))
(DTypeSig false "randBoolL" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "randBoolL" (PWild) (EBinOp "==" (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 2))) (ELit (LInt 1))))
(DData Public "PropHelper" () ((variant "PropHelper" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DData Abstract "GenEnv" () ((variant "GenEnv" (ConPos (TyCon "PlanEnv") (TyApp (TyCon "OrdMap") (TyCon "PropHelper"))))) ())
(DTypeSig true "buildGenEnv" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "GenEnv"))))
(DFunDef false "buildGenEnv" (PWild (PVar "allDecls")) (EApp (EApp (EVar "GenEnv") (EApp (EVar "buildPlanEnv") (EVar "allDecls"))) (EVar "omEmpty")))
(DTypeSig false "buildGenEnvWithPlan" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "PlanEnv") (TyCon "GenEnv"))))
(DFunDef false "buildGenEnvWithPlan" (PWild (PVar "planEnv")) (EApp (EApp (EVar "GenEnv") (EVar "planEnv")) (EVar "omEmpty")))
(DTypeSig true "buildGenEnvWithHelpers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyCon "GenEnv")))))
(DFunDef false "buildGenEnvWithHelpers" (PWild (PVar "planEnv") (PVar "helpers")) (EApp (EApp (EVar "GenEnv") (EVar "planEnv")) (EApp (EApp (EVar "helperMap") (EVar "helpers")) (EVar "omEmpty"))))
(DTypeSig false "helperMap" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "PropHelper")) (TyApp (TyCon "OrdMap") (TyCon "PropHelper")))))
(DFunDef false "helperMap" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "helperMap" ((PCons (PAs "helper" (PCon "PropHelper" (PVar "word") PWild PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "helperMap") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "helper")) (EVar "acc"))))
(DTypeSig false "genFloat" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "genFloat" (PWild) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 2000001)))) (DoExpr (EApp (EVar "VFloat") (EBinOp "-" (EBinOp "*" (EApp (EVar "intToFloat") (EVar "r")) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 1000000.0)))) (ELit (LFloat 1.0)))))))
(DTypeSig false "genCharStr" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "genCharStr" (PWild) (EMatch (EApp (EVar "charFromCode") (EBinOp "+" (ELit (LInt 32)) (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 95))))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString " ")))))
(DTypeSig false "genString" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "genString" (PWild) (EApp (EVar "stringConcat") (EApp (EVar "genStringGo") (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (ELit (LInt 10))))))
(DTypeSig false "genStringGo" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "genStringGo" ((PLit (LInt 0))) (EListLit))
(DFunDef false "genStringGo" ((PVar "n")) (EBinOp "::" (EApp (EVar "genCharStr") (ELit LUnit)) (EApp (EVar "genStringGo") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "shrinkInt" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "shrinkInt" ((PLit (LInt 0))) (EListLit))
(DFunDef false "shrinkInt" ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "step")) (EApp (EVar "VInt") (EApp (EApp (EVar "intShrinkCandidate") (EVar "n")) (EVar "step"))))) (EVar "intShrinkSteps")))
(DTypeSig false "intShrinkCandidate" (TyFun (TyCon "Int") (TyFun (TyCon "IntShrinkStep") (TyCon "Int"))))
(DFunDef false "intShrinkCandidate" (PWild (PCon "IntToZero")) (ELit (LInt 0)))
(DFunDef false "intShrinkCandidate" ((PVar "n") (PCon "IntHalf")) (EBinOp "/" (EVar "n") (ELit (LInt 2))))
(DFunDef false "intShrinkCandidate" ((PVar "n") (PCon "IntTowardZero")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig false "checkProp" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "checkProp" ((PVar "rootEnv") (PVar "body") (PVar "inputs")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "extendEnv") (EVar "rootEnv")) (EVar "inputs"))) (DoExpr (EMatch (EApp (EVar "force") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body"))) (arm (PCon "VBool" (PVar "b")) () (EVar "b")) (arm PWild () (EVar "False"))))))
(DData Public "PropOutcome" ("v") ((variant "PropPassed" (ConPos)) (variant "PropFailed" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "v"))) (TyCon "Bool")))) ())
(DTypeSig false "lineOfPropName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "lineOfPropName" ((PVar "name") (PVar "propLines")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "propLines"))))
(DTypeSig false "propLocPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "propLocPrefix" (PWild (PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "propLocPrefix" ((PVar "target") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))))
(DTypeSig false "runProp" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyEffect ("IO") (Some "e") (TyCon "Bool"))))))))))
(DFunDef false "runProp" ((PVar "facts") (PVar "genEnv") (PVar "evalEnv") (PCon "DProp" PWild (PVar "name") (PVar "params") (PVar "body")) (PVar "maxTests") (PVar "target") (PVar "propLines")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "lineOfPropName") (EVar "name")) (EVar "propLines"))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propLocPrefix") (EVar "target")) (EVar "line")))) (ELit (LString "Testing "))) (EApp (EVar "$core.display") (EApp (EVar "escStrLocal") (EVar "name")))) (ELit (LString " ... "))))) (DoLet false false (PVar "seedAtStart") (EUnOp "!" (EVar "propRngStateRef"))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "ERROR: ")) (EApp (EVar "planErrorText") (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "plans")) () (EMatch (EApp (EApp (EApp (EVar "helperFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "plans")) (arm (PCon "Some" (PVar "detail")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "ERROR: ")) (EVar "detail")))) (DoExpr (EVar "False")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "beginCustomPropStream") (EVar "seedAtStart"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (ELit (LInt 1))) (arm (PCon "PropPassed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "OK (")) (EApp (EVar "intToString") (EVar "maxTests"))) (ELit (LString " tests)"))))) (DoExpr (EVar "True")))) (arm (PCon "PropFailed" (PVar "run") (PVar "shrunk") (PVar "fuelExhausted")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAILED after ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "run")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "run") (ELit (LInt 1))) (ELit (LString " test")) (ELit (LString " tests"))))) (ELit (LString ""))))) (DoLet false false PWild (EIf (EVar "fuelExhausted") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  WARNING: shrink fuel exhausted after ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "shrinkFuel")))) (ELit (LString " steps; the counterexample below may not be minimal, and a shrink arm is probably cycling (see #1307).")))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seedAtStart")))) (ELit (LString " (rerun with: medaka test --seed "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seedAtStart")))) (ELit (LString " --filter "))) (EApp (EVar "$core.display") (EApp (EVar "escStrLocal") (EVar "name")))) (ELit (LString " <file>)"))))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "  Counterexample:")))) (DoExpr (EApp (EVar "printCounterexample") (EVar "shrunk"))) (DoExpr (EVar "False"))))))))))))))
(DFunDef false "runProp" ((PVar "_facts") (PVar "_genEnv") (PVar "_evalEnv") (PVar "_decl") (PVar "_maxTests") (PVar "_target") (PVar "_propLines")) (EVar "True"))
(DTypeSig false "findFailure" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "findFailure" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "maxTests") (PVar "run")) (EIf (EBinOp ">" (EVar "run") (EVar "maxTests")) (EVar "PropPassed") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EVar "genInputs") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailureStep") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (EVar "run")) (EVar "inputs")) (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "inputs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findFailurePlanned" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "findFailurePlanned" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "plans") (PVar "body") (PVar "maxTests") (PVar "run0")) (ELetGroup ((lgb "go" (clause ((PVar "run")) (EIf (EBinOp ">" (EVar "run") (EVar "maxTests")) (EVar "PropPassed") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EVar "genInputsPlanned") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "plans"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "inputs")) (EApp (EVar "go") (EBinOp "+" (EVar "run") (ELit (LInt 1)))) (EBlock (DoLet false false (PTuple (PVar "shrunk") (PVar "fuelExhausted")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoop") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EVar "PropFailed") (EVar "run")) (EVar "shrunk")) (EVar "fuelExhausted"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "run0"))))
(DTypeSig false "findFailureStep" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e")))))))))))))
(DFunDef false "findFailureStep" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "maxTests") (PVar "run") PWild (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (EBinOp "+" (EVar "run") (ELit (LInt 1)))))
(DFunDef false "findFailureStep" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") PWild (PVar "run") (PVar "inputs") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "shrunk") (PVar "fuelExhausted")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoop") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EVar "PropFailed") (EVar "run")) (EVar "shrunk")) (EVar "fuelExhausted")))))
(DTypeSig false "genInputs" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "genInputs" ((PVar "genEnv") (PVar "evalEnv") (PVar "params")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "PropParam" (PVar "x") PWild PWild (PVar "ty")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EVar "genParam") (EVar "genEnv")) (EVar "evalEnv")) (EVar "ty"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "params"))))
(DTypeSig false "genInputsPlanned" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genInputsPlanned" ((PVar "genEnv") (PVar "evalEnv") (PVar "params0") (PVar "plans0")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EListLit)) (clause ((PCons (PCon "PropParam" (PVar "x") PWild PWild PWild) (PVar "rest")) (PCons (PVar "plan") (PVar "plans"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "genEnv")) (EVar "evalEnv")) (ELit (LInt 0))) (EVar "plan"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "plans")))) (clause (PWild PWild) (EApp (EVar "panic") (ELit (LString "property runner: prepared parameter plan mismatch")))))) (EApp (EApp (EVar "go") (EVar "params0")) (EVar "plans0"))))
(DTypeSig false "genParam" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Ty") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "genParam" ((PAs "ge" (PCon "GenEnv" (PVar "planEnv") PWild)) (PVar "evalEnv") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "planEnv")) (ELit (LString ""))) (ELit (LString "property parameter"))) (EVar "ty")) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "evalEnv")) (ELit (LInt 0))) (EVar "plan"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "genFromPlan" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GInt")) (EApp (EVar "VInt") (EApp (EApp (EVar "randIntRange") (EVar "intMin")) (EVar "intMax"))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GBool")) (EApp (EVar "VBool") (EApp (EVar "randBoolL") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GFloat")) (EApp (EVar "genFloat") (ELit LUnit)))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GChar")) (EApp (EVar "VChar") (EApp (EVar "genCharStr") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GString")) (EApp (EVar "VString") (EApp (EVar "genString") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GUnit")) (EVar "VUnit"))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GList" (PVar "plan"))) (EApp (EVar "VList") (EApp (EApp (EApp (EApp (EApp (EVar "genPlanList") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "listLengthBound") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan"))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GArray" (PVar "plan"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "genPlanList") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "listLengthBound") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan")))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GOption" (PVar "plan"))) (EApp (EApp (EApp (EApp (EApp (EVar "chooseOption") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EApp (EVar "optionWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GResult" (PVar "err") (PVar "ok"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "chooseResult") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "err")) (EVar "ok")) (EApp (EApp (EApp (EApp (EVar "resultWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "err")) (EVar "ok"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GTuple" (PVar "plans"))) (EApp (EVar "VTuple") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth"))) (EVar "plans"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild))) (EMatch (EApp (EApp (EVar "planDef") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild PWild PWild PWild (PVar "ctors"))) () (EApp (EApp (EApp (EApp (EApp (EVar "genPlannedCtor") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "nominal")) (EApp (EApp (EVar "choosePlanCtor") (EVar "ctors")) (EApp (EApp (EApp (EVar "ctorWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "depth"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") PWild (PAs "custom" (PCon "GCustom" PWild))) (EApp (EApp (EApp (EVar "drawCustomArbitrary") (EVar "ge")) (EVar "env")) (EVar "custom")))
(DTypeSig false "genEnvPlan" (TyFun (TyCon "GenEnv") (TyCon "PlanEnv")))
(DFunDef false "genEnvPlan" ((PCon "GenEnv" (PVar "planEnv") PWild)) (EVar "planEnv"))
(DTypeSig false "drawCustomArbitrary" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "drawCustomArbitrary" ((PVar "ge") (PVar "env") (PVar "custom")) (EBlock (DoLet false false (PVar "programState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EVar "ensureCustomRandomState") (EVar "env"))) (DoLet false false (PTuple (PVar "hi") (PVar "lo")) (EUnOp "!" (EVar "customRngStateRef"))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))) (DoLet false false (PVar "value") (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild (PVar "genName") PWild)) () (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "genName")))) (EVar "VUnit")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper")))))) (DoLet false false (PVar "customState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngStateRef")) (EApp (EVar "u64Pair") (EVar "customState")))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EVar "programState"))) (DoExpr (EVar "value"))))
(DTypeSig false "customHelper" (TyFun (TyCon "GenEnv") (TyFun (TyCon "GenPlan") (TyApp (TyCon "Option") (TyCon "PropHelper")))))
(DFunDef false "customHelper" ((PCon "GenEnv" PWild (PVar "helpers")) (PCon "GCustom" (PCon "CustomPlan" PWild PWild (PVar "word")))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "helpers")))
(DFunDef false "customHelper" (PWild PWild) (EVar "None"))
(DTypeSig false "helperFailure" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helperFailure" ((PVar "ge") (PVar "env") (PVar "plans")) (EApp (EApp (EApp (EVar "helperFailureCustoms") (EVar "ge")) (EApp (EVar "envBindingNames") (EVar "env"))) (EApp (EApp (EVar "customPlansReachable") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "plans"))))
(DTypeSig false "helperFailureCustoms" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CustomPlan")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helperFailureCustoms" ((PVar "ge") (PVar "names") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "custom") (PVar "rest"))) (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EApp (EVar "GCustom") (EVar "custom"))) (arm (PCon "Some" (PCon "PropHelper" PWild (PVar "genName") (PVar "shrinkName"))) () (EMatch (ETuple (EApp (EApp (EVar "omHasKey") (EVar "genName")) (EVar "names")) (EApp (EApp (EVar "omHasKey") (EVar "shrinkName")) (EVar "names"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "go") (EVar "rest"))) (arm PWild () (EApp (EVar "Some") (ELit (LString "selected typed custom helper binding is unavailable")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LString "selected typed custom helper is unavailable")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "envBindingNames" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "envBindingNames" ((PVar "env")) (EApp (EApp (EVar "bindingNamesFrames") (EApp (EVar "envFrameCells") (EVar "env"))) (EVar "omEmpty")))
(DTypeSig false "bindingNamesFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindingNamesFrames" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "bindingNamesFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "bindingNamesFrames") (EVar "rest")) (EApp (EApp (EVar "bindingNamesFrame") (EVar "frame")) (EVar "names"))))
(DTypeSig false "bindingNamesFrame" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindingNamesFrame" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "bindingNamesFrame" ((PCons (PTuple (PVar "name") PWild) (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "bindingNamesFrame") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "names"))))
(DTypeSig false "ensureCustomRandomState" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "ensureCustomRandomState" ((PVar "env")) (EIf (EUnOp "!" (EVar "customRngReadyRef")) (ELit LUnit) (EBlock (DoLet false false (PVar "programState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "callRandomSetSeed") (EVar "env")) (EUnOp "!" (EVar "customSeedRef")))) (DoLet false false (PVar "seeded") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngStateRef")) (EApp (EVar "u64Pair") (EVar "seeded")))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EVar "programState"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "True"))))))
(DTypeSig false "readRandomState" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "readRandomState" ((PVar "env")) (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "randomState"))))) (EVar "VUnit"))))
(DTypeSig false "restoreRandomStateValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "restoreRandomStateValue" ((PVar "env") (PVar "state")) (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "restoreRandomState"))))) (EVar "state"))) (arm (PCon "VUnit") () (ELit LUnit)) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: restoreRandomState returned a non-Unit value"))))))
(DTypeSig false "callRandomSetSeed" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "callRandomSetSeed" ((PVar "env") (PVar "seed")) (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "setSeed"))))) (EApp (EVar "VInt") (EVar "seed")))) (arm (PCon "VUnit") () (ELit LUnit)) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: setSeed returned a non-Unit value"))))))
(DTypeSig false "u64Pair" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "u64Pair" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (ETuple (EVar "hi") (EVar "lo")))
(DFunDef false "u64Pair" (PWild) (EApp (EVar "panic") (ELit (LString "property runner: randomState returned a non-U64 value"))))
(DTypeSig false "genPlanList" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genPlanList" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "plan") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EListLit)) (clause ((PVar "n")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "chooseOption" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "chooseOption" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "plan") (PVar "weights")) (EIf (EApp (EVar "chooseWeight") (EVar "weights")) (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan"))))))
(DTypeSig false "chooseResult" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "chooseResult" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "err") (PVar "ok") (PVar "weights")) (EIf (EApp (EVar "chooseWeight") (EVar "weights")) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "err")))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "ok"))))))
(DTypeSig false "chooseWeight" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "chooseWeight" ((PCons (PVar "first") (PCons (PVar "second") PWild))) (EBlock (DoLet false false (PVar "total") (EBinOp "+" (EVar "first") (EVar "second"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "property runner: planner produced no finite branch"))) (EBinOp "<" (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))) (EVar "first"))))))
(DFunDef false "chooseWeight" (PWild) (EApp (EVar "panic") (ELit (LString "property runner: planner returned malformed branch weights"))))
(DTypeSig false "choosePlanCtor" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "PlanCtor"))))
(DFunDef false "choosePlanCtor" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "property runner: nominal type has no constructors"))))
(DFunDef false "choosePlanCtor" ((PVar "ctors") (PVar "weights")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "sumWeights") (EVar "weights"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "property runner: planner produced no finite constructor"))) (EApp (EApp (EApp (EVar "choosePlanCtorAt") (EVar "ctors")) (EVar "weights")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))))))))
(DTypeSig false "choosePlanCtorAt" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "PlanCtor")))))
(DFunDef false "choosePlanCtorAt" ((PCons (PVar "ctor") PWild) (PList) PWild) (EVar "ctor"))
(DFunDef false "choosePlanCtorAt" ((PCons (PVar "ctor") PWild) (PCons (PVar "weight") PWild) (PVar "n")) (EIf (EBinOp "<" (EVar "n") (EVar "weight")) (EVar "ctor") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "choosePlanCtorAt" ((PCons PWild (PVar "ctors")) (PCons (PVar "weight") (PVar "weights")) (PVar "n")) (EApp (EApp (EApp (EVar "choosePlanCtorAt") (EVar "ctors")) (EVar "weights")) (EBinOp "-" (EVar "n") (EVar "weight"))))
(DFunDef false "choosePlanCtorAt" ((PList) PWild PWild) (EApp (EVar "panic") (ELit (LString "property runner: constructor weights were empty"))))
(DTypeSig false "sumWeights" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "sumWeights" ((PList)) (ELit (LInt 0)))
(DFunDef false "sumWeights" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "+" (EVar "n") (EApp (EVar "sumWeights") (EVar "rest"))))
(DTypeSig false "nthList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyVar "a"))))
(DFunDef false "nthList" ((PCons (PVar "x") PWild) (PLit (LInt 0))) (EVar "x"))
(DFunDef false "nthList" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "nthList") (EVar "rest")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))
(DFunDef false "nthList" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "property runner: index out of range"))))
(DTypeSig false "genPlannedCtor" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "PlanCtor") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "genPlannedCtor" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "nominal") (PAs "ctor" (PCon "PlanCtor" PWild (PVar "runtime") PWild))) (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EVar "plannedCtorValue") (EVar "runtime")) (EApp (EApp (EApp (EApp (EVar "genPlannedFields") (EVar "ge")) (EVar "env")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "fields")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "genPlannedFields" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genPlannedFields" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "plan")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "plannedCtorValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PList)) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EListLit)))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PCons (PTuple (PCon "Some" (PVar "name")) (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "recordCreateValue") (EVar "runtime")) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EVar "namedPlanFields") (EVar "rest")))))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PCons (PTuple (PCon "None") (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EBinOp "::" (EVar "value") (EApp (EVar "positionalPlanFields") (EVar "rest")))))
(DTypeSig false "namedPlanFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "namedPlanFields" ((PList)) (EListLit))
(DFunDef false "namedPlanFields" ((PCons (PTuple (PCon "Some" (PVar "name")) (PVar "value")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EVar "namedPlanFields") (EVar "rest"))))
(DFunDef false "namedPlanFields" ((PCons (PTuple (PCon "None") PWild) PWild)) (EApp (EVar "panic") (ELit (LString "property runner: mixed positional and named constructor fields"))))
(DTypeSig false "positionalPlanFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "positionalPlanFields" ((PList)) (EListLit))
(DFunDef false "positionalPlanFields" ((PCons (PTuple (PCon "None") (PVar "value")) (PVar "rest"))) (EBinOp "::" (EVar "value") (EApp (EVar "positionalPlanFields") (EVar "rest"))))
(DFunDef false "positionalPlanFields" ((PCons (PTuple (PCon "Some" PWild) PWild) PWild)) (EApp (EVar "panic") (ELit (LString "property runner: mixed positional and named constructor fields"))))
(DTypeSig false "shrinkForParam" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "shrinkForParam" ((PVar "ge") (PVar "env") (PVar "ty") (PVar "value")) (EMatch (EApp (EApp (EApp (EApp (EVar "planFor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (ELit (LString ""))) (ELit (LString "property parameter"))) (EVar "ty")) (arm (PCon "Ok" (PAs "custom" (PCon "GCustom" PWild))) () (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild PWild (PVar "shrinkName"))) () (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "shrinkName")))) (EVar "value"))) (arm (PCon "VList" (PVar "smaller")) () (EVar "smaller")) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: typed custom shrink returned a non-List value")))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper")))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "shrinkCustom" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "shrinkCustom" ((PVar "ge") (PVar "env") (PVar "custom") (PVar "value")) (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild PWild (PVar "shrinkName"))) () (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "shrinkName")))) (EVar "value"))) (arm (PCon "VList" (PVar "smaller")) () (EVar "smaller")) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: typed custom shrink returned a non-List value")))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper"))))))
(DTypeSig false "structuralShrink" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GInt") (PCon "VInt" (PVar "n"))) (EApp (EVar "shrinkInt") (EVar "n")))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GBool") (PCon "VBool" (PCon "True"))) (EListLit (EApp (EVar "VBool") (EVar "False"))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GBool") PWild) (EListLit))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GFloat") (PCon "VFloat" (PVar "x"))) (EIf (EBinOp "==" (EVar "x") (ELit (LFloat 0.0))) (EListLit) (EListLit (EApp (EVar "VFloat") (ELit (LFloat 0.0))) (EApp (EVar "VFloat") (EBinOp "/" (EVar "x") (ELit (LFloat 2.0)))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GString") (PCon "VString" (PVar "s"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EListLit) (EListLit (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (EVar "s"))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GChar") (PCon "VChar" PWild)) (EListLit))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GUnit") PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GList" (PVar "plan")) (PCon "VList" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkListByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values")) (EApp (EVar "shrinkActions") (EApp (EVar "GList") (EVar "plan")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GArray" (PVar "plan")) (PCon "VArray" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkArrayByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EApp (EVar "toList") (EVar "values"))) (EApp (EVar "shrinkActions") (EApp (EVar "GArray") (EVar "plan")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GOption" (PVar "plan")) (PCon "VCon" (PLit (LString "Some")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkOptionByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value")) (EApp (EVar "shrinkActions") (EApp (EVar "GOption") (EVar "plan")))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GOption" PWild) PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "result" (PCon "GResult" (PVar "err") PWild)) (PCon "VCon" (PLit (LString "Err")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkResultByActions") (EVar "ge")) (EVar "env")) (EVar "err")) (ELit (LString "Err"))) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "result"))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "result" (PCon "GResult" PWild (PVar "ok"))) (PCon "VCon" (PLit (LString "Ok")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkResultByActions") (EVar "ge")) (EVar "env")) (EVar "ok")) (ELit (LString "Ok"))) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "result"))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GResult" PWild PWild) PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GTuple" (PVar "plans")) (PCon "VTuple" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkTupleByActions") (EVar "ge")) (EVar "env")) (EVar "plans")) (EVar "values")) (EApp (EVar "shrinkActions") (EApp (EVar "GTuple") (EVar "plans")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominal") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "value")))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "custom" (PCon "GCustom" PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "shrinkCustom") (EVar "ge")) (EVar "env")) (EVar "custom")) (EVar "value")))
(DFunDef false "structuralShrink" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "shrinkListByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkListByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DeleteElements") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "VList")) (EApp (EVar "deleteEach") (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "VList")) (EApp (EApp (EApp (EApp (EVar "shrinkElements") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkArrayByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkArrayByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DeleteElements") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EVar "deleteEach") (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "shrinkElements") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkOptionByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkOptionByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ReplaceEarlierNullary") (PVar "actions"))) (EBinOp "::" (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "v"))))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkResultByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "shrinkResultByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "tag") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EVar "VCon") (EVar "tag")) (EListLit (EVar "v"))))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkTupleByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkTupleByActions" ((PVar "ge") (PVar "env") (PVar "plans") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "VTuple")) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EVar "plans")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkElements" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkElements" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "value") (PVar "values"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "map") (EApp (EVar "prependBefore") (EVar "values"))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value")))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "map") (EApp (EVar "prepend") (EVar "value"))) (EApp (EVar "go") (EVar "values"))))))))) (EApp (EVar "go") (EVar "values0"))))
(DTypeSig false "shrinkPlanValues" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkPlanValues" ((PVar "ge") (PVar "env") (PVar "plans0") (PVar "values0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "plan") (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "prependBefore") (EVar "values"))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EApp (EVar "map") (EApp (EVar "prepend") (EVar "value"))) (EApp (EApp (EVar "go") (EVar "plans")) (EVar "values"))))))) (EApp (EApp (EVar "go") (EVar "plans0")) (EVar "values0"))))
(DTypeSig false "shrinkNominal" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkNominal" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "key") (PVar "value")) (EMatch (EApp (EApp (EVar "planDef") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild PWild PWild PWild (PVar "ctors"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominalByActions") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "ctors")) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "nominal")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "shrinkNominalByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "shrinkNominalByActions" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ReplaceEarlierNullary") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "earlierNullaryCtorValue") (EVar "ctors")) (EVar "value")) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominalFields") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "ctors")) (EVar "value")) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "earlierNullaryCtorValue" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "earlierNullaryCtorValue" ((PVar "ctors") (PVar "value")) (EMatch (EApp (EVar "nominalRuntime") (EVar "value")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "runtime")) () (EMatch (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "ctors")) (EVar "runtime")) (EVar "None")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "PlanCtor" PWild (PVar "earlierRuntime") (PList))) () (EListLit (EApp (EApp (EVar "VCon") (EVar "earlierRuntime")) (EListLit)))) (arm (PCon "Some" PWild) () (EListLit))))))
(DTypeSig false "nominalRuntime" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nominalRuntime" ((PCon "VCon" (PVar "runtime") PWild)) (EApp (EVar "Some") (EVar "runtime")))
(DFunDef false "nominalRuntime" ((PCon "VRecord" (PVar "runtime") PWild)) (EApp (EVar "Some") (EVar "runtime")))
(DFunDef false "nominalRuntime" (PWild) (EVar "None"))
(DTypeSig false "earlierNullaryCtor" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor"))))))
(DFunDef false "earlierNullaryCtor" ((PList) PWild (PVar "earlier")) (EVar "earlier"))
(DFunDef false "earlierNullaryCtor" ((PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "runtime") (PList))) (PVar "rest")) (PVar "current") (PCon "None")) (EIf (EBinOp "==" (EVar "runtime") (EVar "current")) (EVar "None") (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "rest")) (EVar "current")) (EApp (EVar "Some") (EVar "ctor")))))
(DFunDef false "earlierNullaryCtor" ((PCons (PCon "PlanCtor" PWild (PVar "runtime") PWild) (PVar "rest")) (PVar "current") (PVar "earlier")) (EIf (EBinOp "==" (EVar "runtime") (EVar "current")) (EVar "earlier") (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "rest")) (EVar "current")) (EVar "earlier"))))
(DTypeSig false "shrinkNominalFields" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkNominalFields" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PCon "VCon" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EVar "map") (ELam ((PVar "vs")) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EVar "vs")))) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EApp (EVar "fieldPlans") (EVar "fields"))) (EVar "values")))) (arm (PCon "Err" PWild) () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "shrinkNominalFields" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PCon "VRecord" (PVar "runtime") (PVar "fields"))) (EMatch (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EVar "map") (ELam ((PVar "vs")) (EApp (EApp (EVar "VRecord") (EVar "runtime")) (EApp (EApp (EVar "zipNames") (EApp (EVar "fieldNames") (EVar "fields"))) (EVar "vs"))))) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EApp (EVar "fieldPlans") (EVar "plans"))) (EApp (EVar "fieldValues") (EVar "fields"))))) (arm (PCon "Err" PWild) () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "shrinkNominalFields" (PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "planCtorRuntime" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor")))))
(DFunDef false "planCtorRuntime" (PWild (PList)) (EVar "None"))
(DFunDef false "planCtorRuntime" ((PVar "runtime") (PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "actual") PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "runtime") (EVar "actual")) (EApp (EVar "Some") (EVar "ctor")) (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "rest"))))
(DTypeSig false "fieldPlans" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "fieldPlans" ((PList)) (EListLit))
(DFunDef false "fieldPlans" ((PCons (PTuple PWild (PVar "plan")) (PVar "rest"))) (EBinOp "::" (EVar "plan") (EApp (EVar "fieldPlans") (EVar "rest"))))
(DTypeSig false "fieldNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldNames" ((PList)) (EListLit))
(DFunDef false "fieldNames" ((PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "fieldNames") (EVar "rest"))))
(DTypeSig false "fieldValues" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fieldValues" ((PList)) (EListLit))
(DFunDef false "fieldValues" ((PCons (PTuple PWild (PVar "value")) (PVar "rest"))) (EBinOp "::" (EVar "value") (EApp (EVar "fieldValues") (EVar "rest"))))
(DTypeSig false "zipNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "zipNames" ((PList) PWild) (EListLit))
(DFunDef false "zipNames" (PWild (PList)) (EListLit))
(DFunDef false "zipNames" ((PCons (PVar "name") (PVar "names")) (PCons (PVar "value") (PVar "values"))) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EApp (EVar "zipNames") (EVar "names")) (EVar "values"))))
(DTypeSig false "printCounterexample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printCounterexample" ((PList)) (ELit LUnit))
(DFunDef false "printCounterexample" ((PCons (PTuple (PVar "x") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "v")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "printCounterexample") (EVar "rest")))))
(DTypeSig false "escStrLocal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStrLocal" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "s")) (ELit (LString "\""))))
(DTypeSig false "shrinkFuel" (TyCon "Int"))
(DFunDef false "shrinkFuel" () (ELit (LInt 10000)))
(DTypeSig false "shrinkLoop" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool")))))))))
(DFunDef false "shrinkLoop" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoopFuel") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "candidate")) (EVar "shrinkFuel")))
(DTypeSig false "shrinkLoopFuel" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool"))))))))))
(DFunDef false "shrinkLoopFuel" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate0") (PVar "fuel0")) (ELetGroup ((lgb "go" (clause ((PVar "candidate") (PLit (LInt 0))) (ETuple (EVar "candidate") (EVar "True"))) (clause ((PVar "candidate") (PVar "fuel")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "tryShrinkOne") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "candidate")) (ELit (LInt 0))) (arm (PCon "Some" (PVar "better")) () (EApp (EApp (EVar "go") (EVar "better")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))) (arm (PCon "None") () (ETuple (EVar "candidate") (EVar "False"))))))) (EApp (EApp (EVar "go") (EVar "candidate0")) (EVar "fuel0"))))
(DTypeSig false "tryShrinkOne" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))))))
(DFunDef false "tryShrinkOne" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "listLen") (EVar "params"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PCon "PropParam" (PVar "x") PWild PWild (PVar "ty")) (EApp (EApp (EVar "nthList") (EVar "params")) (EVar "i"))) (DoLet false false (PVar "currentV") (EApp (EApp (EVar "assocVal") (EVar "x")) (EVar "candidate"))) (DoLet false false (PVar "smaller") (EApp (EApp (EApp (EApp (EVar "shrinkForParam") (EVar "genEnv")) (EVar "evalEnv")) (EVar "ty")) (EVar "currentV"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findSmaller") (EVar "evalEnv")) (EVar "body")) (EVar "candidate")) (EVar "x")) (EVar "smaller")) (arm (PCon "Some" (PVar "better")) () (EApp (EVar "Some") (EVar "better"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "findSmaller" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "findSmaller" ((PVar "evalEnv") (PVar "body") (PVar "candidate") (PVar "x") (PVar "arg40")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "sv") (PVar "rest"))) (EBlock (DoLet false false (PVar "candidate2") (EApp (EApp (EApp (EVar "replaceVal") (EVar "x")) (EVar "sv")) (EVar "candidate"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "candidate2")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "Some") (EVar "candidate2")))))))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "assocVal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "assocVal" ((PVar "x") (PVar "kvs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "kvs")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "prop shrink: missing binding ")) (EVar "x"))))))
(DTypeSig false "replaceVal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "replaceVal" ((PVar "x") (PVar "sv") (PVar "vals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "x")) (EBinOp "::" (ETuple (EVar "k") (EVar "sv")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "vals"))))
(DTypeSig false "isProp" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isProp" ((PCon "DProp" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isProp" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isProp") (EVar "d")))
(DFunDef false "isProp" (PWild) (EVar "False"))
(DTypeSig true "filterProps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "filterProps" ((PVar "decls")) (EApp (EApp (EVar "filterDecls") (EVar "isProp")) (EVar "decls")))
(DTypeSig false "filterDecls" (TyFun (TyFun (TyCon "Decl") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterDecls" (PWild (PList)) (EListLit))
(DFunDef false "filterDecls" ((PVar "p") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "d")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "filterDecls") (EVar "p")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterDecls") (EVar "p")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "filterPropsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterPropsByName" ((PCon "None") (PVar "decls")) (EVar "decls"))
(DFunDef false "filterPropsByName" ((PCon "Some" (PVar "sub")) (PVar "decls")) (EApp (EApp (EVar "filterDecls") (EApp (EVar "propNameMatches") (EVar "sub"))) (EVar "decls")))
(DTypeSig false "propNameMatches" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "propNameMatches" ((PVar "sub") (PCon "DProp" PWild (PVar "name") PWild PWild)) (EApp (EApp (EVar "substringMatch") (EVar "sub")) (EVar "name")))
(DFunDef false "propNameMatches" (PWild PWild) (EVar "False"))
(DTypeSig true "runAllProps" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") (Some "e") (TyCon "Bool")))))))))))
(DFunDef false "runAllProps" ((PVar "facts") (PVar "cases") (PVar "filterOpt") (PVar "target") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EBlock (DoLet false false (PVar "props") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "program")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "props")) (EVar "True") (EBlock (DoLet false false (PVar "genEnv") (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEach") (EVar "facts")) (EVar "cases")) (EVar "target")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "props"))) (DoLet false false (PVar "nPass") (EApp (EVar "countTrue") (EVar "results"))) (DoLet false false (PVar "nFail") (EBinOp "-" (EApp (EVar "listLen") (EVar "results")) (EVar "nPass"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nPass")))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nFail")))) (ELit (LString " failed"))))) (DoExpr (EBinOp "==" (EVar "nFail") (ELit (LInt 0)))))))))
(DTypeSig false "runEach" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") (Some "e") (TyApp (TyCon "List") (TyCon "Bool")))))))))))
(DFunDef false "runEach" ((PVar "facts") (PVar "cases") (PVar "target") (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "props")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProp") (EVar "facts")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "p")) (EVar "cases")) (EVar "target")) (EVar "propLines")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "props"))))
(DTypeSig false "countTrue" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "countTrue" ((PList)) (ELit (LInt 0)))
(DFunDef false "countTrue" ((PCons (PCon "True") (PVar "rest"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "countTrue") (EVar "rest"))))
(DFunDef false "countTrue" ((PCons (PCon "False") (PVar "rest"))) (EApp (EVar "countTrue") (EVar "rest")))
(DData Public "PropStatus" () ((variant "PropPassedResult" (ConPos)) (variant "PropFailedResult" (ConPos)) (variant "PropErroredResult" (ConPos))) ())
(DData Public "PropFailureKind" () ((variant "PropLawFalse" (ConPos)) (variant "PropCapabilityError" (ConPos)) (variant "PropBuildError" (ConPos)) (variant "PropRuntimeError" (ConPos)) (variant "PropProtocolError" (ConPos)) (variant "PropTypeError" (ConPos))) ())
(DData Public "PropRequest" () ((variant "PropRequest" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig true "propRequestName" (TyFun (TyCon "PropRequest") (TyCon "String")))
(DFunDef false "propRequestName" ((PCon "PropRequest" (PVar "name") PWild PWild)) (EVar "name"))
(DTypeSig true "propRequestSeed" (TyFun (TyCon "PropRequest") (TyCon "Int")))
(DFunDef false "propRequestSeed" ((PCon "PropRequest" PWild (PVar "seed") PWild)) (EVar "seed"))
(DTypeSig true "propRequestCases" (TyFun (TyCon "PropRequest") (TyCon "Int")))
(DFunDef false "propRequestCases" ((PCon "PropRequest" PWild PWild (PVar "cases"))) (EVar "cases"))
(DData Public "PropResult" () ((variant "PropResult" (ConPos (TyCon "String") (TyCon "String") (TyCon "PropStatus") (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "PreparedPropRequest" () ((variant "PreparedRun" (ConPos (TyCon "PropRequest") (TyCon "Decl") (TyApp (TyCon "List") (TyCon "GenPlan")))) (variant "PreparedResult" (ConPos (TyCon "PropResult")))) ())
(DTypeSig true "propResultName" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultName" ((PCon "PropResult" PWild (PVar "n") PWild PWild PWild PWild PWild)) (EVar "n"))
(DTypeSig true "propResultEngine" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultEngine" ((PCon "PropResult" (PVar "e") PWild PWild PWild PWild PWild PWild)) (EVar "e"))
(DTypeSig true "propResultPassed" (TyFun (TyCon "PropResult") (TyCon "Bool")))
(DFunDef false "propResultPassed" ((PCon "PropResult" PWild PWild (PCon "PropPassedResult") PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "propResultPassed" (PWild) (EVar "False"))
(DTypeSig true "propResultDetail" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultDetail" ((PCon "PropResult" PWild PWild PWild PWild (PVar "d") PWild PWild)) (EVar "d"))
(DTypeSig true "propResultStatus" (TyFun (TyCon "PropResult") (TyCon "PropStatus")))
(DFunDef false "propResultStatus" ((PCon "PropResult" PWild PWild (PVar "s") PWild PWild PWild PWild)) (EVar "s"))
(DTypeSig true "propResultFailureKind" (TyFun (TyCon "PropResult") (TyApp (TyCon "Option") (TyCon "PropFailureKind"))))
(DFunDef false "propResultFailureKind" ((PCon "PropResult" PWild PWild PWild (PVar "kind") PWild PWild PWild)) (EVar "kind"))
(DTypeSig true "propResultSeed" (TyFun (TyCon "PropResult") (TyCon "Int")))
(DFunDef false "propResultSeed" ((PCon "PropResult" PWild PWild PWild PWild PWild (PVar "seed") PWild)) (EVar "seed"))
(DTypeSig true "propResultCases" (TyFun (TyCon "PropResult") (TyCon "Int")))
(DFunDef false "propResultCases" ((PCon "PropResult" PWild PWild PWild PWild PWild PWild (PVar "cases"))) (EVar "cases"))
(DTypeSig true "runAllPropsResults" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runAllPropsResults" ((PVar "facts") (PVar "cases") (PVar "filterOpt") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EBlock (DoLet false false (PVar "props") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "program")))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "props")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEachResult") (EVar "cases")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props"))))))
(DTypeSig true "runAllPropRequestsResults" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runAllPropRequestsResults" ((PVar "facts") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequests") (EVar "facts")) (EVar "requests")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program"))))
(DTypeSig true "runAllPlannedPropRequestsResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runAllPlannedPropRequestsResults" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program")) (EMatch (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules")) (arm (PCon "Ok" (PVar "planEnv")) () (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsInEnv") (EVar "requests")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnvWithPlan") (EApp (EVar "runtimeModuleDecls") (EVar "modules"))) (EVar "planEnv"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program")))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "map") (EApp (EVar "requestPlanError") (EVar "err"))) (EVar "requests")))))
(DTypeSig true "preparePlannedPropRequests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "preparePlannedPropRequests" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "rootProps")) (EApp (EApp (EVar "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EApp (EApp (EApp (EApp (EVar "prepareRequests") (EVar "env")) (EVar "requests")) (EVar "requests")) (EApp (EVar "filterProps") (EVar "rootProps")))))) (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules"))))
(DTypeSig false "prepareRequests" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "prepareRequests" ((PVar "env") (PVar "all") (PVar "requests0") (PVar "props")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EIf (EApp (EApp (EVar "requestNameRepeated") (EVar "name")) (EVar "all")) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "duplicateRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property request has a non-positive case count"))) (EVar "seed")) (EVar "cases"))) (EMatch (EApp (EApp (EVar "propsNamed") (EVar "name")) (EVar "props")) (arm (PList (PAs "decl" (PCon "DProp" PWild PWild (PVar "params") PWild))) () (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EVar "env")) (EVar "name")) (EVar "params")) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EVar "PreparedRun") (EVar "request")) (EVar "decl")) (EVar "plans"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "e")))))) (arm (PList) () (EApp (EVar "PreparedResult") (EApp (EVar "missingRequest") (EVar "request")))) (arm PWild () (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request is ambiguous: the root module declares '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases")))))))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "requests0"))))
(DTypeSig true "runPreparedPropRequestsResults" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedPropRequestsResults" ((PVar "planEnv") (PVar "helpers") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "runtimeDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedRows") (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EVar "runtimeDecls")) (EVar "planEnv")) (EVar "helpers"))) (ELit (LInt 0))) (EVar "rows")) (EVar "propLines")) (EVar "evalEnv")) (ELam (PWild PWild) (ELit LUnit))))
(DTypeSig true "streamPreparedPropRequests" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect () (Some "e") (TyCon "Unit"))))))))))
(DFunDef false "streamPreparedPropRequests" ((PVar "planEnv") (PVar "helpers") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "runtimeDecls") (PVar "onRow")) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedRows") (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EVar "runtimeDecls")) (EVar "planEnv")) (EVar "helpers"))) (ELit (LInt 0))) (EVar "rows")) (EVar "propLines")) (EVar "evalEnv")) (EVar "onRow"))) (DoExpr (ELit LUnit))))
(DTypeSig false "runPreparedRows" (TyFun (TyCon "GenEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedRows" ((PVar "genEnv") (PVar "i0") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "onRow")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "onRow") (EVar "i")) (EVar "result"))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (clause ((PVar "i") (PCons (PCon "PreparedRun" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PCon "DProp" PWild PWild (PVar "params") (PVar "body")) (PVar "plans")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "seedPropRng") (EVar "seed"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "evalEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailurePlanned") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "plans")) (EVar "body")) (EVar "cases")) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "onRow") (EVar "i")) (EVar "result"))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "i")) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "rows"))))
(DTypeSig true "runAllPlannedPropRequestsWithHelpersResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runAllPlannedPropRequestsWithHelpersResults" ((PVar "root") (PVar "modules") (PVar "helpers") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program")) (EMatch (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules")) (arm (PCon "Ok" (PVar "planEnv")) () (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsInEnv") (EVar "requests")) (EVar "propLines")) (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EApp (EVar "runtimeModuleDecls") (EVar "modules"))) (EVar "planEnv")) (EVar "helpers"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program")))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "map") (EApp (EVar "requestPlanError") (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runtimeModuleDecls" (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "runtimeModuleDecls" ((PList)) (EListLit))
(DFunDef false "runtimeModuleDecls" ((PCons (PCon "PlanModule" PWild PWild (PVar "runtime")) (PVar "rest"))) (EBinOp "++" (EVar "runtime") (EApp (EVar "runtimeModuleDecls") (EVar "rest"))))
(DTypeSig false "requestPlanError" (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "requestPlanError" ((PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "err")))
(DTypeSig false "runPropRequests" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPropRequests" ((PVar "facts") (PVar "requests") (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "props")) (EBlock (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EVar "requests")) (EVar "requests")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props")))))
(DTypeSig false "runPropRequestsInEnv" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPropRequestsInEnv" ((PVar "requests") (PVar "propLines") (PVar "genEnv") (PVar "rootEnv") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EVar "requests")) (EVar "requests")) (EVar "propLines")) (EVar "genEnv")) (EListLit)) (EVar "rootEnv")) (EVar "props")))
(DTypeSig false "runPropRequestsChecked" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runPropRequestsChecked" (PWild (PList) PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runPropRequestsChecked" ((PVar "all") (PCons (PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest")) (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "rootEnv") (PVar "props")) (EBlock (DoLet false false (PVar "result") (EIf (EApp (EApp (EVar "requestNameRepeated") (EVar "name")) (EVar "all")) (EApp (EApp (EApp (EVar "duplicateRequest") (EVar "name")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequest") (EVar "request")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props")))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EVar "all")) (EVar "rest")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props"))))))
(DTypeSig false "requestNameRepeated" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyCon "Bool"))))
(DFunDef false "requestNameRepeated" ((PVar "name") (PVar "requests")) (EBinOp ">" (EApp (EApp (EVar "requestNameCount") (EVar "name")) (EVar "requests")) (ELit (LInt 1))))
(DTypeSig false "requestNameCount" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyCon "Int"))))
(DFunDef false "requestNameCount" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "requestNameCount" ((PVar "name") (PCons (PCon "PropRequest" (PVar "actual") PWild PWild) (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "==" (EVar "name") (EVar "actual")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EApp (EVar "requestNameCount") (EVar "name")) (EVar "rest"))))
(DTypeSig false "duplicateRequest" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "PropResult")))))
(DFunDef false "duplicateRequest" ((PVar "name") (PVar "seed") (PVar "cases")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request names '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runPropRequest" (TyFun (TyCon "PropRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyCon "PropResult")))))))))
(DFunDef false "runPropRequest" ((PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "propLines") (PVar "genEnv") PWild (PVar "rootEnv") (PVar "props")) (EBlock (DoLet false false (PVar "matches") (EApp (EApp (EVar "propsNamed") (EVar "name")) (EVar "props"))) (DoExpr (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property request has a non-positive case count"))) (EVar "seed")) (EVar "cases")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "matches")) (ELit (LInt 1))) (EBlock (DoExpr (EApp (EVar "seedPropRng") (EVar "seed"))) (DoExpr (EMatch (EVar "matches") (arm (PList (PCon "DProp" PWild PWild (PVar "params") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "e"))) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "rootEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "cases")) (ELit (LInt 1)))))))) (arm PWild () (EApp (EVar "missingRequest") (EVar "request")))))) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "matches")) (ELit (LInt 0))) (EApp (EVar "missingRequest") (EVar "request")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request is ambiguous: the root module declares '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases"))))))))
(DTypeSig false "propsNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "propsNamed" (PWild (PList)) (EListLit))
(DFunDef false "propsNamed" ((PVar "wanted") (PCons (PAs "d" (PCon "DProp" PWild (PVar "name") PWild PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "wanted") (EVar "name")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "propsNamed" ((PVar "wanted") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest")))
(DTypeSig false "missingRequest" (TyFun (TyCon "PropRequest") (TyCon "PropResult")))
(DFunDef false "missingRequest" ((PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request names no root declaration '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runEachResult" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runEachResult" ((PVar "cases") (PVar "propLines") (PVar "genEnv") (PVar "_evalEnv") (PVar "rootEnv") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") (PVar "params") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "seedAtStart") (EUnOp "!" (EVar "propRngStateRef"))) (DoExpr (EBinOp "::" (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seedAtStart")) (EVar "cases")) (EVar "e"))) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "rootEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seedAtStart")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "cases")) (ELit (LInt 1))))))) (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "planPropParams" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyApp (TyCon "List") (TyCon "GenPlan")))))))
(DFunDef false "planPropParams" ((PVar "planEnv") (PVar "propName") (PVar "params0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PCon "PropParam" (PVar "param") PWild PWild (PVar "ty")) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "planEnv")) (EVar "propName")) (EVar "param")) (EVar "ty")) (EApp (EVar "go") (EVar "rest"))) (arm (PTuple (PCon "Ok" (PVar "plan")) (PCon "Ok" (PVar "plans"))) () (EApp (EVar "Ok") (EBinOp "::" (EVar "plan") (EVar "plans")))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "Err") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))))))) (EApp (EVar "go") (EVar "params0"))))
(DTypeSig false "capabilityResult" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "PlanError") (TyCon "PropResult"))))))
(DFunDef false "capabilityResult" ((PVar "name") (PVar "seed") (PVar "cases") (PVar "err")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runtimeResult" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "PropResult"))))))
(DFunDef false "runtimeResult" ((PVar "name") (PVar "seed") (PVar "cases") (PVar "detail")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runPlannedProp" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))))) (TyEffect () (Some "e") (TyCon "PropResult"))))))))))))
(DFunDef false "runPlannedProp" ((PVar "genEnv") (PVar "env") (PVar "body") (PVar "plans") (PVar "name") (PVar "seed") (PVar "cases") (PVar "propLines") (PVar "finder")) (EMatch (EApp (EApp (EApp (EVar "helperFailure") (EVar "genEnv")) (EVar "env")) (EVar "plans")) (arm (PCon "Some" (PVar "detail")) () (EApp (EApp (EApp (EApp (EVar "runtimeResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "detail"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "beginCustomPropStream") (EVar "seed"))) (DoLet false false (PVar "outcome") (EApp (EVar "finder") (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propResultOf") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "plans")) (EVar "cases")) (EVar "seed")) (EApp (EApp (EVar "lineOfPropName") (EVar "name")) (EVar "propLines"))) (EVar "name")) (EVar "outcome"))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "PropFailed" PWild (PVar "shrunk") PWild) () (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EApp (EVar "checkProp") (EVar "env")) (EVar "body")) (EVar "shrunk"))) (DoExpr (EApp (EApp (EVar "withReplayPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (EVar "row"))))) (arm (PCon "PropPassed") () (EVar "row"))))))))
(DTypeSig false "withReplayPrinted" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "withReplayPrinted" ((PVar "out") (PCon "PropResult" (PVar "engine") (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EApp (EApp (EApp (EVar "printedUnder") (EVar "detail")) (EVar "out")) (ELit (LString "")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "propResultOf" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "PropResult")))))))))
(DFunDef false "propResultOf" (PWild PWild (PVar "cases") (PVar "seed") (PVar "_line") (PVar "name") (PCon "PropPassed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropPassedResult")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cases")))) (ELit (LString " tests passed")))) (EVar "seed")) (EVar "cases")))
(DFunDef false "propResultOf" ((PVar "planEnv") (PVar "plans") (PVar "cases") (PVar "seed") (PVar "line") (PVar "name") (PCon "PropFailed" (PVar "run") (PVar "shrunk") (PVar "fuelExhausted"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropFailedResult")) (EApp (EVar "Some") (EVar "PropLawFalse"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "lineDetailPrefix") (EVar "line")) (ELit (LString "failed after ")) (EApp (EVar "intToString") (EVar "run")) (EIf (EBinOp "==" (EVar "run") (ELit (LInt 1))) (ELit (LString " test; counterexample: ")) (ELit (LString " tests; counterexample: "))) (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "planEnv")) (EVar "plans")) (EVar "shrunk")) (EIf (EVar "fuelExhausted") (ELit (LString " (WARNING: shrink fuel exhausted, counterexample may not be minimal — see #1307)")) (ELit (LString "")))))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "lineDetailPrefix" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "lineDetailPrefix" ((PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "lineDetailPrefix" ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))))
(DTypeSig false "renderCounterexample" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "renderCounterexample" (PWild PWild (PList)) (ELit (LString "")))
(DFunDef false "renderCounterexample" ((PVar "env") (PCons (PVar "plan") (PVar "_plans")) (PList (PTuple (PVar "name") (PVar "value")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString ""))))
(DFunDef false "renderCounterexample" ((PVar "env") (PCons (PVar "plan") (PVar "plans")) (PCons (PTuple (PVar "name") (PVar "value")) (PVar "rest"))) (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString " = ")) (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")) (ELit (LString ", ")) (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "env")) (EVar "plans")) (EVar "rest")))))
(DFunDef false "renderCounterexample" (PWild PWild (PList (PTuple (PVar "name") PWild))) (EBinOp "++" (EVar "name") (ELit (LString " = <unplanned>"))))
(DFunDef false "renderCounterexample" ((PVar "env") (PList) (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = <unplanned>, "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "env")) (EListLit)) (EVar "rest")))) (ELit (LString ""))))
(DData Private "Shown" () ((variant "Atom" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String")))) ())
(DTypeSig false "shownText" (TyFun (TyCon "Shown") (TyCon "String")))
(DFunDef false "shownText" ((PCon "Atom" (PVar "text"))) (EVar "text"))
(DFunDef false "shownText" ((PCon "Applied" (PVar "text"))) (EVar "text"))
(DTypeSig false "shownArg" (TyFun (TyCon "Shown") (TyCon "String")))
(DFunDef false "shownArg" ((PCon "Atom" (PVar "text"))) (EVar "text"))
(DFunDef false "shownArg" ((PCon "Applied" (PVar "text"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "text")) (ELit (LString ")"))))
(DTypeSig false "renderPlanValue" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))))
(DFunDef false "renderPlanValue" ((PVar "env") (PVar "plan") (PVar "value")) (EApp (EVar "shownText") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))))
(DTypeSig false "renderShown" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))))
(DFunDef false "renderShown" (PWild (PCon "GInt") (PVar "value")) (EApp (EVar "shownNumber") (EVar "value")))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PCon "VBool" (PCon "True"))) (EApp (EVar "Atom") (ELit (LString "True"))))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PCon "VBool" (PCon "False"))) (EApp (EVar "Atom") (ELit (LString "False"))))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GFloat") (PVar "value")) (EApp (EVar "shownNumber") (EVar "value")))
(DFunDef false "renderShown" (PWild (PCon "GChar") (PCon "VChar" (PVar "c"))) (EApp (EVar "Atom") (EApp (EVar "debugCharLit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))))
(DFunDef false "renderShown" (PWild (PCon "GChar") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GString") (PCon "VString" (PVar "s"))) (EApp (EVar "Atom") (EApp (EVar "debugStringLit") (EVar "s"))))
(DFunDef false "renderShown" (PWild (PCon "GString") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GUnit") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GList" (PVar "plan")) (PCon "VList" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EApp (EApp (EVar "renderPlanValues") (EVar "env")) (EVar "plan")) (EVar "values"))) (ELit (LString "]")))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GArray" (PVar "plan")) (PCon "VArray" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "[|")) (EApp (EApp (EApp (EVar "renderPlanValues") (EVar "env")) (EVar "plan")) (EApp (EVar "arrayValues") (EVar "values")))) (ELit (LString "|]")))))
(DFunDef false "renderShown" (PWild (PCon "GOption" PWild) (PCon "VCon" (PLit (LString "None")) (PList))) (EApp (EVar "Atom") (ELit (LString "None"))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GOption" (PVar "plan")) (PCon "VCon" (PLit (LString "Some")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GResult" (PVar "err") PWild) (PCon "VCon" (PLit (LString "Err")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "err")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GResult" PWild (PVar "ok")) (PCon "VCon" (PLit (LString "Ok")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "ok")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GTuple" (PVar "plans")) (PCon "VTuple" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "renderPlanValuePairs") (EVar "env")) (EVar "plans")) (EVar "values"))) (ELit (LString ")")))))
(DFunDef false "renderShown" ((PVar "env") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "renderNominalValue") (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "value")))
(DFunDef false "renderShown" ((PVar "env") (PCon "GCustom" (PCon "CustomPlan" (PVar "key") (PVar "carrier") PWild)) (PVar "value")) (EMatch (EApp (EApp (EVar "displayCarrierPlans") (EVar "env")) (EApp (EVar "carrierArgs") (EVar "carrier"))) (arm (PCon "Some" (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "renderNominalValue") (EVar "env")) (EApp (EApp (EVar "GNominal") (EVar "key")) (EVar "args"))) (EVar "key")) (EVar "value"))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderShown" (PWild PWild PWild) (EApp (EVar "Atom") (ELit (LString "<value>"))))
(DTypeSig false "shownNumber" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))
(DFunDef false "shownNumber" ((PVar "value")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "ppValue") (EVar "value"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "text")) (EApp (EVar "Applied") (EVar "text")) (EApp (EVar "Atom") (EVar "text"))))))
(DTypeSig false "renderPlanValues" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String")))))
(DFunDef false "renderPlanValues" ((PVar "env") (PVar "plan") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PList (PVar "value"))) (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value"))) (clause ((PCons (PVar "value") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "rest")))) (ELit (LString "")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "arrayValues" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "arrayValues" ((PVar "values")) (EApp (EApp (EApp (EVar "arrayValuesGo") (EVar "values")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "values"))))
(DTypeSig false "arrayValuesGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "arrayValuesGo" ((PVar "values") (PVar "index0") (PVar "size")) (ELetGroup ((lgb "go" (clause ((PVar "index")) (EIf (EBinOp ">=" (EVar "index") (EVar "size")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "index")) (EVar "values")) (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "index0"))))
(DTypeSig false "renderPlanValuePairs" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String")))))
(DFunDef false "renderPlanValuePairs" (PWild (PList) (PList)) (ELit (LString "")))
(DFunDef false "renderPlanValuePairs" ((PVar "env") (PCons (PVar "plan") (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EBlock (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "plans")) (EApp (EVar "isEmptyL") (EVar "values"))) (EVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rendered"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValuePairs") (EVar "env")) (EVar "plans")) (EVar "values")))) (ELit (LString "")))))))
(DFunDef false "renderPlanValuePairs" (PWild PWild PWild) (ELit (LString "<value>")))
(DTypeSig false "renderNominalValue" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown"))))))
(DFunDef false "renderNominalValue" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "value")) (EMatch (EApp (EApp (EVar "planDef") (EVar "env")) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild (PVar "owner") PWild (PVar "visibility") (PVar "ctors"))) () (EIf (EApp (EApp (EApp (EVar "nominalVisible") (EVar "env")) (EVar "owner")) (EVar "visibility")) (EApp (EApp (EApp (EApp (EApp (EVar "renderVisibleNominal") (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "ctors")) (EVar "value")) (EApp (EVar "hiddenType") (EVar "key")))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key")))))
(DTypeSig false "nominalVisible" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PlanVisibility") (TyCon "Bool")))))
(DFunDef false "nominalVisible" (PWild PWild (PCon "PlanPublicCtors")) (EVar "True"))
(DFunDef false "nominalVisible" ((PCon "PlanEnv" (PVar "root") PWild PWild PWild PWild) (PVar "owner") (PCon "PlanLocal")) (EBinOp "==" (EVar "owner") (EVar "root")))
(DFunDef false "nominalVisible" ((PCon "PlanEnv" (PVar "root") PWild PWild PWild PWild) (PVar "owner") (PCon "PlanAbstract")) (EBinOp "==" (EVar "owner") (EVar "root")))
(DTypeSig false "hiddenType" (TyFun (TyCon "TypeKey") (TyCon "Shown")))
(DFunDef false "hiddenType" ((PCon "TypeKey" (PVar "name") PWild)) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EVar "name")) (ELit (LString ">")))))
(DTypeSig false "renderVisibleNominal" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))))))
(DFunDef false "renderVisibleNominal" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "ctors") (PCon "VCon" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EVar "env")) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PAs "fields" (PCons (PTuple (PCon "Some" PWild) PWild) PWild))) () (EApp (EApp (EApp (EApp (EVar "renderNamedCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EApp (EApp (EVar "zipNames") (EApp (EApp (EVar "filterMap") (EVar "fst")) (EVar "fields"))) (EVar "values")))) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EApp (EApp (EVar "renderPositionalCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EVar "values"))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key"))))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderVisibleNominal" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "ctors") (PCon "VRecord" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EVar "env")) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EApp (EApp (EVar "renderNamedCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EVar "values"))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key"))))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderVisibleNominal" (PWild PWild (PVar "key") PWild PWild) (EApp (EVar "hiddenType") (EVar "key")))
(DTypeSig false "runtimeCtor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor")))))
(DFunDef false "runtimeCtor" (PWild (PList)) (EVar "None"))
(DFunDef false "runtimeCtor" ((PVar "runtime") (PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "actual") PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "runtime") (EVar "actual")) (EApp (EVar "Some") (EVar "ctor")) (EIf (EVar "otherwise") (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderPositionalCtor" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "PlanCtor") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Shown"))))))
(DFunDef false "renderPositionalCtor" (PWild (PCon "PlanCtor" (PVar "source") PWild PWild) (PList) (PList)) (EApp (EVar "Atom") (EVar "source")))
(DFunDef false "renderPositionalCtor" ((PVar "env") (PCon "PlanCtor" (PVar "source") PWild PWild) (PVar "fields") (PVar "values")) (EMatch (EApp (EApp (EApp (EVar "renderArgs") (EVar "env")) (EVar "fields")) (EVar "values")) (arm (PCon "Some" (PVar "args")) () (EApp (EVar "Applied") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "source") (EVar "args"))))) (arm (PCon "None") () (EApp (EVar "Atom") (ELit (LString "<value>"))))))
(DTypeSig false "renderNamedCtor" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "PlanCtor") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Shown"))))))
(DFunDef false "renderNamedCtor" ((PVar "env") (PCon "PlanCtor" (PVar "source") PWild PWild) (PVar "fields") (PVar "values")) (EApp (EVar "Applied") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderNamedFields") (EVar "env")) (EVar "fields")) (EVar "values")))) (ELit (LString " }")))))
(DTypeSig false "renderArgs" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderArgs" (PWild (PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "renderArgs" ((PVar "env") (PCons (PTuple PWild (PVar "plan")) (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))) (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "renderArgs") (EVar "env")) (EVar "plans")) (EVar "values"))))
(DFunDef false "renderArgs" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "renderNamedFields" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "renderNamedFields" ((PVar "env") (PVar "xs0") (PVar "values")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PCons (PTuple (PCon "Some" (PVar "name")) (PVar "plan")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "values")) (arm (PCon "Some" (PVar "value")) () (EBlock (DoLet false false (PVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rendered"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "rest")))) (ELit (LString ""))))))) (arm (PCon "None") () (EBinOp "++" (EVar "name") (ELit (LString " = <value>")))))) (clause ((PCons (PTuple (PCon "None") PWild) PWild)) (ELit (LString "<value>"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "carrierArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "carrierArgs" ((PVar "carrier")) (EApp (EApp (EVar "carrierArgsGo") (EListLit)) (EVar "carrier")))
(DTypeSig false "carrierArgsGo" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "carrierArgsGo" ((PVar "acc") (PCon "TyApp" (PVar "head") (PVar "arg"))) (EApp (EApp (EVar "carrierArgsGo") (EBinOp "::" (EVar "arg") (EVar "acc"))) (EVar "head")))
(DFunDef false "carrierArgsGo" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "displayCarrierPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "displayCarrierPlans" (PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "displayCarrierPlans" ((PVar "env") (PCons (PVar "ty") (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "env")) (ELit (LString ""))) (ELit (LString "display"))) (EVar "ty")) (EApp (EApp (EVar "displayCarrierPlans") (EVar "env")) (EVar "rest"))) (arm (PTuple (PCon "Ok" (PVar "plan")) (PCon "Some" (PVar "plans"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "plan") (EVar "plans")))) (arm PWild () (EVar "None"))))
(DTypeSig true "hasProps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "hasProps" ((PVar "decls")) (EApp (EApp (EVar "anyDecl") (EVar "isProp")) (EVar "decls")))
(DTypeSig false "anyDecl" (TyFun (TyFun (TyCon "Decl") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "anyDecl" (PWild (PList)) (EVar "False"))
(DFunDef false "anyDecl" ((PVar "p") (PCons (PVar "d") (PVar "rest"))) (EBinOp "||" (EApp (EVar "p") (EVar "d")) (EApp (EApp (EVar "anyDecl") (EVar "p")) (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" false) (mem "PropParam" true) (mem "Ty" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "Value" true) (mem "EvalEnv" true) (mem "EnvFrame" true) (mem "apply" false) (mem "eval" false) (mem "extendEnv" false) (mem "envFrameCells" false) (mem "force" false) (mem "lookupEnv" false) (mem "lookupRuntimeBinding" false) (mem "ppValue" false) (mem "readOutput" false) (mem "recordCreateValue" false) (mem "resetOutput" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "printedUnder" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "isEmptyL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "deleteEach" false) (mem "prepend" false) (mem "prependBefore" false) (mem "PlanEnv" true) (mem "PlanError" false) (mem "PlanModule" true) (mem "TypeKey" true) (mem "GenPlan" true) (mem "CustomPlan" true) (mem "PlanDef" true) (mem "PlanCtor" true) (mem "PlanVisibility" true) (mem "planFor" false) (mem "planErrorText" false) (mem "planDef" false) (mem "instantiateCtor" false) (mem "buildPlanEnv" false) (mem "buildPlanEnvModules" false) (mem "listLengthBound" false) (mem "ctorWeights" false) (mem "optionWeights" false) (mem "resultWeights" false) (mem "intMin" false) (mem "intMax" false) (mem "structuralRngSeed" false) (mem "structuralRngAdvance" false) (mem "structuralRngMix" false) (mem "structuralRngRange" false) (mem "structuralRngChoose" false) (mem "customPlansReachable" false) (mem "ShrinkAction" true) (mem "shrinkActions" false) (mem "IntShrinkStep" true) (mem "intShrinkSteps" false))))
(DTypeSig false "substringMatch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "substringMatch" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig false "propRngStateRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "propRngStateRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig false "propSeedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "propSeedRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig false "customRngStateRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "customRngStateRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))
(DTypeSig false "customRngReadyRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "customRngReadyRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig false "customSeedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "customSeedRef" () (EApp (EVar "Ref") (ELit (LInt 123456789))))
(DTypeSig true "seedPropRng" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "seedPropRng" ((PVar "n")) (EBlock (DoLet false false (PVar "normalized") (EApp (EVar "structuralRngSeed") (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propRngStateRef")) (EVar "normalized"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propSeedRef")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customSeedRef")) (EVar "normalized"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "False")))))
(DTypeSig false "beginCustomPropStream" (TyFun (TyCon "Int") (TyCon "Unit")))
(DFunDef false "beginCustomPropStream" ((PVar "seed")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customSeedRef")) (EVar "seed"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "False")))))
(DTypeSig true "propSeedValue" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "propSeedValue" (PWild) (EUnOp "!" (EVar "propSeedRef")))
(DTypeSig false "rngNextLocal" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "rngNextLocal" (PWild) (EBlock (DoLet false false (PVar "s") (EApp (EVar "structuralRngAdvance") (EUnOp "!" (EVar "propRngStateRef")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "propRngStateRef")) (EVar "s"))) (DoExpr (EApp (EVar "structuralRngMix") (EVar "s")))))
(DTypeSig false "randIntRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "randIntRange" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "structuralRngRange") (EApp (EVar "rngNextLocal") (ELit LUnit))) (EVar "lo")) (EVar "hi")))
(DTypeSig false "randBoolL" (TyFun (TyCon "Unit") (TyCon "Bool")))
(DFunDef false "randBoolL" (PWild) (EBinOp "==" (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 2))) (ELit (LInt 1))))
(DData Public "PropHelper" () ((variant "PropHelper" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DData Abstract "GenEnv" () ((variant "GenEnv" (ConPos (TyCon "PlanEnv") (TyApp (TyCon "OrdMap") (TyCon "PropHelper"))))) ())
(DTypeSig true "buildGenEnv" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "GenEnv"))))
(DFunDef false "buildGenEnv" (PWild (PVar "allDecls")) (EApp (EApp (EVar "GenEnv") (EApp (EVar "buildPlanEnv") (EVar "allDecls"))) (EVar "omEmpty")))
(DTypeSig false "buildGenEnvWithPlan" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "PlanEnv") (TyCon "GenEnv"))))
(DFunDef false "buildGenEnvWithPlan" (PWild (PVar "planEnv")) (EApp (EApp (EVar "GenEnv") (EVar "planEnv")) (EVar "omEmpty")))
(DTypeSig true "buildGenEnvWithHelpers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyCon "GenEnv")))))
(DFunDef false "buildGenEnvWithHelpers" (PWild (PVar "planEnv") (PVar "helpers")) (EApp (EApp (EVar "GenEnv") (EVar "planEnv")) (EApp (EApp (EVar "helperMap") (EVar "helpers")) (EVar "omEmpty"))))
(DTypeSig false "helperMap" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "PropHelper")) (TyApp (TyCon "OrdMap") (TyCon "PropHelper")))))
(DFunDef false "helperMap" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "helperMap" ((PCons (PAs "helper" (PCon "PropHelper" (PVar "word") PWild PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "helperMap") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "helper")) (EVar "acc"))))
(DTypeSig false "genFloat" (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "genFloat" (PWild) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 2000001)))) (DoExpr (EApp (EVar "VFloat") (EBinOp "-" (EBinOp "*" (EApp (EVar "intToFloat") (EVar "r")) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 1000000.0)))) (ELit (LFloat 1.0)))))))
(DTypeSig false "genCharStr" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "genCharStr" (PWild) (EMatch (EApp (EVar "charFromCode") (EBinOp "+" (ELit (LInt 32)) (EApp (EApp (EVar "structuralRngChoose") (EApp (EVar "rngNextLocal") (ELit LUnit))) (ELit (LInt 95))))) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "charToStr") (EVar "c"))) (arm (PCon "None") () (ELit (LString " ")))))
(DTypeSig false "genString" (TyFun (TyCon "Unit") (TyCon "String")))
(DFunDef false "genString" (PWild) (EApp (EVar "stringConcat") (EApp (EVar "genStringGo") (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (ELit (LInt 10))))))
(DTypeSig false "genStringGo" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "genStringGo" ((PLit (LInt 0))) (EListLit))
(DFunDef false "genStringGo" ((PVar "n")) (EBinOp "::" (EApp (EVar "genCharStr") (ELit LUnit)) (EApp (EVar "genStringGo") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))
(DTypeSig false "shrinkInt" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "shrinkInt" ((PLit (LInt 0))) (EListLit))
(DFunDef false "shrinkInt" ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "step")) (EApp (EVar "VInt") (EApp (EApp (EVar "intShrinkCandidate") (EVar "n")) (EVar "step"))))) (EVar "intShrinkSteps")))
(DTypeSig false "intShrinkCandidate" (TyFun (TyCon "Int") (TyFun (TyCon "IntShrinkStep") (TyCon "Int"))))
(DFunDef false "intShrinkCandidate" (PWild (PCon "IntToZero")) (ELit (LInt 0)))
(DFunDef false "intShrinkCandidate" ((PVar "n") (PCon "IntHalf")) (EBinOp "/" (EVar "n") (ELit (LInt 2))))
(DFunDef false "intShrinkCandidate" ((PVar "n") (PCon "IntTowardZero")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 1)))))
(DTypeSig false "checkProp" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "checkProp" ((PVar "rootEnv") (PVar "body") (PVar "inputs")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "extendEnv") (EVar "rootEnv")) (EVar "inputs"))) (DoExpr (EMatch (EApp (EVar "force") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body"))) (arm (PCon "VBool" (PVar "b")) () (EVar "b")) (arm PWild () (EVar "False"))))))
(DData Public "PropOutcome" ("v") ((variant "PropPassed" (ConPos)) (variant "PropFailed" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "v"))) (TyCon "Bool")))) ())
(DTypeSig false "lineOfPropName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "lineOfPropName" ((PVar "name") (PVar "propLines")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "propLines"))))
(DTypeSig false "propLocPrefix" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "propLocPrefix" (PWild (PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "propLocPrefix" ((PVar "target") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))))
(DTypeSig false "runProp" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Decl") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyEffect ("IO") (Some "e") (TyCon "Bool"))))))))))
(DFunDef false "runProp" ((PVar "facts") (PVar "genEnv") (PVar "evalEnv") (PCon "DProp" PWild (PVar "name") (PVar "params") (PVar "body")) (PVar "maxTests") (PVar "target") (PVar "propLines")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "lineOfPropName") (EVar "name")) (EVar "propLines"))) (DoExpr (EApp (EVar "putStr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "propLocPrefix") (EVar "target")) (EVar "line")))) (ELit (LString "Testing "))) (EApp (EVar "$core.display") (EApp (EVar "escStrLocal") (EVar "name")))) (ELit (LString " ... "))))) (DoLet false false (PVar "seedAtStart") (EUnOp "!" (EVar "propRngStateRef"))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "ERROR: ")) (EApp (EVar "planErrorText") (EVar "e"))))) (DoExpr (EVar "False")))) (arm (PCon "Ok" (PVar "plans")) () (EMatch (EApp (EApp (EApp (EVar "helperFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "plans")) (arm (PCon "Some" (PVar "detail")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (ELit (LString "ERROR: ")) (EVar "detail")))) (DoExpr (EVar "False")))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "beginCustomPropStream") (EVar "seedAtStart"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (ELit (LInt 1))) (arm (PCon "PropPassed") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "OK (")) (EApp (EVar "intToString") (EVar "maxTests"))) (ELit (LString " tests)"))))) (DoExpr (EVar "True")))) (arm (PCon "PropFailed" (PVar "run") (PVar "shrunk") (PVar "fuelExhausted")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FAILED after ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "run")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "run") (ELit (LInt 1))) (ELit (LString " test")) (ELit (LString " tests"))))) (ELit (LString ""))))) (DoLet false false PWild (EIf (EVar "fuelExhausted") (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "  WARNING: shrink fuel exhausted after ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "shrinkFuel")))) (ELit (LString " steps; the counterexample below may not be minimal, and a shrink arm is probably cycling (see #1307).")))) (ELit LUnit))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  Seed: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seedAtStart")))) (ELit (LString " (rerun with: medaka test --seed "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "seedAtStart")))) (ELit (LString " --filter "))) (EApp (EVar "$core.display") (EApp (EVar "escStrLocal") (EVar "name")))) (ELit (LString " <file>)"))))) (DoExpr (EApp (EVar "putStrLn") (ELit (LString "  Counterexample:")))) (DoExpr (EApp (EVar "printCounterexample") (EVar "shrunk"))) (DoExpr (EVar "False"))))))))))))))
(DFunDef false "runProp" ((PVar "_facts") (PVar "_genEnv") (PVar "_evalEnv") (PVar "_decl") (PVar "_maxTests") (PVar "_target") (PVar "_propLines")) (EVar "True"))
(DTypeSig false "findFailure" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "findFailure" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "maxTests") (PVar "run")) (EIf (EBinOp ">" (EVar "run") (EVar "maxTests")) (EVar "PropPassed") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EVar "genInputs") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailureStep") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (EVar "run")) (EVar "inputs")) (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "inputs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findFailurePlanned" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "findFailurePlanned" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "plans") (PVar "body") (PVar "maxTests") (PVar "run0")) (ELetGroup ((lgb "go" (clause ((PVar "run")) (EIf (EBinOp ">" (EVar "run") (EVar "maxTests")) (EVar "PropPassed") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "inputs") (EApp (EApp (EApp (EApp (EVar "genInputsPlanned") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "plans"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "inputs")) (EApp (EVar "go") (EBinOp "+" (EVar "run") (ELit (LInt 1)))) (EBlock (DoLet false false (PTuple (PVar "shrunk") (PVar "fuelExhausted")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoop") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EVar "PropFailed") (EVar "run")) (EVar "shrunk")) (EVar "fuelExhausted"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "run0"))))
(DTypeSig false "findFailureStep" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Bool") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e")))))))))))))
(DFunDef false "findFailureStep" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "maxTests") (PVar "run") PWild (PCon "True")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "maxTests")) (EBinOp "+" (EVar "run") (ELit (LInt 1)))))
(DFunDef false "findFailureStep" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") PWild (PVar "run") (PVar "inputs") (PCon "False")) (EBlock (DoLet false false (PTuple (PVar "shrunk") (PVar "fuelExhausted")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoop") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "inputs"))) (DoExpr (EApp (EApp (EApp (EVar "PropFailed") (EVar "run")) (EVar "shrunk")) (EVar "fuelExhausted")))))
(DTypeSig false "genInputs" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "genInputs" ((PVar "genEnv") (PVar "evalEnv") (PVar "params")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "PropParam" (PVar "x") PWild PWild (PVar "ty")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EVar "genParam") (EVar "genEnv")) (EVar "evalEnv")) (EVar "ty"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "params"))))
(DTypeSig false "genInputsPlanned" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genInputsPlanned" ((PVar "genEnv") (PVar "evalEnv") (PVar "params0") (PVar "plans0")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EListLit)) (clause ((PCons (PCon "PropParam" (PVar "x") PWild PWild PWild) (PVar "rest")) (PCons (PVar "plan") (PVar "plans"))) (EBinOp "::" (ETuple (EVar "x") (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "genEnv")) (EVar "evalEnv")) (ELit (LInt 0))) (EVar "plan"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "plans")))) (clause (PWild PWild) (EApp (EVar "panic") (ELit (LString "property runner: prepared parameter plan mismatch")))))) (EApp (EApp (EVar "go") (EVar "params0")) (EVar "plans0"))))
(DTypeSig false "genParam" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Ty") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "genParam" ((PAs "ge" (PCon "GenEnv" (PVar "planEnv") PWild)) (PVar "evalEnv") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "planEnv")) (ELit (LString ""))) (ELit (LString "property parameter"))) (EVar "ty")) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "evalEnv")) (ELit (LInt 0))) (EVar "plan"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "genFromPlan" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GInt")) (EApp (EVar "VInt") (EApp (EApp (EVar "randIntRange") (EVar "intMin")) (EVar "intMax"))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GBool")) (EApp (EVar "VBool") (EApp (EVar "randBoolL") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GFloat")) (EApp (EVar "genFloat") (ELit LUnit)))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GChar")) (EApp (EVar "VChar") (EApp (EVar "genCharStr") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GString")) (EApp (EVar "VString") (EApp (EVar "genString") (ELit LUnit))))
(DFunDef false "genFromPlan" (PWild PWild PWild (PCon "GUnit")) (EVar "VUnit"))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GList" (PVar "plan"))) (EApp (EVar "VList") (EApp (EApp (EApp (EApp (EApp (EVar "genPlanList") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "listLengthBound") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan"))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GArray" (PVar "plan"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EApp (EApp (EVar "genPlanList") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "listLengthBound") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan")))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GOption" (PVar "plan"))) (EApp (EApp (EApp (EApp (EApp (EVar "chooseOption") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EApp (EApp (EVar "optionWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "plan"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GResult" (PVar "err") (PVar "ok"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "chooseResult") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "err")) (EVar "ok")) (EApp (EApp (EApp (EApp (EVar "resultWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "depth")) (EVar "err")) (EVar "ok"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PCon "GTuple" (PVar "plans"))) (EApp (EVar "VTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth"))) (EVar "plans"))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") (PVar "depth") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild))) (EMatch (EApp (EApp (EVar "planDef") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild PWild PWild PWild (PVar "ctors"))) () (EApp (EApp (EApp (EApp (EApp (EVar "genPlannedCtor") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "nominal")) (EApp (EApp (EVar "choosePlanCtor") (EVar "ctors")) (EApp (EApp (EApp (EVar "ctorWeights") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "depth"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DFunDef false "genFromPlan" ((PVar "ge") (PVar "env") PWild (PAs "custom" (PCon "GCustom" PWild))) (EApp (EApp (EApp (EVar "drawCustomArbitrary") (EVar "ge")) (EVar "env")) (EVar "custom")))
(DTypeSig false "genEnvPlan" (TyFun (TyCon "GenEnv") (TyCon "PlanEnv")))
(DFunDef false "genEnvPlan" ((PCon "GenEnv" (PVar "planEnv") PWild)) (EVar "planEnv"))
(DTypeSig false "drawCustomArbitrary" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "drawCustomArbitrary" ((PVar "ge") (PVar "env") (PVar "custom")) (EBlock (DoLet false false (PVar "programState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EVar "ensureCustomRandomState") (EVar "env"))) (DoLet false false (PTuple (PVar "hi") (PVar "lo")) (EUnOp "!" (EVar "customRngStateRef"))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))) (DoLet false false (PVar "value") (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild (PVar "genName") PWild)) () (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "genName")))) (EVar "VUnit")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper")))))) (DoLet false false (PVar "customState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngStateRef")) (EApp (EVar "u64Pair") (EVar "customState")))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EVar "programState"))) (DoExpr (EVar "value"))))
(DTypeSig false "customHelper" (TyFun (TyCon "GenEnv") (TyFun (TyCon "GenPlan") (TyApp (TyCon "Option") (TyCon "PropHelper")))))
(DFunDef false "customHelper" ((PCon "GenEnv" PWild (PVar "helpers")) (PCon "GCustom" (PCon "CustomPlan" PWild PWild (PVar "word")))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "helpers")))
(DFunDef false "customHelper" (PWild PWild) (EVar "None"))
(DTypeSig false "helperFailure" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helperFailure" ((PVar "ge") (PVar "env") (PVar "plans")) (EApp (EApp (EApp (EVar "helperFailureCustoms") (EVar "ge")) (EApp (EVar "envBindingNames") (EVar "env"))) (EApp (EApp (EVar "customPlansReachable") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "plans"))))
(DTypeSig false "helperFailureCustoms" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CustomPlan")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "helperFailureCustoms" ((PVar "ge") (PVar "names") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "custom") (PVar "rest"))) (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EApp (EVar "GCustom") (EVar "custom"))) (arm (PCon "Some" (PCon "PropHelper" PWild (PVar "genName") (PVar "shrinkName"))) () (EMatch (ETuple (EApp (EApp (EVar "omHasKey") (EVar "genName")) (EVar "names")) (EApp (EApp (EVar "omHasKey") (EVar "shrinkName")) (EVar "names"))) (arm (PTuple (PCon "True") (PCon "True")) () (EApp (EVar "go") (EVar "rest"))) (arm PWild () (EApp (EVar "Some") (ELit (LString "selected typed custom helper binding is unavailable")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LString "selected typed custom helper is unavailable")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "envBindingNames" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "envBindingNames" ((PVar "env")) (EApp (EApp (EVar "bindingNamesFrames") (EApp (EVar "envFrameCells") (EVar "env"))) (EVar "omEmpty")))
(DTypeSig false "bindingNamesFrames" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e")))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindingNamesFrames" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "bindingNamesFrames" ((PCons (PVar "frame") (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "bindingNamesFrames") (EVar "rest")) (EApp (EApp (EVar "bindingNamesFrame") (EVar "frame")) (EVar "names"))))
(DTypeSig false "bindingNamesFrame" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "bindingNamesFrame" ((PList) (PVar "names")) (EVar "names"))
(DFunDef false "bindingNamesFrame" ((PCons (PTuple (PVar "name") PWild) (PVar "rest")) (PVar "names")) (EApp (EApp (EVar "bindingNamesFrame") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "names"))))
(DTypeSig false "ensureCustomRandomState" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "ensureCustomRandomState" ((PVar "env")) (EIf (EUnOp "!" (EVar "customRngReadyRef")) (ELit LUnit) (EBlock (DoLet false false (PVar "programState") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "callRandomSetSeed") (EVar "env")) (EUnOp "!" (EVar "customSeedRef")))) (DoLet false false (PVar "seeded") (EApp (EVar "readRandomState") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngStateRef")) (EApp (EVar "u64Pair") (EVar "seeded")))) (DoExpr (EApp (EApp (EVar "restoreRandomStateValue") (EVar "env")) (EVar "programState"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "customRngReadyRef")) (EVar "True"))))))
(DTypeSig false "readRandomState" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "readRandomState" ((PVar "env")) (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "randomState"))))) (EVar "VUnit"))))
(DTypeSig false "restoreRandomStateValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "restoreRandomStateValue" ((PVar "env") (PVar "state")) (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "restoreRandomState"))))) (EVar "state"))) (arm (PCon "VUnit") () (ELit LUnit)) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: restoreRandomState returned a non-Unit value"))))))
(DTypeSig false "callRandomSetSeed" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "callRandomSetSeed" ((PVar "env") (PVar "seed")) (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupRuntimeBinding") (EVar "env")) (ELit (LString "setSeed"))))) (EApp (EVar "VInt") (EVar "seed")))) (arm (PCon "VUnit") () (ELit LUnit)) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: setSeed returned a non-Unit value"))))))
(DTypeSig false "u64Pair" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "u64Pair" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (ETuple (EVar "hi") (EVar "lo")))
(DFunDef false "u64Pair" (PWild) (EApp (EVar "panic") (ELit (LString "property runner: randomState returned a non-U64 value"))))
(DTypeSig false "genPlanList" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genPlanList" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "plan") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EListLit)) (clause ((PVar "n")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan")) (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig false "chooseOption" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "chooseOption" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "plan") (PVar "weights")) (EIf (EApp (EVar "chooseWeight") (EVar "weights")) (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan"))))))
(DTypeSig false "chooseResult" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "chooseResult" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "err") (PVar "ok") (PVar "weights")) (EIf (EApp (EVar "chooseWeight") (EVar "weights")) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "err")))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "ok"))))))
(DTypeSig false "chooseWeight" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "chooseWeight" ((PCons (PVar "first") (PCons (PVar "second") PWild))) (EBlock (DoLet false false (PVar "total") (EBinOp "+" (EVar "first") (EVar "second"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "property runner: planner produced no finite branch"))) (EBinOp "<" (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))) (EVar "first"))))))
(DFunDef false "chooseWeight" (PWild) (EApp (EVar "panic") (ELit (LString "property runner: planner returned malformed branch weights"))))
(DTypeSig false "choosePlanCtor" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "PlanCtor"))))
(DFunDef false "choosePlanCtor" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "property runner: nominal type has no constructors"))))
(DFunDef false "choosePlanCtor" ((PVar "ctors") (PVar "weights")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "sumWeights") (EVar "weights"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "property runner: planner produced no finite constructor"))) (EApp (EApp (EApp (EVar "choosePlanCtorAt") (EVar "ctors")) (EVar "weights")) (EApp (EApp (EVar "randIntRange") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))))))))
(DTypeSig false "choosePlanCtorAt" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "PlanCtor")))))
(DFunDef false "choosePlanCtorAt" ((PCons (PVar "ctor") PWild) (PList) PWild) (EVar "ctor"))
(DFunDef false "choosePlanCtorAt" ((PCons (PVar "ctor") PWild) (PCons (PVar "weight") PWild) (PVar "n")) (EIf (EBinOp "<" (EVar "n") (EVar "weight")) (EVar "ctor") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "choosePlanCtorAt" ((PCons PWild (PVar "ctors")) (PCons (PVar "weight") (PVar "weights")) (PVar "n")) (EApp (EApp (EApp (EVar "choosePlanCtorAt") (EVar "ctors")) (EVar "weights")) (EBinOp "-" (EVar "n") (EVar "weight"))))
(DFunDef false "choosePlanCtorAt" ((PList) PWild PWild) (EApp (EVar "panic") (ELit (LString "property runner: constructor weights were empty"))))
(DTypeSig false "sumWeights" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "sumWeights" ((PList)) (ELit (LInt 0)))
(DFunDef false "sumWeights" ((PCons (PVar "n") (PVar "rest"))) (EBinOp "+" (EVar "n") (EApp (EVar "sumWeights") (EVar "rest"))))
(DTypeSig false "nthList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyVar "a"))))
(DFunDef false "nthList" ((PCons (PVar "x") PWild) (PLit (LInt 0))) (EVar "x"))
(DFunDef false "nthList" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "nthList") (EVar "rest")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))
(DFunDef false "nthList" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "property runner: index out of range"))))
(DTypeSig false "genPlannedCtor" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyCon "GenPlan") (TyFun (TyCon "PlanCtor") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "genPlannedCtor" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "nominal") (PAs "ctor" (PCon "PlanCtor" PWild (PVar "runtime") PWild))) (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EVar "plannedCtorValue") (EVar "runtime")) (EApp (EApp (EApp (EApp (EVar "genPlannedFields") (EVar "ge")) (EVar "env")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "fields")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "genPlannedFields" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "genPlannedFields" ((PVar "ge") (PVar "env") (PVar "depth") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "name") (PVar "plan")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EApp (EApp (EApp (EApp (EVar "genFromPlan") (EVar "ge")) (EVar "env")) (EVar "depth")) (EVar "plan"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "plannedCtorValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PList)) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EListLit)))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PCons (PTuple (PCon "Some" (PVar "name")) (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "recordCreateValue") (EVar "runtime")) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EVar "namedPlanFields") (EVar "rest")))))
(DFunDef false "plannedCtorValue" ((PVar "runtime") (PCons (PTuple (PCon "None") (PVar "value")) (PVar "rest"))) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EBinOp "::" (EVar "value") (EApp (EVar "positionalPlanFields") (EVar "rest")))))
(DTypeSig false "namedPlanFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "namedPlanFields" ((PList)) (EListLit))
(DFunDef false "namedPlanFields" ((PCons (PTuple (PCon "Some" (PVar "name")) (PVar "value")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EVar "namedPlanFields") (EVar "rest"))))
(DFunDef false "namedPlanFields" ((PCons (PTuple (PCon "None") PWild) PWild)) (EApp (EVar "panic") (ELit (LString "property runner: mixed positional and named constructor fields"))))
(DTypeSig false "positionalPlanFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "positionalPlanFields" ((PList)) (EListLit))
(DFunDef false "positionalPlanFields" ((PCons (PTuple (PCon "None") (PVar "value")) (PVar "rest"))) (EBinOp "::" (EVar "value") (EApp (EVar "positionalPlanFields") (EVar "rest"))))
(DFunDef false "positionalPlanFields" ((PCons (PTuple (PCon "Some" PWild) PWild) PWild)) (EApp (EVar "panic") (ELit (LString "property runner: mixed positional and named constructor fields"))))
(DTypeSig false "shrinkForParam" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "shrinkForParam" ((PVar "ge") (PVar "env") (PVar "ty") (PVar "value")) (EMatch (EApp (EApp (EApp (EApp (EVar "planFor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (ELit (LString ""))) (ELit (LString "property parameter"))) (EVar "ty")) (arm (PCon "Ok" (PAs "custom" (PCon "GCustom" PWild))) () (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild PWild (PVar "shrinkName"))) () (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "shrinkName")))) (EVar "value"))) (arm (PCon "VList" (PVar "smaller")) () (EVar "smaller")) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: typed custom shrink returned a non-List value")))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper")))))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "panic") (EApp (EVar "planErrorText") (EVar "e"))))))
(DTypeSig false "shrinkCustom" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "shrinkCustom" ((PVar "ge") (PVar "env") (PVar "custom") (PVar "value")) (EMatch (EApp (EApp (EVar "customHelper") (EVar "ge")) (EVar "custom")) (arm (PCon "Some" (PCon "PropHelper" PWild PWild (PVar "shrinkName"))) () (EMatch (EApp (EVar "force") (EApp (EApp (EVar "apply") (EApp (EVar "force") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "shrinkName")))) (EVar "value"))) (arm (PCon "VList" (PVar "smaller")) () (EVar "smaller")) (arm PWild () (EApp (EVar "panic") (ELit (LString "property runner: typed custom shrink returned a non-List value")))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "property runner: missing selected typed custom helper"))))))
(DTypeSig false "structuralShrink" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GInt") (PCon "VInt" (PVar "n"))) (EApp (EVar "shrinkInt") (EVar "n")))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GBool") (PCon "VBool" (PCon "True"))) (EListLit (EApp (EVar "VBool") (EVar "False"))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GBool") PWild) (EListLit))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GFloat") (PCon "VFloat" (PVar "x"))) (EIf (EBinOp "==" (EVar "x") (ELit (LFloat 0.0))) (EListLit) (EListLit (EApp (EVar "VFloat") (ELit (LFloat 0.0))) (EApp (EVar "VFloat") (EBinOp "/" (EVar "x") (ELit (LFloat 2.0)))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GString") (PCon "VString" (PVar "s"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EListLit) (EListLit (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (EVar "s"))))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GChar") (PCon "VChar" PWild)) (EListLit))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GUnit") PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GList" (PVar "plan")) (PCon "VList" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkListByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values")) (EApp (EVar "shrinkActions") (EApp (EVar "GList") (EVar "plan")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GArray" (PVar "plan")) (PCon "VArray" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkArrayByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EApp (EMethodRef "toList") (EVar "values"))) (EApp (EVar "shrinkActions") (EApp (EVar "GArray") (EVar "plan")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GOption" (PVar "plan")) (PCon "VCon" (PLit (LString "Some")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkOptionByActions") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value")) (EApp (EVar "shrinkActions") (EApp (EVar "GOption") (EVar "plan")))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GOption" PWild) PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "result" (PCon "GResult" (PVar "err") PWild)) (PCon "VCon" (PLit (LString "Err")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkResultByActions") (EVar "ge")) (EVar "env")) (EVar "err")) (ELit (LString "Err"))) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "result"))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "result" (PCon "GResult" PWild (PVar "ok"))) (PCon "VCon" (PLit (LString "Ok")) (PList (PVar "value")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkResultByActions") (EVar "ge")) (EVar "env")) (EVar "ok")) (ELit (LString "Ok"))) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "result"))))
(DFunDef false "structuralShrink" (PWild PWild (PCon "GResult" PWild PWild) PWild) (EListLit))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PCon "GTuple" (PVar "plans")) (PCon "VTuple" (PVar "values"))) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkTupleByActions") (EVar "ge")) (EVar "env")) (EVar "plans")) (EVar "values")) (EApp (EVar "shrinkActions") (EApp (EVar "GTuple") (EVar "plans")))))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominal") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "value")))
(DFunDef false "structuralShrink" ((PVar "ge") (PVar "env") (PAs "custom" (PCon "GCustom" PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "shrinkCustom") (EVar "ge")) (EVar "env")) (EVar "custom")) (EVar "value")))
(DFunDef false "structuralShrink" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "shrinkListByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkListByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DeleteElements") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "VList")) (EApp (EVar "deleteEach") (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "VList")) (EApp (EApp (EApp (EApp (EVar "shrinkElements") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkArrayByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkArrayByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DeleteElements") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EVar "deleteEach") (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "xs"))))) (EApp (EApp (EApp (EApp (EVar "shrinkElements") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkOptionByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkOptionByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ReplaceEarlierNullary") (PVar "actions"))) (EBinOp "::" (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "v"))))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkResultByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "shrinkResultByActions" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "tag") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EVar "VCon") (EVar "tag")) (EListLit (EVar "v"))))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkTupleByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkTupleByActions" ((PVar "ge") (PVar "env") (PVar "plans") (PVar "values") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "VTuple")) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EVar "plans")) (EVar "values"))) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "shrinkElements" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkElements" ((PVar "ge") (PVar "env") (PVar "plan") (PVar "values0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "value") (PVar "values"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EMethodRef "map") (EApp (EVar "prependBefore") (EVar "values"))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value")))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EMethodRef "map") (EApp (EVar "prepend") (EVar "value"))) (EApp (EVar "go") (EVar "values"))))))))) (EApp (EVar "go") (EVar "values0"))))
(DTypeSig false "shrinkPlanValues" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkPlanValues" ((PVar "ge") (PVar "env") (PVar "plans0") (PVar "values0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "plan") (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "prependBefore") (EVar "values"))) (EApp (EApp (EApp (EApp (EVar "structuralShrink") (EVar "ge")) (EVar "env")) (EVar "plan")) (EVar "value"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "prepend") (EVar "value"))) (EApp (EApp (EVar "go") (EVar "plans")) (EVar "values"))))))) (EApp (EApp (EVar "go") (EVar "plans0")) (EVar "values0"))))
(DTypeSig false "shrinkNominal" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkNominal" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "key") (PVar "value")) (EMatch (EApp (EApp (EVar "planDef") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild PWild PWild PWild (PVar "ctors"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominalByActions") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "ctors")) (EVar "value")) (EApp (EVar "shrinkActions") (EVar "nominal")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "shrinkNominalByActions" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "ShrinkAction")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "shrinkNominalByActions" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PVar "value") (PVar "actions0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "ReplaceEarlierNullary") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EVar "earlierNullaryCtorValue") (EVar "ctors")) (EVar "value")) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons (PCon "ShrinkChildren") (PVar "actions"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "shrinkNominalFields") (EVar "ge")) (EVar "env")) (EVar "nominal")) (EVar "ctors")) (EVar "value")) (EApp (EVar "go") (EVar "actions")))) (clause ((PCons PWild (PVar "actions"))) (EApp (EVar "go") (EVar "actions"))))) (EApp (EVar "go") (EVar "actions0"))))
(DTypeSig false "earlierNullaryCtorValue" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "earlierNullaryCtorValue" ((PVar "ctors") (PVar "value")) (EMatch (EApp (EVar "nominalRuntime") (EVar "value")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "runtime")) () (EMatch (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "ctors")) (EVar "runtime")) (EVar "None")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PCon "PlanCtor" PWild (PVar "earlierRuntime") (PList))) () (EListLit (EApp (EApp (EVar "VCon") (EVar "earlierRuntime")) (EListLit)))) (arm (PCon "Some" PWild) () (EListLit))))))
(DTypeSig false "nominalRuntime" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nominalRuntime" ((PCon "VCon" (PVar "runtime") PWild)) (EApp (EVar "Some") (EVar "runtime")))
(DFunDef false "nominalRuntime" ((PCon "VRecord" (PVar "runtime") PWild)) (EApp (EVar "Some") (EVar "runtime")))
(DFunDef false "nominalRuntime" (PWild) (EVar "None"))
(DTypeSig false "earlierNullaryCtor" (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor"))))))
(DFunDef false "earlierNullaryCtor" ((PList) PWild (PVar "earlier")) (EVar "earlier"))
(DFunDef false "earlierNullaryCtor" ((PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "runtime") (PList))) (PVar "rest")) (PVar "current") (PCon "None")) (EIf (EBinOp "==" (EVar "runtime") (EVar "current")) (EVar "None") (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "rest")) (EVar "current")) (EApp (EVar "Some") (EVar "ctor")))))
(DFunDef false "earlierNullaryCtor" ((PCons (PCon "PlanCtor" PWild (PVar "runtime") PWild) (PVar "rest")) (PVar "current") (PVar "earlier")) (EIf (EBinOp "==" (EVar "runtime") (EVar "current")) (EVar "earlier") (EApp (EApp (EApp (EVar "earlierNullaryCtor") (EVar "rest")) (EVar "current")) (EVar "earlier"))))
(DTypeSig false "shrinkNominalFields" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "shrinkNominalFields" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PCon "VCon" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "vs")) (EApp (EApp (EVar "VCon") (EVar "runtime")) (EVar "vs")))) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EApp (EVar "fieldPlans") (EVar "fields"))) (EVar "values")))) (arm (PCon "Err" PWild) () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "shrinkNominalFields" ((PVar "ge") (PVar "env") (PVar "nominal") (PVar "ctors") (PCon "VRecord" (PVar "runtime") (PVar "fields"))) (EMatch (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EApp (EVar "genEnvPlan") (EVar "ge"))) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "vs")) (EApp (EApp (EVar "VRecord") (EVar "runtime")) (EApp (EApp (EVar "zipNames") (EApp (EVar "fieldNames") (EVar "fields"))) (EVar "vs"))))) (EApp (EApp (EApp (EApp (EVar "shrinkPlanValues") (EVar "ge")) (EVar "env")) (EApp (EVar "fieldPlans") (EVar "plans"))) (EApp (EVar "fieldValues") (EVar "fields"))))) (arm (PCon "Err" PWild) () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "shrinkNominalFields" (PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "planCtorRuntime" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor")))))
(DFunDef false "planCtorRuntime" (PWild (PList)) (EVar "None"))
(DFunDef false "planCtorRuntime" ((PVar "runtime") (PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "actual") PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "runtime") (EVar "actual")) (EApp (EVar "Some") (EVar "ctor")) (EApp (EApp (EVar "planCtorRuntime") (EVar "runtime")) (EVar "rest"))))
(DTypeSig false "fieldPlans" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "fieldPlans" ((PList)) (EListLit))
(DFunDef false "fieldPlans" ((PCons (PTuple PWild (PVar "plan")) (PVar "rest"))) (EBinOp "::" (EVar "plan") (EApp (EVar "fieldPlans") (EVar "rest"))))
(DTypeSig false "fieldNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fieldNames" ((PList)) (EListLit))
(DFunDef false "fieldNames" ((PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "::" (EVar "name") (EApp (EVar "fieldNames") (EVar "rest"))))
(DTypeSig false "fieldValues" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fieldValues" ((PList)) (EListLit))
(DFunDef false "fieldValues" ((PCons (PTuple PWild (PVar "value")) (PVar "rest"))) (EBinOp "::" (EVar "value") (EApp (EVar "fieldValues") (EVar "rest"))))
(DTypeSig false "zipNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "zipNames" ((PList) PWild) (EListLit))
(DFunDef false "zipNames" (PWild (PList)) (EListLit))
(DFunDef false "zipNames" ((PCons (PVar "name") (PVar "names")) (PCons (PVar "value") (PVar "values"))) (EBinOp "::" (ETuple (EVar "name") (EVar "value")) (EApp (EApp (EVar "zipNames") (EVar "names")) (EVar "values"))))
(DTypeSig false "printCounterexample" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printCounterexample" ((PList)) (ELit LUnit))
(DFunDef false "printCounterexample" ((PCons (PTuple (PVar "x") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "v")))) (ELit (LString ""))))) (DoExpr (EApp (EVar "printCounterexample") (EVar "rest")))))
(DTypeSig false "escStrLocal" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStrLocal" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "s")) (ELit (LString "\""))))
(DTypeSig false "shrinkFuel" (TyCon "Int"))
(DFunDef false "shrinkFuel" () (ELit (LInt 10000)))
(DTypeSig false "shrinkLoop" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool")))))))))
(DFunDef false "shrinkLoop" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "shrinkLoopFuel") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "candidate")) (EVar "shrinkFuel")))
(DTypeSig false "shrinkLoopFuel" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool"))))))))))
(DFunDef false "shrinkLoopFuel" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate0") (PVar "fuel0")) (ELetGroup ((lgb "go" (clause ((PVar "candidate") (PLit (LInt 0))) (ETuple (EVar "candidate") (EVar "True"))) (clause ((PVar "candidate") (PVar "fuel")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "tryShrinkOne") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "body")) (EVar "candidate")) (ELit (LInt 0))) (arm (PCon "Some" (PVar "better")) () (EApp (EApp (EVar "go") (EVar "better")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))) (arm (PCon "None") () (ETuple (EVar "candidate") (EVar "False"))))))) (EApp (EApp (EVar "go") (EVar "candidate0")) (EVar "fuel0"))))
(DTypeSig false "tryShrinkOne" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))))))
(DFunDef false "tryShrinkOne" ((PVar "genEnv") (PVar "evalEnv") (PVar "params") (PVar "body") (PVar "candidate") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "listLen") (EVar "params"))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PCon "PropParam" (PVar "x") PWild PWild (PVar "ty")) (EApp (EApp (EVar "nthList") (EVar "params")) (EVar "i"))) (DoLet false false (PVar "currentV") (EApp (EApp (EVar "assocVal") (EVar "x")) (EVar "candidate"))) (DoLet false false (PVar "smaller") (EApp (EApp (EApp (EApp (EVar "shrinkForParam") (EVar "genEnv")) (EVar "evalEnv")) (EVar "ty")) (EVar "currentV"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findSmaller") (EVar "evalEnv")) (EVar "body")) (EVar "candidate")) (EVar "x")) (EVar "smaller")) (arm (PCon "Some" (PVar "better")) () (EApp (EVar "Some") (EVar "better"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "findSmaller" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "findSmaller" ((PVar "evalEnv") (PVar "body") (PVar "candidate") (PVar "x") (PVar "arg40")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "sv") (PVar "rest"))) (EBlock (DoLet false false (PVar "candidate2") (EApp (EApp (EApp (EVar "replaceVal") (EVar "x")) (EVar "sv")) (EVar "candidate"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "checkProp") (EVar "evalEnv")) (EVar "body")) (EVar "candidate2")) (EApp (EVar "go") (EVar "rest")) (EApp (EVar "Some") (EVar "candidate2")))))))) (EApp (EVar "go") (EVar "arg40"))))
(DTypeSig false "assocVal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "assocVal" ((PVar "x") (PVar "kvs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "kvs")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "prop shrink: missing binding ")) (EVar "x"))))))
(DTypeSig false "replaceVal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "replaceVal" ((PVar "x") (PVar "sv") (PVar "vals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "k") (EVar "x")) (EBinOp "::" (ETuple (EVar "k") (EVar "sv")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "vals"))))
(DTypeSig false "isProp" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isProp" ((PCon "DProp" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "isProp" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isProp") (EVar "d")))
(DFunDef false "isProp" (PWild) (EVar "False"))
(DTypeSig true "filterProps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "filterProps" ((PVar "decls")) (EApp (EApp (EVar "filterDecls") (EVar "isProp")) (EVar "decls")))
(DTypeSig false "filterDecls" (TyFun (TyFun (TyCon "Decl") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterDecls" (PWild (PList)) (EListLit))
(DFunDef false "filterDecls" ((PVar "p") (PCons (PVar "d") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "d")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "filterDecls") (EVar "p")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterDecls") (EVar "p")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "filterPropsByName" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "filterPropsByName" ((PCon "None") (PVar "decls")) (EVar "decls"))
(DFunDef false "filterPropsByName" ((PCon "Some" (PVar "sub")) (PVar "decls")) (EApp (EApp (EVar "filterDecls") (EApp (EVar "propNameMatches") (EMethodRef "sub"))) (EVar "decls")))
(DTypeSig false "propNameMatches" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "propNameMatches" ((PVar "sub") (PCon "DProp" PWild (PVar "name") PWild PWild)) (EApp (EApp (EVar "substringMatch") (EMethodRef "sub")) (EVar "name")))
(DFunDef false "propNameMatches" (PWild PWild) (EVar "False"))
(DTypeSig true "runAllProps" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") (Some "e") (TyCon "Bool")))))))))))
(DFunDef false "runAllProps" ((PVar "facts") (PVar "cases") (PVar "filterOpt") (PVar "target") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EBlock (DoLet false false (PVar "props") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "program")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "props")) (EVar "True") (EBlock (DoLet false false (PVar "genEnv") (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (DoLet false false (PVar "results") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEach") (EVar "facts")) (EVar "cases")) (EVar "target")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "props"))) (DoLet false false (PVar "nPass") (EApp (EVar "countTrue") (EVar "results"))) (DoLet false false (PVar "nFail") (EBinOp "-" (EApp (EVar "listLen") (EVar "results")) (EVar "nPass"))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nPass")))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nFail")))) (ELit (LString " failed"))))) (DoExpr (EBinOp "==" (EVar "nFail") (ELit (LInt 0)))))))))
(DTypeSig false "runEach" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") (Some "e") (TyApp (TyCon "List") (TyCon "Bool")))))))))))
(DFunDef false "runEach" ((PVar "facts") (PVar "cases") (PVar "target") (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "props")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "p") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runProp") (EVar "facts")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "p")) (EVar "cases")) (EVar "target")) (EVar "propLines")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "props"))))
(DTypeSig false "countTrue" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "countTrue" ((PList)) (ELit (LInt 0)))
(DFunDef false "countTrue" ((PCons (PCon "True") (PVar "rest"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "countTrue") (EVar "rest"))))
(DFunDef false "countTrue" ((PCons (PCon "False") (PVar "rest"))) (EApp (EVar "countTrue") (EVar "rest")))
(DData Public "PropStatus" () ((variant "PropPassedResult" (ConPos)) (variant "PropFailedResult" (ConPos)) (variant "PropErroredResult" (ConPos))) ())
(DData Public "PropFailureKind" () ((variant "PropLawFalse" (ConPos)) (variant "PropCapabilityError" (ConPos)) (variant "PropBuildError" (ConPos)) (variant "PropRuntimeError" (ConPos)) (variant "PropProtocolError" (ConPos)) (variant "PropTypeError" (ConPos))) ())
(DData Public "PropRequest" () ((variant "PropRequest" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DTypeSig true "propRequestName" (TyFun (TyCon "PropRequest") (TyCon "String")))
(DFunDef false "propRequestName" ((PCon "PropRequest" (PVar "name") PWild PWild)) (EVar "name"))
(DTypeSig true "propRequestSeed" (TyFun (TyCon "PropRequest") (TyCon "Int")))
(DFunDef false "propRequestSeed" ((PCon "PropRequest" PWild (PVar "seed") PWild)) (EVar "seed"))
(DTypeSig true "propRequestCases" (TyFun (TyCon "PropRequest") (TyCon "Int")))
(DFunDef false "propRequestCases" ((PCon "PropRequest" PWild PWild (PVar "cases"))) (EVar "cases"))
(DData Public "PropResult" () ((variant "PropResult" (ConPos (TyCon "String") (TyCon "String") (TyCon "PropStatus") (TyApp (TyCon "Option") (TyCon "PropFailureKind")) (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "PreparedPropRequest" () ((variant "PreparedRun" (ConPos (TyCon "PropRequest") (TyCon "Decl") (TyApp (TyCon "List") (TyCon "GenPlan")))) (variant "PreparedResult" (ConPos (TyCon "PropResult")))) ())
(DTypeSig true "propResultName" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultName" ((PCon "PropResult" PWild (PVar "n") PWild PWild PWild PWild PWild)) (EVar "n"))
(DTypeSig true "propResultEngine" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultEngine" ((PCon "PropResult" (PVar "e") PWild PWild PWild PWild PWild PWild)) (EVar "e"))
(DTypeSig true "propResultPassed" (TyFun (TyCon "PropResult") (TyCon "Bool")))
(DFunDef false "propResultPassed" ((PCon "PropResult" PWild PWild (PCon "PropPassedResult") PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "propResultPassed" (PWild) (EVar "False"))
(DTypeSig true "propResultDetail" (TyFun (TyCon "PropResult") (TyCon "String")))
(DFunDef false "propResultDetail" ((PCon "PropResult" PWild PWild PWild PWild (PVar "d") PWild PWild)) (EVar "d"))
(DTypeSig true "propResultStatus" (TyFun (TyCon "PropResult") (TyCon "PropStatus")))
(DFunDef false "propResultStatus" ((PCon "PropResult" PWild PWild (PVar "s") PWild PWild PWild PWild)) (EVar "s"))
(DTypeSig true "propResultFailureKind" (TyFun (TyCon "PropResult") (TyApp (TyCon "Option") (TyCon "PropFailureKind"))))
(DFunDef false "propResultFailureKind" ((PCon "PropResult" PWild PWild PWild (PVar "kind") PWild PWild PWild)) (EVar "kind"))
(DTypeSig true "propResultSeed" (TyFun (TyCon "PropResult") (TyCon "Int")))
(DFunDef false "propResultSeed" ((PCon "PropResult" PWild PWild PWild PWild PWild (PVar "seed") PWild)) (EVar "seed"))
(DTypeSig true "propResultCases" (TyFun (TyCon "PropResult") (TyCon "Int")))
(DFunDef false "propResultCases" ((PCon "PropResult" PWild PWild PWild PWild PWild PWild (PVar "cases"))) (EVar "cases"))
(DTypeSig true "runAllPropsResults" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runAllPropsResults" ((PVar "facts") (PVar "cases") (PVar "filterOpt") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EBlock (DoLet false false (PVar "props") (EApp (EApp (EVar "filterPropsByName") (EVar "filterOpt")) (EApp (EVar "filterProps") (EVar "program")))) (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "props")) (EListLit) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runEachResult") (EVar "cases")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props"))))))
(DTypeSig true "runAllPropRequestsResults" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runAllPropRequestsResults" ((PVar "facts") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program") (PVar "allDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequests") (EVar "facts")) (EVar "requests")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnv") (EVar "program")) (EVar "allDecls"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program"))))
(DTypeSig true "runAllPlannedPropRequestsResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runAllPlannedPropRequestsResults" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program")) (EMatch (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules")) (arm (PCon "Ok" (PVar "planEnv")) () (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsInEnv") (EVar "requests")) (EVar "propLines")) (EApp (EApp (EVar "buildGenEnvWithPlan") (EApp (EVar "runtimeModuleDecls") (EVar "modules"))) (EVar "planEnv"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program")))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "requestPlanError") (EVar "err"))) (EVar "requests")))))
(DTypeSig true "preparePlannedPropRequests" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "preparePlannedPropRequests" ((PVar "root") (PVar "modules") (PVar "requests") (PVar "rootProps")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "env")) (ETuple (EVar "env") (EApp (EApp (EApp (EApp (EVar "prepareRequests") (EVar "env")) (EVar "requests")) (EVar "requests")) (EApp (EVar "filterProps") (EVar "rootProps")))))) (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules"))))
(DTypeSig false "prepareRequests" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "prepareRequests" ((PVar "env") (PVar "all") (PVar "requests0") (PVar "props")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "row") (EIf (EApp (EApp (EVar "requestNameRepeated") (EVar "name")) (EDictApp "all")) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "duplicateRequest") (EVar "name")) (EVar "seed")) (EVar "cases"))) (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property request has a non-positive case count"))) (EVar "seed")) (EVar "cases"))) (EMatch (EApp (EApp (EVar "propsNamed") (EVar "name")) (EVar "props")) (arm (PList (PAs "decl" (PCon "DProp" PWild PWild (PVar "params") PWild))) () (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EVar "env")) (EVar "name")) (EVar "params")) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EVar "PreparedRun") (EVar "request")) (EVar "decl")) (EVar "plans"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "e")))))) (arm (PList) () (EApp (EVar "PreparedResult") (EApp (EVar "missingRequest") (EVar "request")))) (arm PWild () (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request is ambiguous: the root module declares '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases")))))))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "requests0"))))
(DTypeSig true "runPreparedPropRequestsResults" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedPropRequestsResults" ((PVar "planEnv") (PVar "helpers") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "runtimeDecls")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedRows") (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EVar "runtimeDecls")) (EVar "planEnv")) (EVar "helpers"))) (ELit (LInt 0))) (EVar "rows")) (EVar "propLines")) (EVar "evalEnv")) (ELam (PWild PWild) (ELit LUnit))))
(DTypeSig true "streamPreparedPropRequests" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect () (Some "e") (TyCon "Unit"))))))))))
(DFunDef false "streamPreparedPropRequests" ((PVar "planEnv") (PVar "helpers") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "runtimeDecls") (PVar "onRow")) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedRows") (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EVar "runtimeDecls")) (EVar "planEnv")) (EVar "helpers"))) (ELit (LInt 0))) (EVar "rows")) (EVar "propLines")) (EVar "evalEnv")) (EVar "onRow"))) (DoExpr (ELit LUnit))))
(DTypeSig false "runPreparedRows" (TyFun (TyCon "GenEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "PropResult") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPreparedRows" ((PVar "genEnv") (PVar "i0") (PVar "rows") (PVar "propLines") (PVar "evalEnv") (PVar "onRow")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "onRow") (EVar "i")) (EVar "result"))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (clause ((PVar "i") (PCons (PCon "PreparedRun" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PCon "DProp" PWild PWild (PVar "params") (PVar "body")) (PVar "plans")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "seedPropRng") (EVar "seed"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "evalEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailurePlanned") (EVar "genEnv")) (EVar "evalEnv")) (EVar "params")) (EVar "plans")) (EVar "body")) (EVar "cases")) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "onRow") (EVar "i")) (EVar "result"))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "i")) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "rows"))))
(DTypeSig true "runAllPlannedPropRequestsWithHelpersResults" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runAllPlannedPropRequestsWithHelpersResults" ((PVar "root") (PVar "modules") (PVar "helpers") (PVar "requests") (PVar "propLines") (PVar "evalEnv") (PVar "program")) (EMatch (EApp (EApp (EVar "buildPlanEnvModules") (EVar "root")) (EVar "modules")) (arm (PCon "Ok" (PVar "planEnv")) () (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsInEnv") (EVar "requests")) (EVar "propLines")) (EApp (EApp (EApp (EVar "buildGenEnvWithHelpers") (EApp (EVar "runtimeModuleDecls") (EVar "modules"))) (EVar "planEnv")) (EVar "helpers"))) (EVar "evalEnv")) (EApp (EVar "filterProps") (EVar "program")))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "requestPlanError") (EVar "err"))) (EVar "requests")))))
(DTypeSig false "runtimeModuleDecls" (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "runtimeModuleDecls" ((PList)) (EListLit))
(DFunDef false "runtimeModuleDecls" ((PCons (PCon "PlanModule" PWild PWild (PVar "runtime")) (PVar "rest"))) (EBinOp "++" (EVar "runtime") (EApp (EVar "runtimeModuleDecls") (EVar "rest"))))
(DTypeSig false "requestPlanError" (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "requestPlanError" ((PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "err")))
(DTypeSig false "runPropRequests" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runPropRequests" ((PVar "facts") (PVar "requests") (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "props")) (EBlock (DoLet false false (PVar "rootEnv") (EApp (EApp (EVar "extendEnv") (EApp (EApp (EVar "EvalEnv") (EVar "facts")) (EListLit (EApp (EVar "ScanFrame") (EListLit))))) (EVar "evalEnv"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EVar "requests")) (EVar "requests")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props")))))
(DTypeSig false "runPropRequestsInEnv" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPropRequestsInEnv" ((PVar "requests") (PVar "propLines") (PVar "genEnv") (PVar "rootEnv") (PVar "props")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EVar "requests")) (EVar "requests")) (EVar "propLines")) (EVar "genEnv")) (EListLit)) (EVar "rootEnv")) (EVar "props")))
(DTypeSig false "runPropRequestsChecked" (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult")))))))))))
(DFunDef false "runPropRequestsChecked" (PWild (PList) PWild PWild PWild PWild PWild) (EListLit))
(DFunDef false "runPropRequestsChecked" ((PVar "all") (PCons (PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "rest")) (PVar "propLines") (PVar "genEnv") (PVar "evalEnv") (PVar "rootEnv") (PVar "props")) (EBlock (DoLet false false (PVar "result") (EIf (EApp (EApp (EVar "requestNameRepeated") (EVar "name")) (EDictApp "all")) (EApp (EApp (EApp (EVar "duplicateRequest") (EVar "name")) (EVar "seed")) (EVar "cases")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequest") (EVar "request")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props")))) (DoExpr (EBinOp "::" (EVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPropRequestsChecked") (EDictApp "all")) (EVar "rest")) (EVar "propLines")) (EVar "genEnv")) (EVar "evalEnv")) (EVar "rootEnv")) (EVar "props"))))))
(DTypeSig false "requestNameRepeated" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyCon "Bool"))))
(DFunDef false "requestNameRepeated" ((PVar "name") (PVar "requests")) (EBinOp ">" (EApp (EApp (EVar "requestNameCount") (EVar "name")) (EVar "requests")) (ELit (LInt 1))))
(DTypeSig false "requestNameCount" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyCon "Int"))))
(DFunDef false "requestNameCount" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "requestNameCount" ((PVar "name") (PCons (PCon "PropRequest" (PVar "actual") PWild PWild) (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "==" (EVar "name") (EVar "actual")) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EApp (EVar "requestNameCount") (EVar "name")) (EVar "rest"))))
(DTypeSig false "duplicateRequest" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "PropResult")))))
(DFunDef false "duplicateRequest" ((PVar "name") (PVar "seed") (PVar "cases")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request names '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runPropRequest" (TyFun (TyCon "PropRequest") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyCon "PropResult")))))))))
(DFunDef false "runPropRequest" ((PAs "request" (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (PVar "propLines") (PVar "genEnv") PWild (PVar "rootEnv") (PVar "props")) (EBlock (DoLet false false (PVar "matches") (EApp (EApp (EVar "propsNamed") (EVar "name")) (EVar "props"))) (DoExpr (EIf (EBinOp "<=" (EVar "cases") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property request has a non-positive case count"))) (EVar "seed")) (EVar "cases")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "matches")) (ELit (LInt 1))) (EBlock (DoExpr (EApp (EVar "seedPropRng") (EVar "seed"))) (DoExpr (EMatch (EVar "matches") (arm (PList (PCon "DProp" PWild PWild (PVar "params") (PVar "body"))) () (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "e"))) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "rootEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "cases")) (ELit (LInt 1)))))))) (arm PWild () (EApp (EVar "missingRequest") (EVar "request")))))) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "matches")) (ELit (LInt 0))) (EApp (EVar "missingRequest") (EVar "request")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request is ambiguous: the root module declares '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' more than once")))) (EVar "seed")) (EVar "cases"))))))))
(DTypeSig false "propsNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "propsNamed" (PWild (PList)) (EListLit))
(DFunDef false "propsNamed" ((PVar "wanted") (PCons (PAs "d" (PCon "DProp" PWild (PVar "name") PWild PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "wanted") (EVar "name")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "propsNamed" ((PVar "wanted") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "propsNamed") (EVar "wanted")) (EVar "rest")))
(DTypeSig false "missingRequest" (TyFun (TyCon "PropRequest") (TyCon "PropResult")))
(DFunDef false "missingRequest" ((PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "property request names no root declaration '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runEachResult" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "runEachResult" ((PVar "cases") (PVar "propLines") (PVar "genEnv") (PVar "_evalEnv") (PVar "rootEnv") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DProp" PWild (PVar "name") (PVar "params") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "seedAtStart") (EUnOp "!" (EVar "propRngStateRef"))) (DoExpr (EBinOp "::" (EMatch (EApp (EApp (EApp (EVar "planPropParams") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "name")) (EVar "params")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EApp (EVar "capabilityResult") (EVar "name")) (EVar "seedAtStart")) (EVar "cases")) (EVar "e"))) (arm (PCon "Ok" (PVar "plans")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runPlannedProp") (EVar "genEnv")) (EVar "rootEnv")) (EVar "body")) (EVar "plans")) (EVar "name")) (EVar "seedAtStart")) (EVar "cases")) (EVar "propLines")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "findFailure") (EVar "genEnv")) (EVar "rootEnv")) (EVar "params")) (EVar "body")) (EVar "cases")) (ELit (LInt 1))))))) (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "planPropParams" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyApp (TyCon "List") (TyCon "GenPlan")))))))
(DFunDef false "planPropParams" ((PVar "planEnv") (PVar "propName") (PVar "params0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PCon "PropParam" (PVar "param") PWild PWild (PVar "ty")) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "planEnv")) (EVar "propName")) (EVar "param")) (EVar "ty")) (EApp (EVar "go") (EVar "rest"))) (arm (PTuple (PCon "Ok" (PVar "plan")) (PCon "Ok" (PVar "plans"))) () (EApp (EVar "Ok") (EBinOp "::" (EVar "plan") (EVar "plans")))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "Err") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))))))) (EApp (EVar "go") (EVar "params0"))))
(DTypeSig false "capabilityResult" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "PlanError") (TyCon "PropResult"))))))
(DFunDef false "capabilityResult" ((PVar "name") (PVar "seed") (PVar "cases") (PVar "err")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runtimeResult" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "PropResult"))))))
(DFunDef false "runtimeResult" ((PVar "name") (PVar "seed") (PVar "cases") (PVar "detail")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropRuntimeError"))) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "runPlannedProp" (TyFun (TyCon "GenEnv") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))))) (TyEffect () (Some "e") (TyCon "PropResult"))))))))))))
(DFunDef false "runPlannedProp" ((PVar "genEnv") (PVar "env") (PVar "body") (PVar "plans") (PVar "name") (PVar "seed") (PVar "cases") (PVar "propLines") (PVar "finder")) (EMatch (EApp (EApp (EApp (EVar "helperFailure") (EVar "genEnv")) (EVar "env")) (EVar "plans")) (arm (PCon "Some" (PVar "detail")) () (EApp (EApp (EApp (EApp (EVar "runtimeResult") (EVar "name")) (EVar "seed")) (EVar "cases")) (EVar "detail"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "beginCustomPropStream") (EVar "seed"))) (DoLet false false (PVar "outcome") (EApp (EVar "finder") (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propResultOf") (EApp (EVar "genEnvPlan") (EVar "genEnv"))) (EVar "plans")) (EVar "cases")) (EVar "seed")) (EApp (EApp (EVar "lineOfPropName") (EVar "name")) (EVar "propLines"))) (EVar "name")) (EVar "outcome"))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "PropFailed" PWild (PVar "shrunk") PWild) () (EBlock (DoExpr (EApp (EVar "resetOutput") (ELit LUnit))) (DoLet false false PWild (EApp (EApp (EApp (EVar "checkProp") (EVar "env")) (EVar "body")) (EVar "shrunk"))) (DoExpr (EApp (EApp (EVar "withReplayPrinted") (EApp (EVar "readOutput") (ELit LUnit))) (EVar "row"))))) (arm (PCon "PropPassed") () (EVar "row"))))))))
(DTypeSig false "withReplayPrinted" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "withReplayPrinted" ((PVar "out") (PCon "PropResult" (PVar "engine") (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EApp (EApp (EApp (EVar "printedUnder") (EVar "detail")) (EVar "out")) (ELit (LString "")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "propResultOf" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "PropOutcome") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "PropResult")))))))))
(DFunDef false "propResultOf" (PWild PWild (PVar "cases") (PVar "seed") (PVar "_line") (PVar "name") (PCon "PropPassed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropPassedResult")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cases")))) (ELit (LString " tests passed")))) (EVar "seed")) (EVar "cases")))
(DFunDef false "propResultOf" ((PVar "planEnv") (PVar "plans") (PVar "cases") (PVar "seed") (PVar "line") (PVar "name") (PCon "PropFailed" (PVar "run") (PVar "shrunk") (PVar "fuelExhausted"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (ELit (LString "eval"))) (EVar "name")) (EVar "PropFailedResult")) (EApp (EVar "Some") (EVar "PropLawFalse"))) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "lineDetailPrefix") (EVar "line")) (ELit (LString "failed after ")) (EApp (EVar "intToString") (EVar "run")) (EIf (EBinOp "==" (EVar "run") (ELit (LInt 1))) (ELit (LString " test; counterexample: ")) (ELit (LString " tests; counterexample: "))) (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "planEnv")) (EVar "plans")) (EVar "shrunk")) (EIf (EVar "fuelExhausted") (ELit (LString " (WARNING: shrink fuel exhausted, counterexample may not be minimal — see #1307)")) (ELit (LString "")))))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "lineDetailPrefix" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "lineDetailPrefix" ((PLit (LInt 0))) (ELit (LString "")))
(DFunDef false "lineDetailPrefix" ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ": "))))
(DTypeSig false "renderCounterexample" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "renderCounterexample" (PWild PWild (PList)) (ELit (LString "")))
(DFunDef false "renderCounterexample" ((PVar "env") (PCons (PVar "plan") (PVar "_plans")) (PList (PTuple (PVar "name") (PVar "value")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString ""))))
(DFunDef false "renderCounterexample" ((PVar "env") (PCons (PVar "plan") (PVar "plans")) (PCons (PTuple (PVar "name") (PVar "value")) (PVar "rest"))) (EApp (EVar "stringConcat") (EListLit (EVar "name") (ELit (LString " = ")) (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")) (ELit (LString ", ")) (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "env")) (EVar "plans")) (EVar "rest")))))
(DFunDef false "renderCounterexample" (PWild PWild (PList (PTuple (PVar "name") PWild))) (EBinOp "++" (EVar "name") (ELit (LString " = <unplanned>"))))
(DFunDef false "renderCounterexample" ((PVar "env") (PList) (PCons (PTuple (PVar "name") PWild) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = <unplanned>, "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderCounterexample") (EVar "env")) (EListLit)) (EVar "rest")))) (ELit (LString ""))))
(DData Private "Shown" () ((variant "Atom" (ConPos (TyCon "String"))) (variant "Applied" (ConPos (TyCon "String")))) ())
(DTypeSig false "shownText" (TyFun (TyCon "Shown") (TyCon "String")))
(DFunDef false "shownText" ((PCon "Atom" (PVar "text"))) (EVar "text"))
(DFunDef false "shownText" ((PCon "Applied" (PVar "text"))) (EVar "text"))
(DTypeSig false "shownArg" (TyFun (TyCon "Shown") (TyCon "String")))
(DFunDef false "shownArg" ((PCon "Atom" (PVar "text"))) (EVar "text"))
(DFunDef false "shownArg" ((PCon "Applied" (PVar "text"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "text")) (ELit (LString ")"))))
(DTypeSig false "renderPlanValue" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))))
(DFunDef false "renderPlanValue" ((PVar "env") (PVar "plan") (PVar "value")) (EApp (EVar "shownText") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))))
(DTypeSig false "renderShown" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))))
(DFunDef false "renderShown" (PWild (PCon "GInt") (PVar "value")) (EApp (EVar "shownNumber") (EVar "value")))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PCon "VBool" (PCon "True"))) (EApp (EVar "Atom") (ELit (LString "True"))))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PCon "VBool" (PCon "False"))) (EApp (EVar "Atom") (ELit (LString "False"))))
(DFunDef false "renderShown" (PWild (PCon "GBool") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GFloat") (PVar "value")) (EApp (EVar "shownNumber") (EVar "value")))
(DFunDef false "renderShown" (PWild (PCon "GChar") (PCon "VChar" (PVar "c"))) (EApp (EVar "Atom") (EApp (EVar "debugCharLit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))))
(DFunDef false "renderShown" (PWild (PCon "GChar") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GString") (PCon "VString" (PVar "s"))) (EApp (EVar "Atom") (EApp (EVar "debugStringLit") (EVar "s"))))
(DFunDef false "renderShown" (PWild (PCon "GString") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" (PWild (PCon "GUnit") (PVar "value")) (EApp (EVar "Atom") (EApp (EVar "ppValue") (EVar "value"))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GList" (PVar "plan")) (PCon "VList" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EApp (EApp (EVar "renderPlanValues") (EVar "env")) (EVar "plan")) (EVar "values"))) (ELit (LString "]")))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GArray" (PVar "plan")) (PCon "VArray" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "[|")) (EApp (EApp (EApp (EVar "renderPlanValues") (EVar "env")) (EVar "plan")) (EApp (EVar "arrayValues") (EVar "values")))) (ELit (LString "|]")))))
(DFunDef false "renderShown" (PWild (PCon "GOption" PWild) (PCon "VCon" (PLit (LString "None")) (PList))) (EApp (EVar "Atom") (ELit (LString "None"))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GOption" (PVar "plan")) (PCon "VCon" (PLit (LString "Some")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GResult" (PVar "err") PWild) (PCon "VCon" (PLit (LString "Err")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "err")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GResult" PWild (PVar "ok")) (PCon "VCon" (PLit (LString "Ok")) (PList (PVar "value")))) (EApp (EVar "Applied") (EBinOp "++" (ELit (LString "Ok ")) (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "ok")) (EVar "value"))))))
(DFunDef false "renderShown" ((PVar "env") (PCon "GTuple" (PVar "plans")) (PCon "VTuple" (PVar "values"))) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EApp (EVar "renderPlanValuePairs") (EVar "env")) (EVar "plans")) (EVar "values"))) (ELit (LString ")")))))
(DFunDef false "renderShown" ((PVar "env") (PAs "nominal" (PCon "GNominal" (PVar "key") PWild)) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "renderNominalValue") (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "value")))
(DFunDef false "renderShown" ((PVar "env") (PCon "GCustom" (PCon "CustomPlan" (PVar "key") (PVar "carrier") PWild)) (PVar "value")) (EMatch (EApp (EApp (EVar "displayCarrierPlans") (EVar "env")) (EApp (EVar "carrierArgs") (EVar "carrier"))) (arm (PCon "Some" (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "renderNominalValue") (EVar "env")) (EApp (EApp (EVar "GNominal") (EVar "key")) (EVar "args"))) (EVar "key")) (EVar "value"))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderShown" (PWild PWild PWild) (EApp (EVar "Atom") (ELit (LString "<value>"))))
(DTypeSig false "shownNumber" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))
(DFunDef false "shownNumber" ((PVar "value")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "ppValue") (EVar "value"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "text")) (EApp (EVar "Applied") (EVar "text")) (EApp (EVar "Atom") (EVar "text"))))))
(DTypeSig false "renderPlanValues" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String")))))
(DFunDef false "renderPlanValues" ((PVar "env") (PVar "plan") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PList (PVar "value"))) (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value"))) (clause ((PCons (PVar "value") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "rest")))) (ELit (LString "")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "arrayValues" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "arrayValues" ((PVar "values")) (EApp (EApp (EApp (EVar "arrayValuesGo") (EVar "values")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "values"))))
(DTypeSig false "arrayValuesGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "arrayValuesGo" ((PVar "values") (PVar "index0") (PVar "size")) (ELetGroup ((lgb "go" (clause ((PVar "index")) (EIf (EBinOp ">=" (EMethodRef "index") (EVar "size")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EMethodRef "index")) (EVar "values")) (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "index0"))))
(DTypeSig false "renderPlanValuePairs" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String")))))
(DFunDef false "renderPlanValuePairs" (PWild (PList) (PList)) (ELit (LString "")))
(DFunDef false "renderPlanValuePairs" ((PVar "env") (PCons (PVar "plan") (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EBlock (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "plans")) (EApp (EVar "isEmptyL") (EVar "values"))) (EVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rendered"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValuePairs") (EVar "env")) (EVar "plans")) (EVar "values")))) (ELit (LString "")))))))
(DFunDef false "renderPlanValuePairs" (PWild PWild PWild) (ELit (LString "<value>")))
(DTypeSig false "renderNominalValue" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown"))))))
(DFunDef false "renderNominalValue" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "value")) (EMatch (EApp (EApp (EVar "planDef") (EVar "env")) (EVar "key")) (arm (PCon "Ok" (PCon "PlanDef" PWild (PVar "owner") PWild (PVar "visibility") (PVar "ctors"))) () (EIf (EApp (EApp (EApp (EVar "nominalVisible") (EVar "env")) (EVar "owner")) (EVar "visibility")) (EApp (EApp (EApp (EApp (EApp (EVar "renderVisibleNominal") (EVar "env")) (EVar "nominal")) (EVar "key")) (EVar "ctors")) (EVar "value")) (EApp (EVar "hiddenType") (EVar "key")))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key")))))
(DTypeSig false "nominalVisible" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PlanVisibility") (TyCon "Bool")))))
(DFunDef false "nominalVisible" (PWild PWild (PCon "PlanPublicCtors")) (EVar "True"))
(DFunDef false "nominalVisible" ((PCon "PlanEnv" (PVar "root") PWild PWild PWild PWild) (PVar "owner") (PCon "PlanLocal")) (EBinOp "==" (EVar "owner") (EVar "root")))
(DFunDef false "nominalVisible" ((PCon "PlanEnv" (PVar "root") PWild PWild PWild PWild) (PVar "owner") (PCon "PlanAbstract")) (EBinOp "==" (EVar "owner") (EVar "root")))
(DTypeSig false "hiddenType" (TyFun (TyCon "TypeKey") (TyCon "Shown")))
(DFunDef false "hiddenType" ((PCon "TypeKey" (PVar "name") PWild)) (EApp (EVar "Atom") (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EVar "name")) (ELit (LString ">")))))
(DTypeSig false "renderVisibleNominal" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "GenPlan") (TyFun (TyCon "TypeKey") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Shown")))))))
(DFunDef false "renderVisibleNominal" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "ctors") (PCon "VCon" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EVar "env")) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PAs "fields" (PCons (PTuple (PCon "Some" PWild) PWild) PWild))) () (EApp (EApp (EApp (EApp (EVar "renderNamedCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EApp (EApp (EVar "zipNames") (EApp (EApp (EMethodRef "filterMap") (EVar "fst")) (EVar "fields"))) (EVar "values")))) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EApp (EApp (EVar "renderPositionalCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EVar "values"))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key"))))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderVisibleNominal" ((PVar "env") (PVar "nominal") (PVar "key") (PVar "ctors") (PCon "VRecord" (PVar "runtime") (PVar "values"))) (EMatch (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "ctors")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EApp (EApp (EApp (EVar "instantiateCtor") (EVar "env")) (EVar "nominal")) (EVar "ctor")) (arm (PCon "Ok" (PVar "fields")) () (EApp (EApp (EApp (EApp (EVar "renderNamedCtor") (EVar "env")) (EVar "ctor")) (EVar "fields")) (EVar "values"))) (arm (PCon "Err" PWild) () (EApp (EVar "hiddenType") (EVar "key"))))) (arm (PCon "None") () (EApp (EVar "hiddenType") (EVar "key")))))
(DFunDef false "renderVisibleNominal" (PWild PWild (PVar "key") PWild PWild) (EApp (EVar "hiddenType") (EVar "key")))
(DTypeSig false "runtimeCtor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanCtor")) (TyApp (TyCon "Option") (TyCon "PlanCtor")))))
(DFunDef false "runtimeCtor" (PWild (PList)) (EVar "None"))
(DFunDef false "runtimeCtor" ((PVar "runtime") (PCons (PAs "ctor" (PCon "PlanCtor" PWild (PVar "actual") PWild)) (PVar "rest"))) (EIf (EBinOp "==" (EVar "runtime") (EVar "actual")) (EApp (EVar "Some") (EVar "ctor")) (EIf (EVar "otherwise") (EApp (EApp (EVar "runtimeCtor") (EVar "runtime")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderPositionalCtor" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "PlanCtor") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Shown"))))))
(DFunDef false "renderPositionalCtor" (PWild (PCon "PlanCtor" (PVar "source") PWild PWild) (PList) (PList)) (EApp (EVar "Atom") (EVar "source")))
(DFunDef false "renderPositionalCtor" ((PVar "env") (PCon "PlanCtor" (PVar "source") PWild PWild) (PVar "fields") (PVar "values")) (EMatch (EApp (EApp (EApp (EVar "renderArgs") (EVar "env")) (EVar "fields")) (EVar "values")) (arm (PCon "Some" (PVar "args")) () (EApp (EVar "Applied") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EBinOp "::" (EVar "source") (EVar "args"))))) (arm (PCon "None") () (EApp (EVar "Atom") (ELit (LString "<value>"))))))
(DTypeSig false "renderNamedCtor" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "PlanCtor") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Shown"))))))
(DFunDef false "renderNamedCtor" ((PVar "env") (PCon "PlanCtor" (PVar "source") PWild PWild) (PVar "fields") (PVar "values")) (EApp (EVar "Applied") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "source"))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderNamedFields") (EVar "env")) (EVar "fields")) (EVar "values")))) (ELit (LString " }")))))
(DTypeSig false "renderArgs" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renderArgs" (PWild (PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "renderArgs" ((PVar "env") (PCons (PTuple PWild (PVar "plan")) (PVar "plans")) (PCons (PVar "value") (PVar "values"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "shownArg") (EApp (EApp (EApp (EVar "renderShown") (EVar "env")) (EVar "plan")) (EVar "value"))) (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "renderArgs") (EVar "env")) (EVar "plans")) (EVar "values"))))
(DFunDef false "renderArgs" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "renderNamedFields" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyCon "GenPlan"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "renderNamedFields" ((PVar "env") (PVar "xs0") (PVar "values")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LString ""))) (clause ((PCons (PTuple (PCon "Some" (PVar "name")) (PVar "plan")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "values")) (arm (PCon "Some" (PVar "value")) () (EBlock (DoLet false false (PVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "renderPlanValue") (EVar "env")) (EVar "plan")) (EVar "value")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EVar "rendered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rendered"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "go") (EVar "rest")))) (ELit (LString ""))))))) (arm (PCon "None") () (EBinOp "++" (EVar "name") (ELit (LString " = <value>")))))) (clause ((PCons (PTuple (PCon "None") PWild) PWild)) (ELit (LString "<value>"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "carrierArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "carrierArgs" ((PVar "carrier")) (EApp (EApp (EVar "carrierArgsGo") (EListLit)) (EVar "carrier")))
(DTypeSig false "carrierArgsGo" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "carrierArgsGo" ((PVar "acc") (PCon "TyApp" (PVar "head") (PVar "arg"))) (EApp (EApp (EVar "carrierArgsGo") (EBinOp "::" (EVar "arg") (EVar "acc"))) (EVar "head")))
(DFunDef false "carrierArgsGo" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "displayCarrierPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "displayCarrierPlans" (PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "displayCarrierPlans" ((PVar "env") (PCons (PVar "ty") (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "planFor") (EVar "env")) (ELit (LString ""))) (ELit (LString "display"))) (EVar "ty")) (EApp (EApp (EVar "displayCarrierPlans") (EVar "env")) (EVar "rest"))) (arm (PTuple (PCon "Ok" (PVar "plan")) (PCon "Some" (PVar "plans"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "plan") (EVar "plans")))) (arm PWild () (EVar "None"))))
(DTypeSig true "hasProps" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool")))
(DFunDef false "hasProps" ((PVar "decls")) (EApp (EApp (EVar "anyDecl") (EVar "isProp")) (EVar "decls")))
(DTypeSig false "anyDecl" (TyFun (TyFun (TyCon "Decl") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "anyDecl" (PWild (PList)) (EVar "False"))
(DFunDef false "anyDecl" ((PVar "p") (PCons (PVar "d") (PVar "rest"))) (EBinOp "||" (EApp (EVar "p") (EVar "d")) (EApp (EApp (EVar "anyDecl") (EVar "p")) (EVar "rest"))))
