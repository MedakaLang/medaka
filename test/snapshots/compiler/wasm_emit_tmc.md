# META
source_lines=390
stages=DESUGAR,MARK
# SOURCE
-- Destination-passing loops: the locals, globals and cell links that a function whose
-- tail builds a constructor around its own call works with.

import backend.wasm_symbol_names as WN
import backend.trmc_analysis.{
  DispGroup(..), SelfRef(..), armBody, clauseBodyOf, ctorTailIsCons,
  FnHooks(..), ctorTailName, ctorTailSelfIdx, dispRootOf, dispSpineParts,
  TrmcSubject(..), isCtorTail, lastStmtExpr
}
import frontend.ast.{Pat(..), Route(..)}
import ir.core_ir.{CClause(..), CExpr(..)}
import support.util.{anyList, contains, joinWith, startsWith}
import backend.emit_support.{ftPrefix, isFallthroughSentinel}
import backend.wasm_emit_lines.{indent, symNameW, syntheticLocalName, userFnW}
import backend.wasm_emit_params.{WParam(..), wParamDecl, wParamId}
import backend.wasm_emit_prog.{Prog(..), canonFn, fnParamCountW, progFnMemberW}
import backend.wasm_emit_registry.{globalW, typeNameW}
import backend.wasm_emit_calls.{CallEndW(..), callFnW}
import backend.wasm_emit_ctors.{
  ctorArity, ctorOrdinal, ctorStructName, isCtor, syntheticCtorOrdinal
}

-- The jump a fall-through sentinel stands for.  `labelFallthrough` gives the sentinel of
-- a clause body the label of its clause's block, and leaving that block goes on to the
-- next clause.  One without a label is in no clause chain, where the typechecker proved
-- the match exhaustive.
export
ftSentinelInstrs : String -> List String
ftSentinelInstrs x =
  if startsWith ftPrefix x then
    ["br " ++ dropPrefix x ftPrefix]
  else
    ["unreachable"]

export
emitFtSentinel : String -> Option (List String)
emitFtSentinel x =
  if isFallthroughSentinel x then Some (ftSentinelInstrs x) else None

dropPrefix : String -> String -> String
dropPrefix s p = stringSlice (stringLength p) (stringLength s) s

-- A function whose self-calls all lie under a constructor in tail position is a loop that
-- builds its result front to back (`FnCtx.trmc`).  A leaf that conses makes a cell with
-- its recursive field open, puts it in the open field of the last one, and jumps back
-- with the self-call's arguments; so a list of any length takes one frame.
--
-- Its locals: the first cell, which is the result; the last cell, whose recursive field
-- the next leaf fills; whether no cell is built yet; and a temporary for the new cell and
-- for each argument, since an argument may read a parameter that another one replaces.
-- Where leaves build more than one constructor, one more says which the last cell is.
export
wTrmcHeadL : String
wTrmcHeadL = "\{syntheticLocalName WN.WTmcHead 0}"
export
wTrmcDestL : String
wTrmcDestL = "\{syntheticLocalName WN.WTmcDest 0}"
export
wTrmcFirstL : String
wTrmcFirstL = "\{syntheticLocalName WN.WTmcFirst 0}"
export
wTrmcTempL : Int -> String
wTrmcTempL k = syntheticLocalName WN.WTmcTemp k
export
wTrmcDctorL : String
wTrmcDctorL = "\{syntheticLocalName WN.WTmcDctor 0}"

-- the function a group-internal edge to member [f] calls: the inner function of the
-- root or of an entry (never its reset wrapper, which would restart the in-flight
-- destination), else the member fn itself.
export
wDispEdgeTarget : String -> String -> List String -> String -> String
wDispEdgeTarget root loopLbl entries f =
  if f == root then
    loopLbl
  else if contains f entries then
    wDispLoopName f
  else
    userFnW f

-- Whether a self-recursive loop's leaves lie below [e]: the wrapper arms of
-- `emitRefTailWrap`, which are the wrappers `trmc_analysis.trmcBodyOk` descends.
-- A self-call under a wrapper this left out would be a call and not a jump.
export
isWTrmcWrapper : CExpr -> Bool
isWTrmcWrapper (CLet _ _ _ _ | CLetGroup _ _) = True
isWTrmcWrapper e = isWDispWrapper e

-- Whether a dispatch group's leaves lie below [e]: the wrappers
-- `trmc_analysis.dispLeavesOk` descends.
export
isWDispWrapper : CExpr -> Bool
isWDispWrapper (CIf _ _ _) = True
isWDispWrapper (CLet False (PVar _ _ _) _ _) = True
isWDispWrapper (CLet False PWild _ _) = True
isWDispWrapper (CBlock _) = True
isWDispWrapper (CDecision _ _ _) = True
isWDispWrapper _ = False

-- The struct of a leaf's cell: the list's own for `h :: t`, which a constructor the
-- program calls `Cons` is not.  A function's leaves are all the one or all the other.
export
trmcCellStruct : Bool -> String -> String
trmcCellStruct True _ = "C_Cons"
trmcCellStruct False ctorName = ctorStructName ctorName

-- the ordinal in that cell
export
trmcCellOrdinal : Bool -> Prog -> String -> Int
trmcCellOrdinal True _ ctorName = syntheticCtorOrdinal ctorName
trmcCellOrdinal False prog ctorName = ctorOrdinal prog ctorName

export
wTrmcLinkParent : Prog ->
  Bool ->
  List (String, Int) ->
  List String ->
  List String
wTrmcLinkParent prog isBuiltinList [(ctorName, selfIdx)] valInstrs =
  wTrmcLinkOne prog isBuiltinList ctorName selfIdx valInstrs
wTrmcLinkParent prog isBuiltinList ctorSet valInstrs =
  wTrmcLinkChain prog isBuiltinList ctorSet 0 valInstrs

wTrmcLinkOne : Prog -> Bool -> String -> Int -> List String -> List String
wTrmcLinkOne prog isBuiltinList ctorName selfIdx valInstrs =
  let cellStruct = trmcCellStruct isBuiltinList ctorName
  [
      "local.get " ++ wTrmcDestL,
      "ref.cast (ref $" ++ typeNameW prog cellStruct ++ ")",
    ]
    ++ valInstrs
    ++ ["struct.set $\{typeNameW prog cellStruct} \{intToString (selfIdx + 1)}"]

wTrmcLinkChain : Prog ->
  Bool ->
  List (String, Int) ->
  Int ->
  List String ->
  List String
wTrmcLinkChain prog isBuiltinList xs0 k0 valInstrs = go xs0 k0
  where
    go [] _ = []
    go [(ctorName, selfIdx)] _ =
      wTrmcLinkOne prog isBuiltinList ctorName selfIdx valInstrs
    go ((ctorName, selfIdx) :: rest) k =
      [
          "local.get " ++ wTrmcDctorL,
          "i32.const " ++ intToString k,
          "i32.eq",
          "if",
        ]
        ++ indent (wTrmcLinkOne prog isBuiltinList ctorName selfIdx valInstrs)
        ++ ["else"]
        ++ indent (go rest (k + 1))
        ++ ["end"]

-- which constructor the last cell now is, where there is more than one
export
wTrmcRecordDctor : List (String, Int) -> String -> List String
wTrmcRecordDctor [_] _ = []
wTrmcRecordDctor ctorSet ctorName = [
  "i32.const " ++ intToString (wTrmcCtorIndex ctorSet ctorName 0),
  "local.set " ++ wTrmcDctorL,
]

wTrmcCtorIndex : List (String, Int) -> String -> Int -> Int
wTrmcCtorIndex [] ctorName _ =
  panic "`\{ctorName}` ends a list-building loop that does not know it"
wTrmcCtorIndex ((n, _) :: rest) ctorName k =
  if n == ctorName then k else wTrmcCtorIndex rest ctorName (k + 1)

-- the temporaries into the parameters
export
wTrmcStoreSlots : List String -> List CExpr -> Int -> List String
wTrmcStoreSlots pslots args base = wTrmcStoreGo pslots args base 0

wTrmcStoreGo : List String -> List CExpr -> Int -> Int -> List String
wTrmcStoreGo [] _ _ _ = []
wTrmcStoreGo _ [] _ _ = []
wTrmcStoreGo (p :: ps) (_ :: as_) base k =
  [
      "local.get " ++ wTrmcTempL (base + k),
      "ref.as_non_null",
      "local.set $" ++ p,
    ]
    ++ wTrmcStoreGo ps as_ base (k + 1)

export
clauseToPair : CClause -> (List Pat, CExpr)
clauseToPair (CClause pats body) = (pats, body)

-- The constructors of the function's leaves, each with the index of its recursive field,
-- in the order they are first met.  There is at least one, and the field is always the
-- last, so a constructor's name decides its index.
export
wTrmcCtorSet : Prog ->
  SelfRef ->
  Int ->
  List (List Pat, CExpr) ->
  List (String, Int)
wTrmcCtorSet prog self arity pairs =
  wTrmcDedupCtors
    (flatMap (pr => wTrmcCtorTailsOf prog self arity (snd pr)) pairs)
    []

wTrmcDedupCtors : List (String, Int) -> List String -> List (String, Int)
wTrmcDedupCtors [] _ = []
wTrmcDedupCtors ((n, i) :: rest) seen =
  -- Bound: `seen` holds the distinct constructor names of the tail leaves of one function's clauses.
  -- lint-disable-next-line rule-list-as-set
  if contains n seen then
    wTrmcDedupCtors rest seen
  else
    (n, i) :: wTrmcDedupCtors rest (n :: seen)

-- The (constructor, recursive field) of each leaf of `wTrmcCtorTailExprs`.
wTrmcCtorTailsOf : Prog -> SelfRef -> Int -> CExpr -> List (String, Int)
wTrmcCtorTailsOf prog self arity ex0 =
  map
    (ex => (ctorTailName ex, ctorTailSelfIdx ex))
    (wTrmcCtorTailExprs prog self arity ex0)

-- The cons and constructor leaves of [ex0] whose last field is the self-call:
-- the leaves `trmc_analysis.trmcBodyHasCons` finds one of, and the ones
-- `emitRefTail` reaches below the wrappers of `isWTrmcWrapper`.
wTrmcCtorTailExprs : Prog -> SelfRef -> Int -> CExpr -> List CExpr
wTrmcCtorTailExprs prog self arity ex0 = go ex0
  where
    go (CIf _ t f) = go t ++ go f
    go (CLet _ _ _ b) = go b
    go (CLetGroup _ b) = go b
    go (CBlock stmts) = match lastStmtExpr stmts
      Some ex => go ex
      None => []
    go (CDecision _ arms _) = flatMap (a => go (armBody a)) arms
    go ex =
      if isCtorTail
        (TrmcSubject (c => isCtor prog c) (c => ctorArity prog c) self arity)
        ex then
        [ex]
      else
        []

-- whether the function's leaves are `h :: t`
export
wTrmcBuildsBuiltinList : Prog -> SelfRef -> Int -> List CClause -> Bool
wTrmcBuildsBuiltinList prog self arity clauses =
  anyList
    ctorTailIsCons
    (flatMap (c => wTrmcCtorTailExprs prog self arity (clauseBodyOf c)) clauses)

-- A dispatch group is a set of functions that call one another in tail position and cons
-- onto each other's results: a lexer whose loop calls the scanner of a word, which
-- answers its token consed onto the loop's result.  None is a loop of its own, and as plain functions they take a frame
-- a token.  The plan finds the groups (`EmitPlan.dispGroups`).
--
-- The group's destination is in globals.  A member's leaf that conses onto a call of a
-- member builds its cells with an open tail, links them into the last cell, and calls the
-- member as a tail call; a leaf that only calls a member just calls it; any other closes
-- the last cell and answers the first.
--
-- The root, and every member something outside the group calls, is two functions: the
-- one of its own name starts a list and calls the inner one, which goes on with the list
-- there is.  Calls between members go to the inner ones.

-- The destination of a dispatch group: its first cell, the cell whose tail is still to be
-- filled, and whether no cell is built yet.  Each root has its own three, since a member
-- may call another group's root while its own list is unfinished.
export
wDispHeadL : String -> String
wDispHeadL root = "$" ++ WN.wasmName (WN.WDispatchHead root)
export
wDispDestL : String -> String
wDispDestL root = "$" ++ WN.wasmName (WN.WDispatchDest root)
export
wDispFirstL : String -> String
wDispFirstL root = "$" ++ WN.wasmName (WN.WDispatchFirst root)

-- the inner function of a root or an entry
export
wDispLoopName : String -> String
wDispLoopName root = WN.wasmName (WN.WGenerated WN.WDispatch root 0)

-- the names of the globals `wDispGlobalLines` declares, without their `$`
export
wDispGlobalNames : DispGroup -> List String
wDispGlobalNames grp =
  let root = dispRootOf grp
  map symNameW [wDispHeadL root, wDispDestL root, wDispFirstL root]

export
wDispGlobalLines : DispGroup -> List String
wDispGlobalLines grp =
  let root = dispRootOf grp
  [
    "  (global " ++ wDispHeadL root ++ " (mut (ref null eq)) (ref.null eq))",
    "  (global " ++ wDispDestL root ++ " (mut (ref null eq)) (ref.null eq))",
    "  (global " ++ wDispFirstL root ++ " (mut i32) (i32.const 1))",
  ]

-- `dispSpineParts` over the functions of [prog], as the plan used it to find the groups
export
wDispSpineParts : Prog ->
  (String -> Bool) ->
  CExpr ->
  Option (List CExpr, String, List Route, List CExpr)
wDispSpineParts prog = dispSpineParts (progFnHooks prog)

export
progFnHooks : Prog -> FnHooks
progFnHooks prog = FnHooks {
  canonical = canonFn prog,
  isFn = progFnMemberW prog,
  arityOf = fnParamCountW prog,
}

export
wDispIsRoot : DispGroup -> String -> Bool
wDispIsRoot grp name = dispRootOf grp == name

-- The comment that marks a function emitted as a loop or in a group, spelled alike by
-- both backends: `test/tmc_census.sh` compares the two sets.
export
wTmcMarker : String -> String -> String
wTmcMarker sym mode =
  let name =
    if startsWith "f.impl." sym then
      "impl." ++ dropPrefix sym "f.impl."
    else if startsWith "f.default." sym then
      "default." ++ dropPrefix sym "f.default."
    else
      sym
  "  ;; tmc: \{name} \{mode}"

-- The function [name] of a root or an entry as everything outside the group calls it.  It
-- saves the group's destination, empties it, calls the inner function, and puts the
-- destination back, so a member that comes back in through a function value (which the
-- plan does not see) builds a list of its own.  The call is no tail call, since the
-- destination is put back after it.
export
wDispResetWrapper : Prog ->
  String ->
  String ->
  String ->
  List WParam ->
  Int ->
  List String
wDispResetWrapper prog root name loopName params arity =
  let sig =
    "  (func $\{userFnW name}\{joinWith "" (map wParamDecl params)} (result (ref eq))"
  let locals = [
    "(local \{syntheticLocalName WN.WDispSavedHead 0} (ref null eq))",
    "(local \{syntheticLocalName WN.WDispSavedDest 0} (ref null eq))",
    "(local \{syntheticLocalName WN.WDispSavedFirst 0} i32)",
    "(local \{syntheticLocalName WN.WDispResult 0} (ref eq))",
  ]
  let get = g => globalW prog "global.get" g
  let set = g => globalW prog "global.set" g
  let save = [
    get (wDispHeadL root),
    "local.set \{syntheticLocalName WN.WDispSavedHead 0}",
    get (wDispDestL root),
    "local.set \{syntheticLocalName WN.WDispSavedDest 0}",
    get (wDispFirstL root),
    "local.set \{syntheticLocalName WN.WDispSavedFirst 0}",
  ]
  let reset = [
    "i32.const 1",
    set (wDispFirstL root),
    "ref.null eq",
    set (wDispHeadL root),
    "ref.null eq",
    set (wDispDestL root),
  ]
  let forward =
    flatMap (p => ["local.get $" ++ wParamId p]) params
      ++ [
        callFnW prog CallValueW loopName arity,
        "local.set \{syntheticLocalName WN.WDispResult 0}",
      ]
  let restore = [
    "local.get \{syntheticLocalName WN.WDispSavedHead 0}",
    set (wDispHeadL root),
    "local.get \{syntheticLocalName WN.WDispSavedDest 0}",
    set (wDispDestL root),
    "local.get \{syntheticLocalName WN.WDispSavedFirst 0}",
    set (wDispFirstL root),
    "local.get \{syntheticLocalName WN.WDispResult 0}",
  ]
  [sig] ++ indent (locals ++ save ++ reset ++ forward ++ restore) ++ ["  )"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true) (mem "SelfRef" true) (mem "armBody" false) (mem "clauseBodyOf" false) (mem "ctorTailIsCons" false) (mem "FnHooks" true) (mem "ctorTailName" false) (mem "ctorTailSelfIdx" false) (mem "dispRootOf" false) (mem "dispSpineParts" false) (mem "TrmcSubject" true) (mem "isCtorTail" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CExpr" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "ftPrefix" false) (mem "isFallthroughSentinel" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "symNameW" false) (mem "syntheticLocalName" false) (mem "userFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamDecl" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "canonFn" false) (mem "fnParamCountW" false) (mem "progFnMemberW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "isCtor" false) (mem "syntheticCtorOrdinal" false))))
(DTypeSig true "ftSentinelInstrs" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ftSentinelInstrs" ((PVar "x")) (EIf (EApp (EApp (EVar "startsWith") (EVar "ftPrefix")) (EVar "x")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "dropPrefix") (EVar "x")) (EVar "ftPrefix")))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "emitFtSentinel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitFtSentinel" ((PVar "x")) (EIf (EApp (EVar "isFallthroughSentinel") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "ftSentinelInstrs") (EVar "x"))) (EVar "None")))
(DTypeSig false "dropPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "s") (PVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "p"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "wTrmcHeadL" (TyCon "String"))
(DFunDef false "wTrmcHeadL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcHead")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcDestL" (TyCon "String"))
(DFunDef false "wTrmcDestL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcDest")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcFirstL" (TyCon "String"))
(DFunDef false "wTrmcFirstL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcFirst")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcTempL" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wTrmcTempL" ((PVar "k")) (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcTemp")) (EVar "k")))
(DTypeSig true "wTrmcDctorL" (TyCon "String"))
(DFunDef false "wTrmcDctorL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcDctor")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wDispEdgeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "wDispEdgeTarget" ((PVar "root") (PVar "loopLbl") (PVar "entries") (PVar "f")) (EIf (EBinOp "==" (EVar "f") (EVar "root")) (EVar "loopLbl") (EIf (EApp (EApp (EVar "contains") (EVar "f")) (EVar "entries")) (EApp (EVar "wDispLoopName") (EVar "f")) (EApp (EVar "userFnW") (EVar "f")))))
(DTypeSig true "isWTrmcWrapper" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isWTrmcWrapper" ((POr (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "isWTrmcWrapper" ((PVar "e")) (EApp (EVar "isWDispWrapper") (EVar "e")))
(DTypeSig true "isWDispWrapper" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isWDispWrapper" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CLet" (PCon "False") (PCon "PWild") PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" (PWild) (EVar "False"))
(DTypeSig true "trmcCellStruct" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "trmcCellStruct" ((PCon "True") PWild) (ELit (LString "C_Cons")))
(DFunDef false "trmcCellStruct" ((PCon "False") (PVar "ctorName")) (EApp (EVar "ctorStructName") (EVar "ctorName")))
(DTypeSig true "trmcCellOrdinal" (TyFun (TyCon "Bool") (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int")))))
(DFunDef false "trmcCellOrdinal" ((PCon "True") PWild (PVar "ctorName")) (EApp (EVar "syntheticCtorOrdinal") (EVar "ctorName")))
(DFunDef false "trmcCellOrdinal" ((PCon "False") (PVar "prog") (PVar "ctorName")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctorName")))
(DTypeSig true "wTrmcLinkParent" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcLinkParent" ((PVar "prog") (PVar "isBuiltinList") (PList (PTuple (PVar "ctorName") (PVar "selfIdx"))) (PVar "valInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs")))
(DFunDef false "wTrmcLinkParent" ((PVar "prog") (PVar "isBuiltinList") (PVar "ctorSet") (PVar "valInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkChain") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (ELit (LInt 0))) (EVar "valInstrs")))
(DTypeSig false "wTrmcLinkOne" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcLinkOne" ((PVar "prog") (PVar "isBuiltinList") (PVar "ctorName") (PVar "selfIdx") (PVar "valInstrs")) (EBlock (DoLet false false (PVar "cellStruct") (EApp (EApp (EVar "trmcCellStruct") (EVar "isBuiltinList")) (EVar "ctorName"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcDestL")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")")))) (EVar "valInstrs")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "selfIdx") (ELit (LInt 1)))))) (ELit (LString ""))))))))
(DTypeSig false "wTrmcLinkChain" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcLinkChain" ((PVar "prog") (PVar "isBuiltinList") (PVar "xs0") (PVar "k0") (PVar "valInstrs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PList (PTuple (PVar "ctorName") (PVar "selfIdx"))) PWild) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs"))) (clause ((PCons (PTuple (PVar "ctorName") (PVar "selfIdx")) (PVar "rest")) (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcDctorL")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "k"))) (ELit (LString "i32.eq")) (ELit (LString "if"))) (EApp (EVar "indent") (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EListLit (ELit (LString "end"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0"))))
(DTypeSig true "wTrmcRecordDctor" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wTrmcRecordDctor" ((PList PWild) PWild) (EListLit))
(DFunDef false "wTrmcRecordDctor" ((PVar "ctorSet") (PVar "ctorName")) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "wTrmcCtorIndex") (EVar "ctorSet")) (EVar "ctorName")) (ELit (LInt 0))))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcDctorL"))))
(DTypeSig false "wTrmcCtorIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wTrmcCtorIndex" ((PList) (PVar "ctorName") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ctorName"))) (ELit (LString "` ends a list-building loop that does not know it")))))
(DFunDef false "wTrmcCtorIndex" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "ctorName") (PVar "k")) (EIf (EBinOp "==" (EVar "n") (EVar "ctorName")) (EVar "k") (EApp (EApp (EApp (EVar "wTrmcCtorIndex") (EVar "rest")) (EVar "ctorName")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig true "wTrmcStoreSlots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wTrmcStoreSlots" ((PVar "pslots") (PVar "args") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "wTrmcStoreGo") (EVar "pslots")) (EVar "args")) (EVar "base")) (ELit (LInt 0))))
(DTypeSig false "wTrmcStoreGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcStoreGo" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "wTrmcStoreGo" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "wTrmcStoreGo" ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "as_")) (PVar "base") (PVar "k")) (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (EBinOp "+" (EVar "base") (EVar "k")))) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EVar "p"))) (EApp (EApp (EApp (EApp (EVar "wTrmcStoreGo") (EVar "ps")) (EVar "as_")) (EVar "base")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig true "clauseToPair" (TyFun (TyCon "CClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "clauseToPair" ((PCon "CClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "wTrmcCtorSet" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "wTrmcCtorSet" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "pairs")) (EApp (EApp (EVar "wTrmcDedupCtors") (EApp (EApp (EVar "flatMap") (ELam ((PVar "pr")) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailsOf") (EVar "prog")) (EVar "self")) (EVar "arity")) (EApp (EVar "snd") (EVar "pr"))))) (EVar "pairs"))) (EListLit)))
(DTypeSig false "wTrmcDedupCtors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "wTrmcDedupCtors" ((PList) PWild) (EListLit))
(DFunDef false "wTrmcDedupCtors" ((PCons (PTuple (PVar "n") (PVar "i")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "wTrmcDedupCtors") (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "n") (EVar "i")) (EApp (EApp (EVar "wTrmcDedupCtors") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen"))))))
(DTypeSig false "wTrmcCtorTailsOf" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "wTrmcCtorTailsOf" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "ex0")) (EApp (EApp (EVar "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "ctorTailName") (EVar "ex")) (EApp (EVar "ctorTailSelfIdx") (EVar "ex"))))) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailExprs") (EVar "prog")) (EVar "self")) (EVar "arity")) (EVar "ex0"))))
(DTypeSig false "wTrmcCtorTailExprs" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "wTrmcCtorTailExprs" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EVar "go") (EVar "ex"))) (arm (PCon "None") () (EListLit)))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EVar "go") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))) (clause ((PVar "ex")) (EIf (EApp (EApp (EVar "isCtorTail") (EApp (EApp (EApp (EApp (EVar "TrmcSubject") (ELam ((PVar "c")) (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "c")))) (ELam ((PVar "c")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")))) (EVar "self")) (EVar "arity"))) (EVar "ex")) (EListLit (EVar "ex")) (EListLit))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "wTrmcBuildsBuiltinList" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))))
(DFunDef false "wTrmcBuildsBuiltinList" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "clauses")) (EApp (EApp (EVar "anyList") (EVar "ctorTailIsCons")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailExprs") (EVar "prog")) (EVar "self")) (EVar "arity")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))))
(DTypeSig true "wDispHeadL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispHeadL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchHead") (EVar "root")))))
(DTypeSig true "wDispDestL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispDestL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchDest") (EVar "root")))))
(DTypeSig true "wDispFirstL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispFirstL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchFirst") (EVar "root")))))
(DTypeSig true "wDispLoopName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispLoopName" ((PVar "root")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WDispatch")) (EVar "root")) (ELit (LInt 0)))))
(DTypeSig true "wDispGlobalNames" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wDispGlobalNames" ((PVar "grp")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoExpr (EApp (EApp (EVar "map") (EVar "symNameW")) (EListLit (EApp (EVar "wDispHeadL") (EVar "root")) (EApp (EVar "wDispDestL") (EVar "root")) (EApp (EVar "wDispFirstL") (EVar "root")))))))
(DTypeSig true "wDispGlobalLines" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wDispGlobalLines" ((PVar "grp")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispDestL") (EVar "root"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString " (mut i32) (i32.const 1))")))))))
(DTypeSig true "wDispSpineParts" (TyFun (TyCon "Prog") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "wDispSpineParts" ((PVar "prog")) (EApp (EVar "dispSpineParts") (EApp (EVar "progFnHooks") (EVar "prog"))))
(DTypeSig true "progFnHooks" (TyFun (TyCon "Prog") (TyCon "FnHooks")))
(DFunDef false "progFnHooks" ((PVar "prog")) (ERecordCreate "FnHooks" ((fa "canonical" (EApp (EVar "canonFn") (EVar "prog"))) (fa "isFn" (EApp (EVar "progFnMemberW") (EVar "prog"))) (fa "arityOf" (EApp (EVar "fnParamCountW") (EVar "prog"))))))
(DTypeSig true "wDispIsRoot" (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wDispIsRoot" ((PVar "grp") (PVar "name")) (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")))
(DTypeSig true "wTmcMarker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wTmcMarker" ((PVar "sym") (PVar "mode")) (EBlock (DoLet false false (PVar "name") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "f.impl."))) (EVar "sym")) (EBinOp "++" (ELit (LString "impl.")) (EApp (EApp (EVar "dropPrefix") (EVar "sym")) (ELit (LString "f.impl.")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "f.default."))) (EVar "sym")) (EBinOp "++" (ELit (LString "default.")) (EApp (EApp (EVar "dropPrefix") (EVar "sym")) (ELit (LString "f.default.")))) (EVar "sym")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ;; tmc: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString ""))))))
(DTypeSig true "wDispResetWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "wDispResetWrapper" ((PVar "prog") (PVar "root") (PVar "name") (PVar "loopName") (PVar "params") (PVar "arity")) (EBlock (DoLet false false (PVar "sig") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "userFnW") (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "wParamDecl")) (EVar "params"))))) (ELit (LString " (result (ref eq))")))) (DoLet false false (PVar "locals") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))))) (DoLet false false (PVar "get") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g")))) (DoLet false false (PVar "set") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "g")))) (DoLet false false (PVar "save") (EListLit (EApp (EVar "get") (EApp (EVar "wDispHeadL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "get") (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "get") (EApp (EVar "wDispFirstL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString ""))))) (DoLet false false (PVar "reset") (EListLit (ELit (LString "i32.const 1")) (EApp (EVar "set") (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "ref.null eq")) (EApp (EVar "set") (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "ref.null eq")) (EApp (EVar "set") (EApp (EVar "wDispDestL") (EVar "root"))))) (DoLet false false (PVar "forward") (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "p")))))) (EVar "params")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "loopName")) (EVar "arity")) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString "")))))) (DoLet false false (PVar "restore") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispHeadL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispFirstL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EVar "sig")) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "locals") (EVar "save")) (EVar "reset")) (EVar "forward")) (EVar "restore")))) (EListLit (ELit (LString "  )")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true) (mem "SelfRef" true) (mem "armBody" false) (mem "clauseBodyOf" false) (mem "ctorTailIsCons" false) (mem "FnHooks" true) (mem "ctorTailName" false) (mem "ctorTailSelfIdx" false) (mem "dispRootOf" false) (mem "dispSpineParts" false) (mem "TrmcSubject" true) (mem "isCtorTail" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CExpr" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "ftPrefix" false) (mem "isFallthroughSentinel" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "symNameW" false) (mem "syntheticLocalName" false) (mem "userFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamDecl" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "canonFn" false) (mem "fnParamCountW" false) (mem "progFnMemberW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "isCtor" false) (mem "syntheticCtorOrdinal" false))))
(DTypeSig true "ftSentinelInstrs" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ftSentinelInstrs" ((PVar "x")) (EIf (EApp (EApp (EVar "startsWith") (EVar "ftPrefix")) (EVar "x")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "dropPrefix") (EVar "x")) (EVar "ftPrefix")))) (EListLit (ELit (LString "unreachable")))))
(DTypeSig true "emitFtSentinel" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitFtSentinel" ((PVar "x")) (EIf (EApp (EVar "isFallthroughSentinel") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "ftSentinelInstrs") (EVar "x"))) (EVar "None")))
(DTypeSig false "dropPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "s") (PVar "p")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "p"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "wTrmcHeadL" (TyCon "String"))
(DFunDef false "wTrmcHeadL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcHead")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcDestL" (TyCon "String"))
(DFunDef false "wTrmcDestL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcDest")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcFirstL" (TyCon "String"))
(DFunDef false "wTrmcFirstL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcFirst")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wTrmcTempL" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wTrmcTempL" ((PVar "k")) (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcTemp")) (EVar "k")))
(DTypeSig true "wTrmcDctorL" (TyCon "String"))
(DFunDef false "wTrmcDctorL" () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WTmcDctor")) (ELit (LInt 0))))) (ELit (LString ""))))
(DTypeSig true "wDispEdgeTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "wDispEdgeTarget" ((PVar "root") (PVar "loopLbl") (PVar "entries") (PVar "f")) (EIf (EBinOp "==" (EVar "f") (EVar "root")) (EVar "loopLbl") (EIf (EApp (EApp (EVar "contains") (EVar "f")) (EVar "entries")) (EApp (EVar "wDispLoopName") (EVar "f")) (EApp (EVar "userFnW") (EVar "f")))))
(DTypeSig true "isWTrmcWrapper" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isWTrmcWrapper" ((POr (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild))) (EVar "True"))
(DFunDef false "isWTrmcWrapper" ((PVar "e")) (EApp (EVar "isWDispWrapper") (EVar "e")))
(DTypeSig true "isWDispWrapper" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isWDispWrapper" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CLet" (PCon "False") (PCon "PVar" PWild PWild PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CLet" (PCon "False") (PCon "PWild") PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CBlock" PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isWDispWrapper" (PWild) (EVar "False"))
(DTypeSig true "trmcCellStruct" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "trmcCellStruct" ((PCon "True") PWild) (ELit (LString "C_Cons")))
(DFunDef false "trmcCellStruct" ((PCon "False") (PVar "ctorName")) (EApp (EVar "ctorStructName") (EVar "ctorName")))
(DTypeSig true "trmcCellOrdinal" (TyFun (TyCon "Bool") (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int")))))
(DFunDef false "trmcCellOrdinal" ((PCon "True") PWild (PVar "ctorName")) (EApp (EVar "syntheticCtorOrdinal") (EVar "ctorName")))
(DFunDef false "trmcCellOrdinal" ((PCon "False") (PVar "prog") (PVar "ctorName")) (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctorName")))
(DTypeSig true "wTrmcLinkParent" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcLinkParent" ((PVar "prog") (PVar "isBuiltinList") (PList (PTuple (PVar "ctorName") (PVar "selfIdx"))) (PVar "valInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs")))
(DFunDef false "wTrmcLinkParent" ((PVar "prog") (PVar "isBuiltinList") (PVar "ctorSet") (PVar "valInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkChain") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (ELit (LInt 0))) (EVar "valInstrs")))
(DTypeSig false "wTrmcLinkOne" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcLinkOne" ((PVar "prog") (PVar "isBuiltinList") (PVar "ctorName") (PVar "selfIdx") (PVar "valInstrs")) (EBlock (DoLet false false (PVar "cellStruct") (EApp (EApp (EVar "trmcCellStruct") (EVar "isBuiltinList")) (EVar "ctorName"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcDestL")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")")))) (EVar "valInstrs")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "selfIdx") (ELit (LInt 1)))))) (ELit (LString ""))))))))
(DTypeSig false "wTrmcLinkChain" (TyFun (TyCon "Prog") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcLinkChain" ((PVar "prog") (PVar "isBuiltinList") (PVar "xs0") (PVar "k0") (PVar "valInstrs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PList (PTuple (PVar "ctorName") (PVar "selfIdx"))) PWild) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs"))) (clause ((PCons (PTuple (PVar "ctorName") (PVar "selfIdx")) (PVar "rest")) (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcDctorL")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "k"))) (ELit (LString "i32.eq")) (ELit (LString "if"))) (EApp (EVar "indent") (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcLinkOne") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorName")) (EVar "selfIdx")) (EVar "valInstrs")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EListLit (ELit (LString "end"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0"))))
(DTypeSig true "wTrmcRecordDctor" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "wTrmcRecordDctor" ((PList PWild) PWild) (EListLit))
(DFunDef false "wTrmcRecordDctor" ((PVar "ctorSet") (PVar "ctorName")) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "wTrmcCtorIndex") (EVar "ctorSet")) (EVar "ctorName")) (ELit (LInt 0))))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcDctorL"))))
(DTypeSig false "wTrmcCtorIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wTrmcCtorIndex" ((PList) (PVar "ctorName") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ctorName"))) (ELit (LString "` ends a list-building loop that does not know it")))))
(DFunDef false "wTrmcCtorIndex" ((PCons (PTuple (PVar "n") PWild) (PVar "rest")) (PVar "ctorName") (PVar "k")) (EIf (EBinOp "==" (EVar "n") (EVar "ctorName")) (EVar "k") (EApp (EApp (EApp (EVar "wTrmcCtorIndex") (EVar "rest")) (EVar "ctorName")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig true "wTrmcStoreSlots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wTrmcStoreSlots" ((PVar "pslots") (PVar "args") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "wTrmcStoreGo") (EVar "pslots")) (EVar "args")) (EVar "base")) (ELit (LInt 0))))
(DTypeSig false "wTrmcStoreGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcStoreGo" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "wTrmcStoreGo" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "wTrmcStoreGo" ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "as_")) (PVar "base") (PVar "k")) (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (EBinOp "+" (EVar "base") (EVar "k")))) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.set $")) (EVar "p"))) (EApp (EApp (EApp (EApp (EVar "wTrmcStoreGo") (EVar "ps")) (EVar "as_")) (EVar "base")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig true "clauseToPair" (TyFun (TyCon "CClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "clauseToPair" ((PCon "CClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "wTrmcCtorSet" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "wTrmcCtorSet" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "pairs")) (EApp (EApp (EVar "wTrmcDedupCtors") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "pr")) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailsOf") (EVar "prog")) (EVar "self")) (EVar "arity")) (EApp (EVar "snd") (EVar "pr"))))) (EVar "pairs"))) (EListLit)))
(DTypeSig false "wTrmcDedupCtors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "wTrmcDedupCtors" ((PList) PWild) (EListLit))
(DFunDef false "wTrmcDedupCtors" ((PCons (PTuple (PVar "n") (PVar "i")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "seen")) (EApp (EApp (EVar "wTrmcDedupCtors") (EVar "rest")) (EVar "seen")) (EBinOp "::" (ETuple (EVar "n") (EVar "i")) (EApp (EApp (EVar "wTrmcDedupCtors") (EVar "rest")) (EBinOp "::" (EVar "n") (EVar "seen"))))))
(DTypeSig false "wTrmcCtorTailsOf" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))))
(DFunDef false "wTrmcCtorTailsOf" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "ex0")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ex")) (ETuple (EApp (EVar "ctorTailName") (EVar "ex")) (EApp (EVar "ctorTailSelfIdx") (EVar "ex"))))) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailExprs") (EVar "prog")) (EVar "self")) (EVar "arity")) (EVar "ex0"))))
(DTypeSig false "wTrmcCtorTailExprs" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))))
(DFunDef false "wTrmcCtorTailExprs" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CIf" PWild (PVar "t") (PVar "f"))) (EBinOp "++" (EApp (EVar "go") (EVar "t")) (EApp (EVar "go") (EVar "f")))) (clause ((PCon "CLet" PWild PWild PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "go") (EVar "b"))) (clause ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "ex")) () (EApp (EVar "go") (EVar "ex"))) (arm (PCon "None") () (EListLit)))) (clause ((PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EVar "go") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))) (clause ((PVar "ex")) (EIf (EApp (EApp (EVar "isCtorTail") (EApp (EApp (EApp (EApp (EVar "TrmcSubject") (ELam ((PVar "c")) (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "c")))) (ELam ((PVar "c")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")))) (EVar "self")) (EVar "arity"))) (EVar "ex")) (EListLit (EVar "ex")) (EListLit))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig true "wTrmcBuildsBuiltinList" (TyFun (TyCon "Prog") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool"))))))
(DFunDef false "wTrmcBuildsBuiltinList" ((PVar "prog") (PVar "self") (PVar "arity") (PVar "clauses")) (EApp (EApp (EVar "anyList") (EVar "ctorTailIsCons")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "wTrmcCtorTailExprs") (EVar "prog")) (EVar "self")) (EVar "arity")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))))
(DTypeSig true "wDispHeadL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispHeadL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchHead") (EVar "root")))))
(DTypeSig true "wDispDestL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispDestL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchDest") (EVar "root")))))
(DTypeSig true "wDispFirstL" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispFirstL" ((PVar "root")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WDispatchFirst") (EVar "root")))))
(DTypeSig true "wDispLoopName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wDispLoopName" ((PVar "root")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WDispatch")) (EVar "root")) (ELit (LInt 0)))))
(DTypeSig true "wDispGlobalNames" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wDispGlobalNames" ((PVar "grp")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "symNameW")) (EListLit (EApp (EVar "wDispHeadL") (EVar "root")) (EApp (EVar "wDispDestL") (EVar "root")) (EApp (EVar "wDispFirstL") (EVar "root")))))))
(DTypeSig true "wDispGlobalLines" (TyFun (TyCon "DispGroup") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "wDispGlobalLines" ((PVar "grp")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispDestL") (EVar "root"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global ")) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString " (mut i32) (i32.const 1))")))))))
(DTypeSig true "wDispSpineParts" (TyFun (TyCon "Prog") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "CExpr"))))))))
(DFunDef false "wDispSpineParts" ((PVar "prog")) (EApp (EVar "dispSpineParts") (EApp (EVar "progFnHooks") (EVar "prog"))))
(DTypeSig true "progFnHooks" (TyFun (TyCon "Prog") (TyCon "FnHooks")))
(DFunDef false "progFnHooks" ((PVar "prog")) (ERecordCreate "FnHooks" ((fa "canonical" (EApp (EVar "canonFn") (EVar "prog"))) (fa "isFn" (EApp (EVar "progFnMemberW") (EVar "prog"))) (fa "arityOf" (EApp (EVar "fnParamCountW") (EVar "prog"))))))
(DTypeSig true "wDispIsRoot" (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "wDispIsRoot" ((PVar "grp") (PVar "name")) (EBinOp "==" (EApp (EVar "dispRootOf") (EVar "grp")) (EVar "name")))
(DTypeSig true "wTmcMarker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "wTmcMarker" ((PVar "sym") (PVar "mode")) (EBlock (DoLet false false (PVar "name") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "f.impl."))) (EVar "sym")) (EBinOp "++" (ELit (LString "impl.")) (EApp (EApp (EVar "dropPrefix") (EVar "sym")) (ELit (LString "f.impl.")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "f.default."))) (EVar "sym")) (EBinOp "++" (ELit (LString "default.")) (EApp (EApp (EVar "dropPrefix") (EVar "sym")) (ELit (LString "f.default.")))) (EVar "sym")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ;; tmc: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString ""))))))
(DTypeSig true "wDispResetWrapper" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "wDispResetWrapper" ((PVar "prog") (PVar "root") (PVar "name") (PVar "loopName") (PVar "params") (PVar "arity")) (EBlock (DoLet false false (PVar "sig") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "userFnW") (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "wParamDecl")) (EVar "params"))))) (ELit (LString " (result (ref eq))")))) (DoLet false false (PVar "locals") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))))) (DoLet false false (PVar "get") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EVar "g")))) (DoLet false false (PVar "set") (ELam ((PVar "g")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EVar "g")))) (DoLet false false (PVar "save") (EListLit (EApp (EVar "get") (EApp (EVar "wDispHeadL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "get") (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "get") (EApp (EVar "wDispFirstL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString ""))))) (DoLet false false (PVar "reset") (EListLit (ELit (LString "i32.const 1")) (EApp (EVar "set") (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "ref.null eq")) (EApp (EVar "set") (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "ref.null eq")) (EApp (EVar "set") (EApp (EVar "wDispDestL") (EVar "root"))))) (DoLet false false (PVar "forward") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "wParamId") (EVar "p")))))) (EVar "params")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "loopName")) (EVar "arity")) (EBinOp "++" (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString "")))))) (DoLet false false (PVar "restore") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedHead")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispHeadL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedDest")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispSavedFirst")) (ELit (LInt 0))))) (ELit (LString ""))) (EApp (EVar "set") (EApp (EVar "wDispFirstL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WDispResult")) (ELit (LInt 0))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EVar "sig")) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "locals") (EVar "save")) (EVar "reset")) (EVar "forward")) (EVar "restore")))) (EListLit (ELit (LString "  )")))))))
