# META
source_lines=3325
stages=DESUGAR,MARK
# SOURCE
import backend.package_identity.{sitePackable}
import backend.wasm_symbols.{WasmSymbol(..)}
import backend.wasm_closures.{
  ClosureReach(..), ClosureUse(..), appliesArray, ascending, closureReach,
  closureTypes, everyClosureUse, isDirectArity, partialCodes, partialCounts,
  slotTypeName
}
import backend.wasm_fn_values.{fnValueUses}
import ir.constructor_facts.{
  ConstructorFacts, declaredCtorArity, declaredRuntimeType
}
import frontend.runtime_constructors.{
  RuntimeOwner(..), namedRuntimeCtor, runtimeCtorFact
}
import backend.wasm_symbol_names as WN
import support.symbol_encoding.{encodePair}
import frontend.ast.{
  Lit(..), Pat(..), Addr(..), BinderId(..), Loc(..), noDeclLoc,
  isTaggedFixedHead
}
import ir.core_ir.{
  CProgram(..), DeclFacts(..), EntryFact(..), CBind(..), CClause(..), CExpr(..),
  CField(..), CGuard(..), CImplEntry(..), CImplBody(..), CStmt(..), CArm(..),
  CHead(..), CTree(..), CTBranch(..), CallSite(..), CallMode(..), FailSite(..),
  litRuntimeType, ifaceMethodArityKey, MethodResultFact(..), isRuntimeBoundHead
}
import ir.extern_types.{ExternDeclFact(..)}
import ir.extern_lower.{externRuntimeKey}
import backend.extern_requirements.{
  ExternRequirements, RequirementBinding(..), requirementHostRows,
  requirementFacts
}
import backend.extern_catalog.{
  WasmUse(..), WasmFamily(..), Disposition(..), wasmUses, wasmHostKeys,
  wasmTupleArities, wasmFamily, isWasmExternFamily, fileBoundHostKeys
}
import backend.trmc_analysis.{
  TrmcVerdicts, DispGroup, bindName, clauseBodyOf, armBody, flattenApp
}
import backend.emit_support.{appParts, isExactCall}
import ir.core_walk as CW
import types.runtime_types.{BinderRow(..), RuntimeType(..), binderOrdinal}
import types.private_mangle.{injectiveIdent}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omKeys, omFromNames,
  omFromPairs, omRestrict
}
import support.util.{
  reverseL, filterList, listLen, contains, startsWith, isEmptyL, isNonEmptyL,
  anyList, lookupAssoc, joinWith, lenKey, fallthroughName
}

-- A reached user extern's `js` binding (docs/spec/WASM-SEMANTICS.md section
-- 3.1): its Medaka name, the JS name it binds, and its declared parameter and
-- result heads (`Array` is `Array Int`).
public export data JsImport = JsImport {
  medakaName : String,
  jsName : String,
  params : List String,
  result : String,
} deriving (Eq, Debug)

-- One walk of every binding and impl body (`wasmDemandOf`).  `uses` holds, once
-- each, the catalog demands (`wasmUses`) of every runtime extern the program
-- names and the demands its literals, collection forms and `++`/`::` make.
-- `refBox` is a `Ref` cell, `divGuard` a `/` or `%`, and `tupleArities` the
-- distinct tuple arities, first seen first.  A name demands what its extern
-- does only where the emitter would lower it as that extern (`DemandScope`), so a
-- binder that shares an extern's name demands nothing.
public export data WasmDemand = WasmDemand {
  uses : List WasmUse,
  refBox : Bool,
  divGuard : Bool,
  tupleArities : List Int,
} deriving (Eq, Debug)

-- ── the wasm demand walk ────────────────────────────────────────────────────

-- the walk's state: the demand so far, newest first, and the host keys and `js`
-- imports seen
data DemandAcc = DemandAcc {
  seenUses : List WasmUse,
  seenKeys : OrdMap Unit,
  seenJs : OrdMap JsImport,
  seenRefBox : Bool,
  seenDivGuard : Bool,
  seenArities : List Int,
}

-- What a bare name denotes where the walk meets it, resolved in the order the
-- wasm emitter resolves it (`emitAppRef`, `emitTailCallW`, `emitVarRefPlain`).
-- A binder in scope is a local, whatever else shares its name.  Otherwise a
-- value reference is a top-level binding of that name, or the `core__`
-- function a bare prelude name stands for, before it is an extern; an applied
-- name is an extern before it is a top-level function, unless only its
-- `core__` function exists.  `topFns` and `topVals` partition the top-level
-- bindings other than `main` as the emitter's own indexes do.  An extern is a
-- user extern with a `js` binding (`jsBinds`: name -> (JS name, heads)) before
-- it is a catalog extern, as in the emitter.
data DemandScope = DemandScope {
  locals : OrdMap Unit,
  topFns : OrdMap Unit,
  topVals : OrdMap Unit,
  jsBinds : OrdMap (String, (List String, String)),
  externFacts : OrdMap ExternDeclFact,
}

wasmDemandOf : OrdMap ExternDeclFact ->
  OrdMap (String, (List String, String)) ->
  List CBind ->
  List CImplEntry ->
  (WasmDemand, List String, List JsImport)
wasmDemandOf externFacts jsBinds groups impls =
  let start = DemandAcc {
    seenUses = [],
    seenKeys = omEmpty,
    seenJs = omEmpty,
    seenRefBox = False,
    seenDivGuard = False,
    seenArities = [],
  }
  let tops = filterList (b => bindName b /= "main") groups
  let sc = DemandScope {
    locals = omEmpty,
    topFns =
      omFromNames
        (map bindName (filterList (b => not (isValBind b)) tops))
        omEmpty,
    topVals = omFromNames (map bindName (filterList isValBind tops)) omEmpty,
    jsBinds = jsBinds,
    externFacts = externFacts,
  }
  let acc = fold (dImpl sc) (fold (dBind sc) start groups) impls
  (
    WasmDemand {
      uses = reverseL acc.seenUses,
      refBox = acc.seenRefBox,
      divGuard = acc.seenDivGuard,
      tupleArities = reverseL acc.seenArities,
    },
    omKeys acc.seenKeys,
    filterMap (k => omLookup k acc.seenJs) (omKeys acc.seenJs),
  )

-- `seenUses` holds at most one entry per `WasmUse` constructor, so the scan is
-- bounded.
noteUse : DemandAcc -> WasmUse -> DemandAcc
noteUse acc u =
  if any (== u) acc.seenUses then
    acc
  else
    { acc | seenUses = u :: acc.seenUses }

noteKey : DemandAcc -> String -> DemandAcc
noteKey acc k =
  if omHasKey k acc.seenKeys then
    acc
  else
    { acc | seenKeys = omInsert k () acc.seenKeys }

noteArity : DemandAcc -> Int -> DemandAcc
noteArity acc n =
  if any (== n) acc.seenArities then
    acc
  else
    { acc | seenArities = n :: acc.seenArities }

noteRefBox : DemandAcc -> DemandAcc
noteRefBox acc = if acc.seenRefBox then acc else { acc | seenRefBox = True }

-- a declared bound this target's host holds calls to: it starts no program, so an
-- `Exec` bound is its body alone
isHostBoundHead : String -> Bool
isHostBoundHead name = isRuntimeBoundHead name && name /= "$withExecBound"

-- an occurrence of a name: every demand and host key the catalog lists for it
noteName : DemandAcc -> String -> DemandAcc
noteName acc name
  | isHostBoundHead name = noteFileBound acc
  | otherwise =
    let acc = match wasmFamily name
      Some WasmRefCell => noteRefBox acc
      _ => acc
    fold
      noteArity
      (fold noteKey (fold noteUse acc (wasmUses name)) (wasmHostKeys name))
      (wasmTupleArities name)

-- a name the emitter lowers as an extern: a user `js` binding, else a catalog
-- extern
noteExtern : DemandScope -> DemandAcc -> String -> DemandAcc
noteExtern sc acc name = match omLookup name sc.jsBinds
  None => match externRuntimeKey sc.externFacts name
    Some key => noteName acc key
    None => if isHostBoundHead name then noteFileBound acc else acc
  Some (js, (params, result)) =>
    if omHasKey name acc.seenJs then
      acc
    else
      let imp = JsImport {
        medakaName = name,
        jsName = js,
        params = params,
        result = result,
      }
      noteJsResult
        (fold
          noteJsParam
          { acc | seenJs = omInsert name imp acc.seenJs }
          params)
        result

-- What one parameter head of a `js` import needs (WASM-SEMANTICS section 3.1): a
-- `String` or `Array` crosses on the path channel, an `Array` comes back on the
-- result channel, and a boxed head needs its type.
noteJsParam : DemandAcc -> String -> DemandAcc
noteJsParam acc "String" = fold noteKey (noteUse acc UseStr) jsPathKeys
noteJsParam acc "Array" =
  fold noteKey (noteUse acc UseArray) (jsPathKeys ++ jsResultKeys)
noteJsParam acc head = noteJsBoxed acc head

-- What a `js` import's result head needs: a `String` comes back on the result
-- channel.
noteJsResult : DemandAcc -> String -> DemandAcc
noteJsResult acc "String" = fold noteKey (noteUse acc UseStr) jsResultKeys
noteJsResult acc head = noteJsBoxed acc head

noteJsBoxed : DemandAcc -> String -> DemandAcc
noteJsBoxed acc "Float" = noteUse acc UseFloat
noteJsBoxed acc "U64" = noteUse acc UseU64
noteJsBoxed acc "I64" = noteUse acc UseI64
noteJsBoxed acc _ = acc

jsPathKeys : List String
jsPathKeys = ["mdk_path_reset", "mdk_path_push"]

jsResultKeys : List String
jsResultKeys = ["mdk_result_len", "mdk_result_word"]

-- a declared bound pushes its grant, a cons list of $str elements
noteFileBound : DemandAcc -> DemandAcc
noteFileBound acc =
  fold noteKey (noteUse (noteUse acc UseStr) UseList) fileBoundHostKeys

noteTag : DemandAcc -> String -> DemandAcc
noteTag acc "U64" = noteUse acc UseU64
noteTag acc "I64" = noteUse acc UseI64
noteTag acc _ = acc

-- `++` is runtime-dispatched ($mdk_append): the $str leaf concat and the cons list.
noteBinop : DemandAcc -> String -> DemandAcc
noteBinop acc "++" = noteUse (noteUse (noteUse acc UseStrLeaf) UseStr) UseList
noteBinop acc "::" = noteUse acc UseList
noteBinop acc "/" = { acc | seenDivGuard = True }
noteBinop acc "%" = { acc | seenDivGuard = True }
noteBinop acc _ = acc

-- Top-level nullary values become globals; `main` remains the program entry.
export
isValBind : CBind -> Bool
isValBind (CBind name [CClause [] _] _ _) = name /= "main"
isValBind _ = False

-- [sc] with every variable [pats] bind in scope
bindIn : DemandScope -> List Pat -> DemandScope
bindIn sc pats = match flatMap CW.patBinders pats
  [] => sc
  names => { sc | locals = omFromNames names sc.locals }

isLocal : DemandScope -> String -> Bool
isLocal sc x = omHasKey x sc.locals

isCoreFn : DemandScope -> String -> Bool
isCoreFn sc x = omHasKey (encodePair "core" x) sc.topFns

-- a name read as a value
dVar : DemandScope -> DemandAcc -> String -> DemandAcc
dVar sc acc x =
  if isLocal sc x
    || omHasKey x sc.topVals
    || omHasKey x sc.topFns
    || isCoreFn sc x then
    acc
  else
    noteExtern sc acc x

dBind : DemandScope -> DemandAcc -> CBind -> DemandAcc
dBind sc acc (CBind _ clauses _ _) = fold (dClause sc) acc clauses

-- a clause's parameter patterns, then its body with them in scope
dClause : DemandScope -> DemandAcc -> CClause -> DemandAcc
dClause sc acc (CClause pats body) =
  dExpr (bindIn sc pats) (fold dPat acc pats) body

dImpl : DemandScope -> DemandAcc -> CImplEntry -> DemandAcc
dImpl sc acc (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ pats b)) =
  dExpr (bindIn sc pats) (fold dPat acc pats) b
dImpl sc acc (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ pats b)) =
  dExpr (bindIn sc pats) (fold dPat acc pats) b

dExpr : DemandScope -> DemandAcc -> CExpr -> DemandAcc
dExpr sc acc (CList es) = fold (dExpr sc) (noteUse acc UseList) es
dExpr sc acc (CRangeList lo hi _) =
  dExpr sc (dExpr sc (noteUse acc UseList) lo) hi
dExpr sc acc (CTuple es) = fold (dExpr sc) (noteArity acc (listLen es)) es
dExpr sc acc (CArray es) = fold (dExpr sc) (noteUse acc UseArray) es
dExpr sc acc (CRangeArray lo hi _) =
  dExpr sc (dExpr sc (noteUse acc UseArray) lo) hi
dExpr sc acc (CRecord _ fields) = fold (dField sc) acc fields
dExpr sc acc (CFieldAccess ex _ _ _) = dExpr sc acc ex
dExpr sc acc (CRecordUpdate _ base fields) =
  fold (dField sc) (dExpr sc acc base) fields
dExpr sc acc (CVariantUpdate _ base fields) =
  fold (dField sc) (dExpr sc acc base) fields
dExpr sc acc (app@(CApp _ _ _)) =
  let (hd, args) = flattenApp app []
  fold (dExpr sc) (dAppHead sc acc hd) args
dExpr sc acc (CVar x _) = dVar sc acc x
dExpr _ acc (CLit (LFloat _)) = noteUse acc UseFloat
dExpr _ acc (CLit (LU64 _ _)) = noteUse acc UseU64
dExpr _ acc (CLit (LI64 _ _)) = noteUse acc UseI64
dExpr _ acc (CLit (LString _)) = noteUse acc UseStr
dExpr _ acc (CLit (LChar _)) = noteUse acc UseStr
dExpr sc acc (CLam pats b) = dExpr (bindIn sc pats) acc b
dExpr sc acc (CBinPrim op l r tag _) =
  dExpr sc (dExpr sc (noteBinop (noteTag acc tag) op) l) r
dExpr sc acc (CUnOp _ x _ _) = dExpr sc acc x
dExpr sc acc (CIf c t f) = dExpr sc (dExpr sc (dExpr sc acc c) t) f
dExpr sc acc (CLet r pat a b) =
  let inner = bindIn sc [pat]
  dExpr inner (dExpr (if r then inner else sc) (dPat acc pat) a) b
dExpr sc acc (CBlock stmts) = dStmts sc acc stmts
dExpr sc acc (CDecision scrut arms tree) =
  dTree (fold (dArm sc) (dExpr sc acc scrut) arms) tree
dExpr sc acc (CMatch scrut arms) = fold (dArm sc) (dExpr sc acc scrut) arms
dExpr sc acc (CLetGroup binds b) =
  let inner = { sc | locals = omFromNames (map bindName binds) sc.locals }
  dExpr inner (fold (dBind inner) acc binds) b
dExpr _ acc (CLit _ | CMethod _ _ | CDict _ _) = acc
dExpr sc acc (CStatic e) = dExpr sc acc e

-- an applied name: a local is a closure call, a `core__` function a call to it
dAppHead : DemandScope -> DemandAcc -> CExpr -> DemandAcc
dAppHead sc acc (CVar f _) =
  if isLocal sc f || not (omHasKey f sc.topFns) && isCoreFn sc f then
    acc
  else
    noteExtern sc acc f
dAppHead sc acc h = dExpr sc acc h

dField : DemandScope -> DemandAcc -> CField -> DemandAcc
dField sc acc (CField _ _ e) = dExpr sc acc e

-- an arm's pattern binds its guards and body; a `Pat <- e` guard binds the
-- guards after it and the body
dArm : DemandScope -> DemandAcc -> CArm -> DemandAcc
dArm sc acc (CArm pat guards body) =
  dGuarded (bindIn sc [pat]) (dPat acc pat) guards body
dArm sc acc (CArmAlt pat guards _) =
  dGuards (bindIn sc [pat]) (dPat acc pat) guards

dGuards : DemandScope -> DemandAcc -> List CGuard -> DemandAcc
dGuards _ acc [] = acc
dGuards sc acc ((CGBool g) :: rest) = dGuards sc (dExpr sc acc g) rest
dGuards sc acc ((CGBind p e) :: rest) =
  dGuards (bindIn sc [p]) (dExpr sc (dPat acc p) e) rest

dGuarded : DemandScope -> DemandAcc -> List CGuard -> CExpr -> DemandAcc
dGuarded sc acc [] body = dExpr sc acc body
dGuarded sc acc ((CGBool g) :: rest) body =
  dGuarded sc (dExpr sc acc g) rest body
dGuarded sc acc ((CGBind p e) :: rest) body =
  dGuarded (bindIn sc [p]) (dExpr sc (dPat acc p) e) rest body

-- a block's `let` binds the statements after it, and its own right side when
-- it is `rec`
dStmts : DemandScope -> DemandAcc -> List CStmt -> DemandAcc
dStmts _ acc [] = acc
dStmts sc acc ((CSExpr e) :: rest) = dStmts sc (dExpr sc acc e) rest
dStmts sc acc ((CSLet r pat e) :: rest) =
  let inner = bindIn sc [pat]
  dStmts inner (dExpr (if r then inner else sc) (dPat acc pat) e) rest
dStmts sc acc ((CSAssign _ e) :: rest) = dStmts sc (dExpr sc acc e) rest

-- a pattern's collection heads: a cons or list pattern is a list, a tuple
-- pattern its arity
dPat : DemandAcc -> Pat -> DemandAcc
dPat acc (PCons h t) = dPat (dPat (noteUse acc UseList) h) t
dPat acc (PList ps) = fold dPat (noteUse acc UseList) ps
dPat acc (PTuple ps) = fold dPat (noteArity acc (listLen ps)) ps
dPat acc (PCon _ _ args) = fold dPat acc args
dPat acc (PAs _ _ _ p) = dPat acc p
-- `PRec` of a declared record is rewritten to `PCon` (`rewriteProgramRecPats`),
-- `POr` is expanded into arm candidates (`lowerOrArms`) and desugar lifts `PAnn`
-- out, so none of them reaches a backend.
dPat acc (PVar _ _ _ | PWild | PLit _ | PRng _ _ _ | PRec _ _ _ _ | POr _ | PAnn _ _ | PLoc _ _) =
  acc

-- a decision tree's switch heads, the lowered shape of list and tuple patterns
dTree : DemandAcc -> CTree -> DemandAcc
dTree acc (CTGuard _ fail) = dTree acc fail
dTree acc (CTDrop sub) = dTree acc sub
dTree acc (CTSwitch branches dft) = dTree (fold dBranch acc branches) dft
dTree acc _ = acc

dBranch : DemandAcc -> CTBranch -> DemandAcc
dBranch acc (CTBranch h sub) = dTree (dSwitchHead acc h) sub

dSwitchHead : DemandAcc -> CHead -> DemandAcc
dSwitchHead acc HCons = noteUse acc UseList
dSwitchHead acc HNil = noteUse acc UseList
dSwitchHead acc (HTuple n) = noteArity acc n
dSwitchHead acc _ = acc

-- ── W6: does the program use strings? ────────────────────────────────────────
-- True if any body contains a String/Char literal, or applies an extern whose
-- catalog wasm family is `WasmStr` (intToString/putStrLn/stringConcat/…).  Any of
-- these forces the §3.3 $str rep + the byte-write runtime + ref-mode.  Detected
-- structurally over every clause body.
-- Local spellings retain legacy mode eligibility; extern binding uses facts.
programUsesStr : OrdMap ExternDeclFact -> List CBind -> Bool
programUsesStr facts groups = anyList (bindUsesStr facts) groups

bindUsesStr : OrdMap ExternDeclFact -> CBind -> Bool
bindUsesStr facts (CBind _ clauses _ _) =
  anyList (c => exprUsesStr facts (clauseBodyOf c)) clauses

exprUsesStr : OrdMap ExternDeclFact -> CExpr -> Bool
exprUsesStr _ (CLit (LString _)) = True
exprUsesStr _ (CLit (LChar _)) = True
exprUsesStr _ (CLit _) = False
exprUsesStr facts (CVar symbol AGlobal) =
  isStrModeNameW symbol
    || (match externRuntimeKey facts symbol
      Some key => isStrModeNameW key
      None => False)
exprUsesStr _ (CVar symbol _) = isStrModeNameW symbol
exprUsesStr facts (app@(CApp _ _ _)) =
  let (hd, args) = flattenApp app []
  headUsesStr facts hd || anyList (exprUsesStr facts) args
exprUsesStr facts (CLam _ b) = exprUsesStr facts b
exprUsesStr facts (CBinPrim _ l r _ _) =
  exprUsesStr facts l || exprUsesStr facts r
exprUsesStr facts (CUnOp _ x _ _) = exprUsesStr facts x
exprUsesStr facts (CIf c t f) =
  exprUsesStr facts c || exprUsesStr facts t || exprUsesStr facts f
exprUsesStr facts (CLet _ _ a b) = exprUsesStr facts a || exprUsesStr facts b
exprUsesStr facts (CBlock stmts) =
  anyList (s => exprUsesStr facts (CW.stmtExpr s)) stmts
exprUsesStr facts (CDecision scrut arms _) =
  exprUsesStr facts scrut || armsUseStr facts arms
exprUsesStr facts (CMatch scrut arms) =
  exprUsesStr facts scrut || armsUseStr facts arms
exprUsesStr facts (CTuple es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CList es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CArray es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CRecord _ fields) = anyList (fieldUsesStr facts) fields
exprUsesStr facts (CFieldAccess ex _ _ _) = exprUsesStr facts ex
exprUsesStr facts (CRecordUpdate _ base fields) =
  exprUsesStr facts base || anyList (fieldUsesStr facts) fields
exprUsesStr facts (CVariantUpdate _ base fields) =
  exprUsesStr facts base || anyList (fieldUsesStr facts) fields
exprUsesStr facts (CRangeList lo hi _) =
  exprUsesStr facts lo || exprUsesStr facts hi
exprUsesStr facts (CRangeArray lo hi _) =
  exprUsesStr facts lo || exprUsesStr facts hi
-- A where-bound helper alone keeps a program in the legacy scalar mode
-- (pinned by wasm_demand_test); evidence nodes hold no expressions.
exprUsesStr _ (CLetGroup _ _ | CMethod _ _ | CDict _ _) = False
exprUsesStr facts (CStatic e) = exprUsesStr facts e

fieldUsesStr : OrdMap ExternDeclFact -> CField -> Bool
fieldUsesStr facts (CField _ _ e) = exprUsesStr facts e

armsUseStr : OrdMap ExternDeclFact -> List CArm -> Bool
armsUseStr facts arms =
  anyList (exprUsesStr facts) (flatMap CW.armChildren arms)

headUsesStr : OrdMap ExternDeclFact -> CExpr -> Bool
headUsesStr facts h = exprUsesStr facts h

isStrModeNameW : String -> Bool
isStrModeNameW name = match wasmFamily name
  Some WasmStr => True
  _ => False

bindUsesClosures : OrdMap Unit -> List (String, Int) -> CBind -> Bool
bindUsesClosures fnNames ctorArs (CBind _ clauses _ _) =
  multiOrPatternClauses clauses
    || anyList (clauseUsesClosures fnNames ctorArs) clauses

-- a fn binding needs clause-dispatch coalescing (W4) if it has >1 clause or any
-- non-PVar/PWild parameter (an inner-match on the args).
multiOrPatternClauses : List CClause -> Bool
multiOrPatternClauses [] = False
multiOrPatternClauses [CClause pats _] =
  anyList (p => not (isPlainParam p)) pats
multiOrPatternClauses _ = True

export
isPlainParam : Pat -> Bool
isPlainParam (PVar _ _ _) = True
isPlainParam PWild = True
isPlainParam _ = False

clauseUsesClosures : OrdMap Unit -> List (String, Int) -> CClause -> Bool
clauseUsesClosures fnNames ctorArs (CClause pats body) =
  exprUsesClosures
    fnNames
    ctorArs
    (envExtendUnstamped (flatMap CW.patBinders pats) envEmpty)
    body

-- a CLam anywhere; an application whose head is not a saturated known-fn/ctor call;
-- a bare CVar referencing a top-level fn in NON-call (value) position.
-- `locals` = the in-scope LOCALLY-BOUND names (clause params, let/lambda binders).
-- A CVar matching a local SHADOWS any same-named top-level fn / ctor, so applying it
-- is an INDIRECT (closure) call — the analysis MUST agree with emitAppRef/emitTailCallW's
-- `envHas f0 env`-first guard, else a shadowing-local call (`applyEq eq x y = eq x y`
-- with a top-level `eq` in scope) is mis-judged "saturated direct call, no closure" and
-- the closure types are never emitted though emit uses them (parse/validate failure).
exprUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CExpr -> Bool
exprUsesClosures fnNames ctorArs locals0 app0 = go locals0 app0
  where
    go _locals (CLam _ _) = True
    go locals (app@(CApp _ _ _)) = appUsesClosures fnNames ctorArs locals app
    go locals (CVar x _) = not (envHas x locals) && fnMemberIndexW fnNames x
    go _locals (CLit _) = False
    go locals (CStatic e) = go locals e
    go locals (CBinPrim _ l r _ _) = go locals l || go locals r
    go locals (CUnOp _ x _ _) = go locals x
    go locals (CIf c t f) = go locals c || go locals t || go locals f
    go locals (CLet _ pat a b) =
      go locals a || go (envExtendUnstamped (CW.patBinders pat) locals) b
    go locals (CBlock stmts) = blockUsesClosures fnNames ctorArs locals stmts
    go locals (CDecision scrut arms _) =
      go locals scrut || anyList (armUsesClosures fnNames ctorArs locals) arms
    go locals (CMatch scrut arms) =
      go locals scrut || anyList (armUsesClosures fnNames ctorArs locals) arms
    go _locals (CLetGroup _ _ | CTuple _ | CList _ | CArray _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
      False

-- A guard is scanned as the body is; a `Pat <- e` guard's binders are in scope in the
-- guards after it and the body.
armUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CArm -> Bool
armUsesClosures fnNames ctorArs locals arm = match arm
  CArm _ guards body => go locals guards (Some body)
  CArmAlt _ guards _ => go locals guards None
  where
    uses env e = exprUsesClosures fnNames ctorArs env e
    go env [] body = any (uses env) body
    go env ((CGBool e) :: rest) body = uses env e || go env rest body
    go env ((CGBind p e) :: rest) body =
      uses env e || go (envExtendUnstamped (CW.patBinders p) env) rest body

-- thread let-bound names through a block so a later statement's shadowing local is seen.
blockUsesClosures : OrdMap Unit ->
  List (String, Int) ->
  Env ->
  List CStmt ->
  Bool
blockUsesClosures fnNames ctorArs locals0 xs0 = go locals0 xs0
  where
    go _ [] = False
    go locals ((CSLet _ pat e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e
        || go (envExtendUnstamped (CW.patBinders pat) locals) rest
    go locals ((CSExpr e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e || go locals rest
    go locals ((CSAssign _ e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e || go locals rest

-- an application uses closures unless it is a saturated direct call to a known
-- top-level fn (exact arity) or a ctor application.  Over/under application of a
-- known fn, or a non-variable / non-fn / non-ctor head, is a closure use.  The args
-- are also scanned (a saturated call passing a lambda is still a closure use).
appUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CExpr -> Bool
appUsesClosures fnNames ctorArs locals app =
  let (hd, args, mode) = appParts app
  let argsClos = anyList (exprUsesClosures fnNames ctorArs locals) args
  match hd
    CVar f _ =>
      if envHas f locals then
        True  -- a shadowing local/param head → indirect (closure) call
      else if fnMemberIndexW fnNames f then
        not (isExactCall mode) || argsClos
      else if isSome (lookupAssoc f ctorArs) || isReservedCtor f then
        argsClos
      else
        True  -- a local/param/let-bound head → an indirect (closure) call
    _ => True

-- a program uses ADTs if it has any user constructor (the ctor table is non-empty
-- once a `data` decl exists) OR any `CDecision` in any body.  The reserved
-- Option/Result/Ordering ctors only enter the table when actually used, and a
-- bare scalar program (the W2 corpus) has an empty ctor table + no CDecision.
programUsesAdt : List CBind -> List (String, Int) -> Bool
programUsesAdt groups ctorArs =
  listLen ctorArs /= 0 || anyBindHasDecision groups

anyBindHasDecision : List CBind -> Bool
anyBindHasDecision [] = False
anyBindHasDecision ((CBind _ clauses _ _) :: rest) =
  if anyClauseHasDecision clauses then True else anyBindHasDecision rest

anyClauseHasDecision : List CClause -> Bool
anyClauseHasDecision [] = False
anyClauseHasDecision ((CClause _ body) :: rest) =
  if exprHasDecision body then True else anyClauseHasDecision rest

exprHasDecision : CExpr -> Bool
exprHasDecision (CDecision _ _ _) = True
exprHasDecision (CMatch _ _) = True
exprHasDecision (CIf c t f) =
  exprHasDecision c || exprHasDecision t || exprHasDecision f
exprHasDecision (CLet _ _ a b) = exprHasDecision a || exprHasDecision b
exprHasDecision (CBinPrim _ a b _ _) = exprHasDecision a || exprHasDecision b
exprHasDecision (CUnOp _ a _ _) = exprHasDecision a
exprHasDecision (CStatic a) = exprHasDecision a
exprHasDecision (CApp f args _) =
  exprHasDecision f || anyList exprHasDecision args
exprHasDecision (CBlock stmts) = anyList stmtHasDecision stmts
exprHasDecision (CLit _ | CVar _ _ | CLam _ _ | CLetGroup _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  False

stmtHasDecision : CStmt -> Bool
stmtHasDecision (CSExpr e) = exprHasDecision e
stmtHasDecision (CSLet _ _ e) = exprHasDecision e
stmtHasDecision _ = False

fnMemberIndexW : OrdMap Unit -> String -> Bool
fnMemberIndexW names n = omHasKey n names

export
isReservedCtor : String -> Bool
isReservedCtor n = match namedRuntimeCtor n
  Some ctor => match (runtimeCtorFact ctor).owner
    RuntimeOption => True
    RuntimeResult => True
    RuntimeOrdering => True
    _ => False
  None => False

public export data WasmTypeContext = WasmTypeContext {
  rows : OrdMap BinderRow,
  tops : OrdMap BinderRow,
  fnNames : OrdMap Unit,
  valNames : OrdMap Unit,
  externFacts : OrdMap ExternDeclFact,
  ctorFloatFields : OrdMap (List Int),
  ctorArities : List (String, Int),
}

export
wasmTypeContext : OrdMap (List Int) -> CProgram -> WasmTypeContext
wasmTypeContext ctorFields (CProgram groups ctorArs _ _ _ facts) =
  let rows =
    omFromPairs
      (reverseL
        (map
          (row => (intToString (binderOrdinal row.brId), row))
          facts.factBinders))
      omEmpty
  WasmTypeContext {
    rows = rows,
    tops =
      omFromPairs
        (reverseL
          (filterMap
            ((CBind n _ _ bid) =>
              map
                (row => (n, row))
                (omLookup (intToString (binderOrdinal bid)) rows))
            groups))
        omEmpty,
    fnNames =
      omFromNames
        (map
          bindName
          (filterList (b => bindName b /= "main" && not (isValBind b)) groups))
        omEmpty,
    valNames =
      omFromNames
        (map
          bindName
          (filterList (b => bindName b /= "main" && isValBind b) groups))
        omEmpty,
    externFacts = facts.factExterns,
    ctorFloatFields = ctorFields,
    ctorArities = ctorArs,
  }

runtimeKeyD : WasmTypeContext -> String -> String
runtimeKeyD ctx symbol = optionOr "" (externRuntimeKey ctx.externFacts symbol)

-- The lexical scope of a function body: each visible local name mapped to what it
-- denotes.  An indexed map rather than a list, so a variable read costs one lookup
-- however many locals precede it.  An inner binding of a name replaces the outer
-- one in the inner scope only: the outer scope keeps its own map, so leaving the
-- inner scope restores the outer binding without any explicit unwinding.
export type Env = OrdMap EnvRef

-- what a name denotes inside `env`
public export data EnvRef =
  | NotLocal
  | LocalUnstamped
  | LocalBinder String
  | LocalSynthetic Int
  -- a binder whose value is a closure of the lifted function of that name and that
  -- many parameters
  | LocalFunction String String Int

export
envEmpty : Env
envEmpty = omEmpty

-- [env] extended with the stamped binder [x]
export
envBind : String -> BinderId -> Env -> Env
envBind x bid env =
  omInsert x (LocalBinder (intToString (binderOrdinal bid))) env

-- [env] extended with the stamped binder [x] of a closure of [symbol], which takes
-- [arity] parameters
export
envBindFunction : String -> BinderId -> String -> Int -> Env -> Env
envBindFunction x bid symbol arity env =
  omInsert x (LocalFunction (intToString (binderOrdinal bid)) symbol arity) env

-- [env] extended with [x] as a local no binder row describes: a compiler-minted
-- local, or a lifted body's synthetic parameter
export
envBindUnstamped : String -> Env -> Env
envBindUnstamped x env = omInsert x LocalUnstamped env

export
envHas : String -> Env -> Bool
envHas = omHasKey

export
envLookup : String -> Env -> EnvRef
envLookup x env = optionOr NotLocal (omLookup x env)

-- [base] extended with a function's plain parameters; a wildcard or a
-- destructuring parameter binds nothing here (its variables are bound by the
-- clause's pattern code)
export
paramEnvOver : List Pat -> Env -> Env
paramEnvOver pats base = fold (acc p => paramBind p acc) base pats

export
paramEnv : List Pat -> Env
paramEnv pats = paramEnvOver pats envEmpty

export
paramBind : Pat -> Env -> Env
paramBind (PVar x _ bid) env = envBind x bid env
paramBind _ env = env

-- the part of [env] a lifted body captures: the binders behind [names], stamps kept
export
envRestrict : List String -> Env -> Env
envRestrict = omRestrict

-- [env] with each of [names] bound as an unstamped local where it is not bound yet
export
envExtendUnstamped : List String -> Env -> Env
envExtendUnstamped names env =
  fold (acc x => if envHas x acc then acc else envBindUnstamped x acc) env names

-- [env] extended with every variable [pat] binds
export
envBindPat : Pat -> Env -> Env
envBindPat pat env =
  fold (acc b => envBind (fst b) (snd b) acc) env (CW.patBinderIds pat)

stampRowOf : WasmTypeContext -> String -> Option BinderRow
stampRowOf prog ord = omLookup ord prog.rows

-- the stamp row of the binder a reference to [x] reaches: its local binder when
-- [x] is bound in [env], else the top-level binding of that name
export
varRow : WasmTypeContext -> Env -> String -> Option BinderRow
varRow prog env x = match envLookup x env
  LocalBinder ord | LocalFunction ord _ _ => stampRowOf prog ord
  LocalUnstamped => None
  LocalSynthetic _ => None
  NotLocal => omLookup x prog.tops

-- what a reference to [x] holds; RTValue where no row states it
export
varStamp : WasmTypeContext -> Env -> String -> RuntimeType
varStamp prog env x = match varRow prog env x
  Some row => row.brType
  None => RTValue

-- what a call to [fn] returns once saturated: its return stamp, or for a runtime
-- extern (a name no binder in the program has) the result type its declaration in
-- `stdlib/runtime.mdk` gives
export
returnStamp : WasmTypeContext -> Env -> String -> RuntimeType
returnStamp prog env fn = match varRow prog env fn
  Some row => optionOr RTValue row.brReturns
  None =>
    if envHas fn env
      || omHasKey fn prog.fnNames
      || omHasKey fn prog.valNames then
      RTValue
    else
      externResultStamp (runtimeKeyD prog fn)

-- The result type of the runtime extern [fn], for the externs whose result
-- decides how a value is printed or computed on.  RTValue where it is none of
-- them.
externResultStamp : String -> RuntimeType
externResultStamp fn =
  if contains fn [
    "intToString",
    "charToStr",
    "stringConcat",
    "stringSlice",
    "stringSliceBytes",
    "stringToUpper",
    "stringToLower",
    "floatToString",
    "stringFromChars",
    "stringFromUtf8Bytes",
  ] then
    RTString
  else if contains fn [
    "randomBool",
    "charIsAlpha",
    "charIsSpace",
    "charIsUpper",
    "charIsLower",
    "charIsPunct",
  ] then
    RTBool
  else if contains fn ["randomChar", "charToUpper", "charToLower"] then
    RTChar
  else if contains fn ["intToFloat", "randomFloat"] then
    RTFloat
  else if contains fn [
    "putStr", "putStrLn", "ePutStr", "ePutStrLn", "flushStdout"
  ] then
    RTUnit
  else
    RTValue

-- The static type of [e], read off stamped Core without emitting it: a literal
-- states its own type, a variable its binder's stamp, an operator node its
-- stamped scalar tag (or its operands'), and a saturated call its callee's
-- return stamp.  RTValue where nothing states it.
export
cexprStamp : WasmTypeContext -> Env -> CExpr -> RuntimeType
cexprStamp _ _ (CLit l) = litRuntimeType l
cexprStamp _ _ (CVar "True" _) = RTBool
cexprStamp _ _ (CVar "False" _) = RTBool
cexprStamp prog env (CVar x _) =
  if runtimeKeyD prog x == "pi" || runtimeKeyD prog x == "e" then
    RTFloat
  else
    varStamp prog env x
cexprStamp prog env (CBinPrim op l r tag _) =
  if isCmpOp op then
    RTBool
  else if op == "::" then
    RTCon
  else if isArithOp op then
    arithStamp prog env tag l r
  else
    appendStamp (cexprStamp prog env l) (cexprStamp prog env r)
cexprStamp prog env (CUnOp "-" x tag _) = negationStamp prog env tag x
cexprStamp prog env (CIf _ t f) =
  stampOrElse (cexprStamp prog env t) (cexprStamp prog env f)
cexprStamp prog env (CLet _ pat _ b) = cexprStamp prog (envBindPat pat env) b
cexprStamp prog env (CLetGroup binds b) =
  cexprStamp prog (envBindGroups binds env) b
cexprStamp prog env (CBlock stmts) = blockStamp prog env stmts
cexprStamp prog env (CStatic e) = cexprStamp prog env e
cexprStamp prog env (CDecision _ arms _) = armsStamp prog env arms
cexprStamp prog env (CMatch _ arms) = armsStamp prog env arms
cexprStamp prog env (app@(CApp _ _ (CallSite mode _ _))) = match mode
  CallPartial _ => RTValue
  CallOver _ => RTValue
  _ => match appHead app
    CVar fn _ => returnStamp prog env fn
    CDict fn _ => returnStamp prog env fn
    _ => RTValue
cexprStamp prog _ (CFieldAccess _ _ recName ord) =
  if ord >= 0
    && any (== ord) (optionOr [] (omLookup recName prog.ctorFloatFields)) then
    RTFloat
  else
    RTValue
-- These nodes state no scalar type.
cexprStamp _ _ (CUnOp _ _ _ _ | CLam _ _ | CTuple _ | CList _ | CArray _ | CRecord _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  RTValue

-- `++` appends two Strings or two Lists.  Where neither operand states which,
-- the result prints as a String: a List-valued `main` has no print.
appendStamp : RuntimeType -> RuntimeType -> RuntimeType
appendStamp RTValue RTValue = RTString
appendStamp a RTValue = a
appendStamp _ b = b

-- A negation's result: the typechecker's scalar tag where it states one, else the
-- operand's.
negationStamp : WasmTypeContext -> Env -> String -> CExpr -> RuntimeType
negationStamp prog env tag x
  | tag == "Float" = RTFloat
  | tag == "Int" = RTInt
  | otherwise = cexprStamp prog env x

-- the arithmetic result of two operands: the typechecker's scalar tag where it
-- states one, else a Float operand makes a Float result
arithStamp : WasmTypeContext -> Env -> String -> CExpr -> CExpr -> RuntimeType
arithStamp prog env tag l r =
  if tag == "Float" then
    RTFloat
  else if tag == "U64" then
    RTU64
  else if tag == "I64" then
    RTI64
  else if isTaggedFixedHead tag then
    RTInt
  else
    stampOrElse (cexprStamp prog env l) (cexprStamp prog env r)

-- [a] where it states a type, else [b]
stampOrElse : RuntimeType -> RuntimeType -> RuntimeType
stampOrElse RTValue b = b
stampOrElse a _ = a

export
envBindGroup : CBind -> Env -> Env
envBindGroup (CBind name _ _ bid) env = envBind name bid env

export
envBindGroups : List CBind -> Env -> Env
envBindGroups binds env = fold (acc g => envBindGroup g acc) env binds

blockStamp : WasmTypeContext -> Env -> List CStmt -> RuntimeType
blockStamp _ _ [] = RTValue
blockStamp prog env [CSExpr e] = cexprStamp prog env e
blockStamp prog env ((CSLet _ pat _) :: rest) =
  blockStamp prog (envBindPat pat env) rest
blockStamp prog env (_ :: rest) = blockStamp prog env rest

armsStamp : WasmTypeContext -> Env -> List CArm -> RuntimeType
armsStamp prog env xs0 = go xs0
  where
    go [] = RTValue
    go ((CArm pat _ body) :: rest) =
      stampOrElse (cexprStamp prog (envBindPat pat env) body) (go rest)
    go ((CArmAlt _ _ _) :: rest) = go rest

export
isPolyNumBinop : WasmTypeContext -> Env -> CExpr -> CExpr -> Bool
isPolyNumBinop prog env l r =
  isPolyNumOperand prog env l || isPolyNumOperand prog env r

isPolyNumOperand : WasmTypeContext -> Env -> CExpr -> Bool
isPolyNumOperand prog env (CVar x _) = match varRow prog env x
  Some row => row.brType == RTValue
  None => False
isPolyNumOperand _ _ _ = False

isArithOp : String -> Bool
isArithOp op = contains op ["+", "-", "*", "/", "%"]

export
isCmpOp : String -> Bool
isCmpOp op = contains op ["==", "/=", "<", ">", "<=", ">="]

export
appHead : CExpr -> CExpr
appHead (CApp f _ _) = appHead f
appHead (CStatic e) = appHead e
appHead e = e

public export data WasmDemandInputs = WasmDemandInputs {
  ctorFloatFields : OrdMap (List Int),
  trmcVerdicts : TrmcVerdicts,
  dispatchGroups : List DispGroup,
}

public export data PlannedImport = PlannedImport {
  namespace : String,
  field : String,
  watSymbol : String,
  signature : String,
  parameterCount : Int,
} deriving (Eq, Debug)

public export data WasmDemandPlan = WasmDemandPlan {
  sourceDemand : WasmDemand,
  sourceHostKeys : List String,
  jsImports : List JsImport,
  useRef : Bool,
  useClos : Bool,
  stringOps : Bool,
  representation : WasmDemand,
  representationTypes : List String,
  helpers : List String,
  intHelpers : List String,
  censusHelpers : List String,
  censusIntHelpers : List String,
  siteRuntime : Bool,
  nonexhaustiveRuntime : Bool,
  imports : List PlannedImport,
  catalogFamilies : List (String, WasmFamily),
  fnValues : OrdMap Unit,
  -- the slot function types of the program's own method tables
  methodSlotTypes : List String,
  -- What the closure runtime's text covers.  The plan covers every arity; emission
  -- narrows it to what the bodies it wrote make and apply.
  closureUse : ClosureUse,
}

data HelperAcc = HelperAcc {
  helpers : OrdMap Unit,
  ints : OrdMap Unit,
  site : Bool,
  nonexh : Bool,
  patternTuples : OrdMap Int,
  patternList : Bool,
  refRead : Bool,
}

emptyHelpers : HelperAcc
emptyHelpers = HelperAcc {
  helpers = omEmpty,
  ints = omEmpty,
  site = False,
  nonexh = False,
  patternTuples = omEmpty,
  patternList = False,
  refRead = False,
}

need : HelperAcc -> String -> HelperAcc
need acc name = { acc | helpers = omInsert name () acc.helpers }

needMany : HelperAcc -> List String -> HelperAcc
needMany = fold need

needTrap : HelperAcc -> HelperAcc
needTrap acc = needMany acc ["stderrWordLines", "stderrByteImportLines"]

needSite : HelperAcc -> HelperAcc
needSite acc = { needMany (needTrap acc) ["siteRuntimeLines", "trapIntRuntimeLines"] |
  site = True,
}

needInt : HelperAcc -> String -> HelperAcc
needInt acc name = { needSite (need acc "intRuntimeLines") |
  ints = omInsert name () acc.ints,
}

export
wasmFamilyTag : WasmFamily -> String
wasmFamilyTag WasmStr = "str"
wasmFamilyTag WasmLeaf = "leaf"
wasmFamilyTag WasmArray = "array"
wasmFamilyTag WasmByteBlock = "bytes"
wasmFamilyTag WasmRefCell = "ref"
wasmFamilyTag WasmConstant = "constant"
wasmFamilyTag WasmFallthrough = "fallthrough"

catalogFamilies : ExternRequirements -> List (String, WasmFamily)
catalogFamilies req =
  filterMap
    (row => match row.selectedBinding
      RuntimeRequirement key => map (family => (key, family)) (wasmFamily key)
      _ => None)
    req.rows

selectedFallthroughSymbols : ExternRequirements ->
  List (String, WasmFamily) ->
  OrdMap Unit
selectedFallthroughSymbols requirements families =
  let index = omFromPairs families omEmpty
  fold
    (selected row => match row.selectedBinding
      RuntimeRequirement key => match omLookup key index
        Some WasmFallthrough => omInsert row.declaration.symbol () selected
        _ => selected
      ForeignRequirement _ _ => selected)
    omEmpty
    requirements.rows

export
planWasmDemand : ConstructorFacts ->
  WasmDemandInputs ->
  CProgram ->
  ExternRequirements ->
  WasmDemandPlan
planWasmDemand constructors inputs (cp@(CProgram groups ctorArs _ impls _ facts)) req =
  let (source, hostKeys, _) =
    wasmDemandOf
      (requirementFacts req)
      (omFromPairs (reverseL (requirementHostRows req)) omEmpty)
      groups
      impls
  let js =
    map
      ((symbol, (host, (params, result))) => JsImport {
        medakaName = symbol,
        jsName = host,
        params = params,
        result = result,
      })
      (requirementHostRows req)
  let str =
    programUsesStr facts.factExterns groups
      || hasUse source UseStr
      || hasUse source UseFloat
  let ctx = wasmTypeContext inputs.ctorFloatFields cp
  let clos = anyList (bindUsesClosures ctx.fnNames ctorArs) groups
  let refMode =
    clos
      || programUsesAdt groups ctorArs
      || isNonEmptyL impls
      || str
      || source.refBox
      || isNonEmptyL source.tupleArities
      || any (hasUse source) [
        UseList, UseArray, UseRng, UseHash, UseFloat, UseU64, UseI64,
        UseStrSearch, UseCharClass, UseReadJob
      ]
      || isNonEmptyL hostKeys
      || isNonEmptyL js
      || any bindCallsMethod groups
  let roots = need emptyHelpers "ioRuntimeLines"
  let roots =
    if refMode then sourceRoots source str clos hostKeys js roots else roots
  let walk = HelperWalk { types = ctx, refMode = refMode, strings = str }
  let roots = fold (hBind walk envEmpty) roots groups
  let roots = fold (hImpl walk) roots impls
  let roots = if refMode then implFailureRoots roots impls else roots
  let roots =
    if refMode then
      printRoots ctx facts.factEntryOutcome groups roots
    else
      roots
  let families = catalogFamilies req
  let selected = selectedFallthroughSymbols req families
  let values = fnValueUses selected cp
  let closed = closeHelpers (hasUse source UseI64) roots
  let census =
    if refMode then
      closed
    else
      closeHelpers
        (hasUse source UseI64)
        (fold
          (hImpl { walk | refMode = True })
          (fold (hBind { walk | refMode = True } envEmpty) closed groups)
          impls)
  let renderClos = clos || omHasKey "closApplyLines" closed.helpers
  let representation = representationOf source str closed
  let imports = physicalImports closed hostKeys js
  WasmDemandPlan {
    sourceDemand = source,
    sourceHostKeys = hostKeys,
    jsImports = js,
    useRef = refMode,
    useClos = renderClos,
    stringOps = str,
    representation = representation,
    representationTypes =
      physicalTypes constructors cp refMode renderClos representation,
    helpers = omKeys closed.helpers,
    intHelpers = omKeys closed.ints,
    censusHelpers = omKeys census.helpers,
    censusIntHelpers = omKeys census.ints,
    siteRuntime = closed.site,
    nonexhaustiveRuntime = closed.nonexh,
    imports = imports,
    catalogFamilies = families,
    fnValues = values,
    methodSlotTypes = map slotTypeName (slotTypeArities cp),
    closureUse = everyClosureUse,
  }

hasUse : WasmDemand -> WasmUse -> Bool
hasUse demand u = any (== u) demand.uses

sourceRoots : WasmDemand ->
  Bool ->
  Bool ->
  List String ->
  List JsImport ->
  HelperAcc ->
  HelperAcc
sourceRoots source str clos keys js acc =
  let acc = if clos then need acc "closApplyLines" else acc
  let acc = if str then need acc "ioStrRuntimeLines" else acc
  let acc =
    fold
      (a (u, block) => if hasUse source u then need a block else a)
      acc
      [
        (UseStrLeaf, "strLeafRuntimeLines"),
        (UseRng, "rngRuntimeLines"),
        (UseHash, "hashRuntimeLines"),
        (UseFloatHash, "hashFloatRuntimeLines"),
        (UseFloatRng, "randomFloatRuntimeLines"),
        (UseFloat, "floatRuntimeLines"),
        (UseU64, "u64RuntimeLines"),
        (UseI64, "i64RuntimeLines"),
        (UseStrSearch, "strSearchRuntimeLines"),
        (UseStrToInt, "strToIntRuntimeLines"),
        (UseStrReverse, "strReverseRuntimeLines"),
        (UseStrJoin, "strJoinRuntimeLines"),
        (UseStrCodec, "strCodecRuntimeLines"),
        (UseByteBlock, "byteBlockRuntimeLines"),
        (UseCharFromCode, "charFromCodeRuntimeLines"),
        (UseCharClass, "charClassRuntimeLines"),
        (UseEPut, "stderrRuntimeLines"),
        (UseStdinBytes, "ioReadAllBytesLines"),
        (UseReadJob, "readJobRuntimeLines"),
      ]
  let acc =
    if hasUse source UseStrLeaf && hasUse source UseList then
      needMany acc ["strConcatRuntimeLines", "appendRuntimeLines"]
    else
      acc
  let acc =
    if hasUse source UseHash && str then
      need acc "hashStringRuntimeLines"
    else
      acc
  let acc =
    if hasUse source UseFloat then need acc "floatRemRuntimeLines" else acc
  let acc =
    fold
      (a (key, block) => if contains key keys then need a block else a)
      acc
      hostHelperRoots
  let acc =
    if contains "mdk_file_exists" keys
      || contains "mdk_path_entry_exists" keys
      || contains "mdk_os_entropy" keys then
      need acc "ioRefusedPanicLines"
    else
      acc
  let acc =
    if contains "mdk_os_entropy" keys then need acc "osEntropyLines" else acc
  let acc =
    if contains "mdk_read_file" keys && hasUse source UseFileBytes then
      need acc "readFileBytesLines"
    else
      acc
  let acc =
    if contains "mdk_write_file_commit" keys then
      need acc "writeFileBytesLines"
    else
      acc
  let acc =
    if contains "mdk_read_file" keys
      && contains "mdk_write_file_commit" keys
      && hasUse source UseFileBytes then
      need acc "copyFileLines"
    else
      acc
  let heads = flatMap (imp => imp.params) js
  let acc =
    if any (h => h == "String" || h == "Array") heads then
      need acc "ioPushPathMoreLines"
    else
      acc
  let acc = if contains "Array" heads then need acc "jsffiArrayLines" else acc
  let acc =
    if any (imp => imp.result == "String") js then
      need acc "jsffiResultStrLines"
    else
      acc
  let acc =
    if any
      (imp =>
        imp.result == "Int"
          || imp.result == "Char"
          || contains "Array" imp.params)
      js then
      needTrap acc
    else
      acc
  if contains "mdk_write_err_byte" keys then
    need acc "stderrByteImportLines"
  else
    acc

hostHelperRoots : List (String, String)
hostHelperRoots = [
  ("mdk_path_push", "ioPushPathLines"),
  ("mdk_rename", "ioPushPathMoreLines"),
  ("mdk_create_symlink", "ioPushPathMoreLines"),
  ("mdk_grant_push", "ioPushGrantLines"),
  ("mdk_rename", "ioPushGrantMoreLines"),
  ("mdk_result_len", "ioResultLines"),
  ("mdk_read_file", "ioReadFileLines"),
  ("mdk_fetch_text", "ioFetchTextLines"),
  ("mdk_file_exists", "ioFileExistsLines"),
  ("mdk_path_entry_exists", "ioPathEntryExistsLines"),
  ("mdk_canonicalize_path", "ioCanonicalizeLines"),
  ("mdk_write_file", "ioWriteFileLines"),
  ("mdk_append_file", "ioAppendFileLines"),
  ("mdk_rename", "ioRenameLines"),
  ("mdk_list_dir", "ioListDirLines"),
  ("mdk_stat_file", "ioStatFileLines"),
  ("mdk_make_dir", "ioMakeDirLines"),
  ("mdk_create_private_entry", "ioCreatePrivateEntryLines"),
  ("mdk_remove_file", "ioRemoveFileLines"),
  ("mdk_remove_dir", "ioRemoveDirLines"),
  ("mdk_fsync", "ioFsyncLines"),
  ("mdk_file_mode", "ioFileModeLines"),
  ("mdk_write_file_mode", "ioWriteFileModeLines"),
  ("mdk_is_symlink", "ioIsSymlinkLines"),
  ("mdk_set_file_mode", "ioSetFileModeLines"),
  ("mdk_make_temp_dir", "ioMakeTempDirLines"),
  ("mdk_read_link", "ioReadLinkLines"),
  ("mdk_create_symlink", "ioCreateSymlinkLines"),
  ("mdk_set_modified_time", "ioSetModifiedTimeLines"),
  ("mdk_get_env", "ioGetEnvLines"),
  ("mdk_read_line", "ioReadLineLines"),
  ("mdk_read_all", "ioReadAllLines"),
  ("mdk_read_exactly", "ioReadExactlyLines"),
  ("mdk_executable_path", "ioExecutablePathLines"),
  ("mdk_args_count", "ioArgsLines"),
  ("mdk_str_to_float", "floatStrLines"),
  ("mdk_float_fixed", "floatFixedLines"),
  ("mdk_float_sig", "floatSigLines"),
]

export
hasWasmHelper : WasmDemandPlan -> String -> Bool
hasWasmHelper plan name = contains name plan.helpers

-- The gap census walks reference bodies even for a scalar module. Its checks
-- use this planned allowance only after the ordinary module gateway succeeds.
export
censusWasmDemand : WasmDemandPlan -> WasmDemandPlan
censusWasmDemand plan = { plan |
  helpers = plan.censusHelpers,
  intHelpers = plan.censusIntHelpers,
}

export
selectWasmBin : WasmTypeContext ->
  Bool ->
  Env ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  String
selectWasmBin ctx str env op l r tag =
  if isArithOp op && isTaggedFixedHead tag then
    "int-fixed"
  else if (isArithOp op || isCmpOp op) && tag == "U64" then
    "u64"
  else if (isArithOp op || isCmpOp op) && tag == "I64" then
    "i64"
  else if (isArithOp op || isCmpOp op) && tag == "Int"
    || isCmpOp op && isWordTag tag then
    -- the stamp decides, whatever the operands' own binders say
    "int"
  else if isCmpOp op && tag == "String" then
    "string"
  else if (isArithOp op || isCmpOp op)
    && (tag == "Float"
      || cexprStamp ctx env l == RTFloat
      || cexprStamp ctx env r == RTFloat) then
    "float"
  else if isCmpOp op && str then
    "compare"
  else if isCmpOp op && isPolyNumBinop ctx env l r then
    "compare-number"
  else if isArithOp op && isPolyNumBinop ctx env l r then
    "value-" ++ op
  else
    "int"

-- A comparison stamped with one of these reads both operands as machine integers:
-- an `Int`-shaped value whose order and equality are its word's.
isWordTag : String -> Bool
isWordTag tag = tag == "Char" || tag == "Bool" || isTaggedFixedHead tag

-- What the walk for runtime helpers knows of the program: its types, whether its values
-- are references, and whether it has strings.
data HelperWalk = HelperWalk {
  types : WasmTypeContext,
  refMode : Bool,
  strings : Bool,
}

hBind : HelperWalk -> Env -> HelperAcc -> CBind -> HelperAcc
hBind walk env acc (CBind name clauses loc _) =
  let acc =
    if walk.refMode
      && name /= "main"
      && (multiOrPatternClauses clauses
        || any (c => exprHasFallthrough (clauseBodyOf c)) clauses) then
      locatedNonexh acc loc
    else
      acc
  fold (hClause walk env) acc clauses

hClause : HelperWalk -> Env -> HelperAcc -> CClause -> HelperAcc
hClause walk env acc (CClause pats body) =
  hExpr
    walk
    (fold (hPat walk.refMode) acc pats)
    (fold (flip envBindPat) env pats)
    body

hImpl : HelperWalk -> HelperAcc -> CImplEntry -> HelperAcc
hImpl walk acc (CImplEntry _ _ _ body) = match body
  CImplTagged _ _ _ _ _ pats b => hClause walk envEmpty acc (CClause pats b)
  CImplDefault _ _ _ _ _ pats b => hClause walk envEmpty acc (CClause pats b)

implFailureRoots : HelperAcc -> List CImplEntry -> HelperAcc
implFailureRoots acc entries =
  let groups =
    fold
      (index (CImplEntry method _ _ body) =>
        let (key, clause) = match body
          CImplTagged _ key _ _ _ pats b => (key, CClause pats b)
          CImplDefault _ _ key _ _ pats b => (key, CClause pats b)
        let groupKey = lenKey method ++ key
        omInsert
          groupKey
          (clause :: optionOr [] (omLookup groupKey index))
          index)
      omEmpty
      entries
  fold
    (a key =>
      let clauses = optionOr [] (omLookup key groups)
      if multiOrPatternClauses clauses
        || any (c => exprHasFallthrough (clauseBodyOf c)) clauses then
        needTrap a
      else
        a)
    acc
    (omKeys groups)

-- A lambda's parameters are tested ahead of its body, and a miss traps.
lamParamTrap : HelperAcc -> List Pat -> HelperAcc
lamParamTrap acc pats = if any isTestedParam pats then needTrap acc else acc

-- Whether matching a parameter against the pattern reads a tag or a literal: a
-- tuple has one shape, so only its elements can miss.
isTestedParam : Pat -> Bool
isTestedParam (PTuple ps) = any isTestedParam ps
isTestedParam (PAs _ _ _ p) = isTestedParam p
isTestedParam p = not (isPlainParam p)

localFunctionRoots : Bool -> HelperAcc -> List Pat -> CExpr -> HelperAcc
localFunctionRoots refMode acc pats body =
  if refMode
    && (multiOrPatternClauses [CClause pats body]
      || exprHasFallthrough body) then
    needTrap acc
  else
    acc

hPat : Bool -> HelperAcc -> Pat -> HelperAcc
hPat True acc (PLit (LString _)) = needMany acc [
  "strSearchRuntimeLines", "strLeafRuntimeLines", "ioStrRuntimeLines"
]
hPat refMode acc (PCon _ _ ps) = fold (hPat refMode) acc ps
hPat refMode acc (PTuple ps) =
  fold
    (hPat refMode)
    { acc |
      patternTuples =
        omInsert (intToString (listLen ps)) (listLen ps) acc.patternTuples,
    }
    ps
hPat refMode acc (PList ps) =
  fold (hPat refMode) { acc | patternList = True } ps
hPat refMode acc (PCons a b) =
  hPat refMode (hPat refMode { acc | patternList = True } a) b
hPat refMode acc (PAs _ _ _ p) = hPat refMode acc p
-- `PRec` of a declared record is rewritten to `PCon` (`rewriteProgramRecPats`),
-- `POr` is expanded into arm candidates (`lowerOrArms`) and desugar lifts `PAnn`
-- out, so none of them reaches a backend.
hPat _ acc (PVar _ _ _ | PWild | PLit _ | PRng _ _ _ | PRec _ _ _ _ | POr _ | PAnn _ _ | PLoc _ _) =
  acc

hExpr : HelperWalk -> HelperAcc -> Env -> CExpr -> HelperAcc
hExpr walk acc0 env0 ex0 = go acc0 env0 ex0
  where
    go acc env (CBinPrim op l r tag loc) =
      let branch =
        if walk.refMode then
          selectWasmBin walk.types walk.strings env op l r tag
        else
          "int"
      let acc =
        if branch == "compare" then
          need acc "valueEqRuntimeLines"
        else if branch == "compare-number" then
          need acc "valueCmpNumRuntimeLines"
        else if branch == "string" then
          need acc "strSearchRuntimeLines"
        else
          acc
      let acc =
        if startsWith "value-" branch then
          need acc ("value" ++ valueOpBlock op ++ "RuntimeLines")
        else
          acc
      let acc =
        if (branch == "int" && not (isTaggedFixedHead tag)
            || startsWith "value-" branch)
          && contains op ["+", "-", "*", "/"] then
          needInt acc (intOpName op)
        else
          acc
      let acc =
        if (op == "/" || op == "%") && branch /= "float" then
          locatedTrap acc loc
        else
          acc
      go (go acc env l) env r
    go acc env (CUnOp "-" x tag _) =
      let acc =
        if walk.refMode && negationStamp walk.types env tag x == RTFloat then
          acc
        else
          needInt acc "neg"
      go acc env x
    go acc env (app@(CApp f args (CallSite _ _ loc))) =
      let acc =
        if walk.refMode
          && appUsesClosures
            walk.types.fnNames
            walk.types.ctorArities
            env
            app then
          need acc "closApplyLines"
        else
          acc
      let acc = match f
        CVar name _ => runtimeRoots walk.types acc loc name args
        _ => acc
      fold
        (a x => go a env x)
        (match f
          CVar _ _ => acc
          _ => go acc env f)
        args
    go acc env (CVar name _) =
      let acc =
        if walk.refMode
          && not (envHas name env)
          && (omHasKey name walk.types.fnNames
            || externNeedsClosure walk.types name) then
          need acc "closApplyLines"
        else
          acc
      runtimeRoots walk.types acc noDeclLoc name []
    go acc _ (CMethod _ _)
      | walk.refMode = need acc "closApplyLines"
    go acc _ (CDict _ _)
      | walk.refMode = need acc "closApplyLines"
    go acc env (CLam pats b) =
      go
        (fold
          (hPat walk.refMode)
          (if walk.refMode then
            need (lamParamTrap acc pats) "closApplyLines"
          else
            acc)
          pats)
        (fold (flip envBindPat) env pats)
        b
    go acc env (CIf c t f) = fold (a x => go a env x) acc [c, t, f]
    go acc env (CLet recFlag pat a b) =
      let inner = envBindPat pat env
      let acc = match (recFlag, pat, a)
        (True, PVar _ _ _, CLam pats body) =>
          localFunctionRoots walk.refMode acc pats body
        _ => acc
      go
        (go (hPat walk.refMode acc pat) (if recFlag then inner else env) a)
        inner
        b
    go acc env (CLetGroup binds b) =
      let inner = envBindGroups binds env
      let acc =
        fold
          (a (CBind _ cs loc bid) =>
            hBind walk inner a (CBind "$local" cs loc bid))
          acc
          binds
      go acc inner b
    go acc env (CBlock stmts) = hStmts walk acc env stmts
    go acc env (CDecision scrut arms tree) =
      hTree walk.refMode (fold (hArm walk env) (go acc env scrut) arms) tree
    go acc env (CMatch scrut arms) =
      fold (hArm walk env) (go acc env scrut) arms
    go acc env (CTuple xs) = fold (a x => go a env x) acc xs
    go acc env (CList xs) = fold (a x => go a env x) acc xs
    go acc env (CArray xs) = fold (a x => go a env x) acc xs
    go acc env (CRangeList lo hi _) = fold (a x => go a env x) acc [lo, hi]
    go acc env (CRangeArray lo hi _) = fold (a x => go a env x) acc [lo, hi]
    go acc env (CRecord _ fs) = fold (a (CField _ _ x) => go a env x) acc fs
    go acc env (CFieldAccess x "value" "" _) = go { acc | refRead = True } env x
    go acc env (CFieldAccess x _ _ _) = go acc env x
    go acc env (CRecordUpdate _ x fs) =
      fold (a (CField _ _ e) => go a env e) (go acc env x) fs
    go acc env (CVariantUpdate _ x fs) =
      fold (a (CField _ _ e) => go a env e) (go acc env x) fs
    go acc env (CUnOp _ x _ _) = go acc env x
    go acc env (CStatic e) = go acc env e
    go acc _ (CLit _ | CMethod _ _ | CDict _ _) = acc

externNeedsClosure : WasmTypeContext -> String -> Bool
externNeedsClosure ctx symbol = match omLookup symbol ctx.externFacts
  Some fact => match (
    externRuntimeKey ctx.externFacts symbol,
    fact.callableShape,
  )
    (Some key, Some shape) =>
      shape.loweredCoreArity > 0
        && (match wasmFamily key
          Some family => isWasmExternFamily family
          None => False)
    (None, _) => True
    _ => False
  None => False

hStmts : HelperWalk -> HelperAcc -> Env -> List CStmt -> HelperAcc
hStmts walk acc0 env0 xs0 = go acc0 env0 xs0
  where
    go acc _ [] = acc
    go acc env ((CSLet recFlag (pat@(PVar _ _ _)) (lam@(CLam pats body))) :: rest) =
      let inner = envBindPat pat env
      go
        (hExpr
          walk
          (localFunctionRoots walk.refMode acc pats body)
          (if recFlag then inner else env)
          lam)
        inner
        rest
    go acc env ((CSLet recFlag pat x) :: rest) =
      let inner = envBindPat pat env
      go
        (hExpr
          walk
          (hPat walk.refMode acc pat)
          (if recFlag then inner else env)
          x)
        inner
        rest
    go acc env ((CSExpr x) :: rest) = go (hExpr walk acc env x) env rest
    go acc env ((CSAssign _ x) :: rest) = go (hExpr walk acc env x) env rest

hArm : HelperWalk -> Env -> HelperAcc -> CArm -> HelperAcc
hArm walk env acc (CArm pat guards b) =
  let (acc, inner) = hGuards walk env acc pat guards
  hExpr walk acc inner b
hArm walk env acc (CArmAlt pat guards _) = fst (hGuards walk env acc pat guards)

-- an arm's pattern and guards, and the scope its body sees
hGuards : HelperWalk ->
  Env ->
  HelperAcc ->
  Pat ->
  List CGuard ->
  (HelperAcc, Env)
hGuards walk env acc pat guards =
  fold
    ((a, scope) g => match g
      CGBool x => (hExpr walk a scope x, scope)
      CGBind p x => (
        hExpr walk (hPat walk.refMode a p) scope x,
        envBindPat p scope,
      ))
    (hPat walk.refMode acc pat, envBindPat pat env)
    guards

hTree : Bool -> HelperAcc -> CTree -> HelperAcc
hTree True acc (CTFail (LetRefuted loc)) = locatedTrap acc loc
hTree True acc (CTFail (VariantMiss loc _)) = locatedTrap acc loc
hTree True acc (CTFail (NoArm loc)) = locatedNonexh acc loc
hTree refMode acc (CTGuard _ t) = hTree refMode acc t
hTree refMode acc (CTDrop t) = hTree refMode acc t
hTree refMode acc (CTSwitch branches dft) =
  hTree refMode (fold (hBranch refMode) acc branches) dft
hTree _ acc (CTFail _ | CTLeaf _) = acc

hBranch : Bool -> HelperAcc -> CTBranch -> HelperAcc
hBranch refMode acc (CTBranch head tree) =
  let acc = match head
    HLit lit => hPat refMode acc (PLit lit)
    HCons => { acc | patternList = True }
    HNil => { acc | patternList = True }
    HTuple n =>
      { acc | patternTuples = omInsert (intToString n) n acc.patternTuples }
    _ => acc
  hTree refMode acc tree

locatedTrap : HelperAcc -> Loc -> HelperAcc
locatedTrap acc loc = if sitePackable loc then needSite acc else needTrap acc

locatedNonexh : HelperAcc -> Loc -> HelperAcc
locatedNonexh acc loc =
  if sitePackable loc then { needSite acc | nonexh = True } else needTrap acc

-- The externs whose size or offset argument `argCheckRuntimeLines` checks.
argCheckedExterns : List String
argCheckedExterns = [
  "arrayMake",
  "arrayMakeWith",
  "byteBlockMake",
  "byteBlockCopyUnsafe",
  "bytesToFloat64",
]

-- The externs with an `Int` argument `$mdk_int_i32` narrows (`AsI32`);
-- `stringSliceBytes` is one too, named by its own arm of `runtimeRoots`.
i32ArgExterns : List String
i32ArgExterns = [
  "stringSlice",
  "stringCodepointAtByte",
  "stringFindBytesFrom",
  "floatToFixed",
  "floatToSignificant",
  "byteBlockGetUnsafe",
  "byteBlockSetUnsafe",
  "byteBlockBlit",
]

runtimeRoots : WasmTypeContext ->
  HelperAcc ->
  Loc ->
  String ->
  List CExpr ->
  HelperAcc
runtimeRoots ctx acc loc symbol args =
  match externRuntimeKey ctx.externFacts symbol
    Some key if contains key ["shiftLeft", "intShiftLeft"] => needInt acc "left"
    Some key if contains key ["shiftRight", "intShiftRight"] =>
      needInt acc "right"
    Some "panic" => locatedTrap acc loc
    Some key if contains key argCheckedExterns =>
      need (needTrap acc) "argCheckRuntimeLines"
    Some key if contains key i32ArgExterns => need acc "intI32RuntimeLines"
    Some "stringSliceBytes" =>
      needMany (needSite acc) ["strSliceAtRuntimeLines", "intI32RuntimeLines"]
    Some "indexError" => locatedTrap acc loc
    Some key if key == "indexErrorAt" || key == "sliceError" =>
      need (locatedTrap acc loc) "trapIntRuntimeLines"
    Some key if key == "indexErrorAtSite" || key == "panicAt" =>
      let acc =
        if key == "indexErrorAtSite" then
          need (needTrap acc) "trapIntRuntimeLines"
        else
          needTrap acc
      match args
        (CLit (LInt 0)) :: _ => acc
        _ => needSite acc
    _ => acc

intOpName : String -> String
intOpName "+" = "add"
intOpName "-" = "sub"
intOpName "*" = "mul"
intOpName _ = "div"

valueOpBlock : String -> String
valueOpBlock "+" = "Add"
valueOpBlock "-" = "Sub"
valueOpBlock "*" = "Mul"
valueOpBlock "/" = "Div"
valueOpBlock _ = "Mod"

printRoots : WasmTypeContext ->
  Option EntryFact ->
  List CBind ->
  HelperAcc ->
  HelperAcc
printRoots ctx outcome groups acc =
  let body = filterMap mainBodyD groups
  match body
    e :: _ =>
      let own = varStamp ctx envEmpty "main"
      let stamp = match outcome
        Some fact if fact.entryMainIsUnit => RTUnit
        Some fact if fact.entryMainIsFloat => RTFloat
        _ => if own == RTValue then cexprStamp ctx envEmpty e else own
      if stamp == RTFloat then
        needMany acc ["floatRuntimeLines", "ioStrRuntimeLines"]
      else if stamp == RTChar then
        needMany acc ["ioStrRuntimeLines", "strLeafRuntimeLines"]
      else
        acc
    [] => acc

mainBodyD : CBind -> Option CExpr
mainBodyD (CBind "main" [CClause [] e] _ _) = Some e
mainBodyD _ = None

representationOf : WasmDemand -> Bool -> HelperAcc -> WasmDemand
representationOf source str acc =
  let types = flatMap helperTypes (omKeys acc.helpers)
  let uses =
    if str || contains "str" types || contains "u8arr" types then
      addUse source.uses UseStr
    else
      source.uses
  let uses = if contains "arr" types then addUse uses UseArray else uses
  let uses =
    if acc.patternList || contains "C_Cons" types then
      addUse uses UseList
    else
      uses
  let seen = omFromNames (map intToString source.tupleArities) omEmpty
  let extraTuples =
    filterMap
      (k => if omHasKey k seen then None else omLookup k acc.patternTuples)
      (omKeys acc.patternTuples)
  { source |
    uses = uses,
    refBox = source.refBox || acc.refRead || contains "refbox" types,
    tupleArities = source.tupleArities ++ extraTuples,
  }

export
reservedTypeRootName : String -> String
reservedTypeRootName name = "T_" ++ injectiveIdent name

physicalTypes : ConstructorFacts ->
  CProgram ->
  Bool ->
  Bool ->
  WasmDemand ->
  List String
physicalTypes _ _ False _ _ = ["boxint", "float"]
physicalTypes constructors (cp@(CProgram _ _ ctorTypes _ _ _)) True clos rep =
  omKeys
    (omFromNames
      ([
          "boxint", "float", "dictarr", "slotarr", "dict", "T_Option", "C_Some",
          "T_Result", "C_Ok", "C_Err", "T_Ordering"
        ]
        ++ map slotTypeName (slotTypeArities cp)
        ++ (if clos then closPhysicalTypes else [])
        ++ (if hasUse rep UseStr then ["str", "u8arr"] else [])
        ++ (if hasUse rep UseList then ["T_List", "C_Cons"] else [])
        ++ flatMap
          (n => [
            reservedTypeRootName ("$Tuple" ++ intToString n),
            "C_Tup" ++ intToString n,
          ])
          rep.tupleArities
        ++ (if hasUse rep UseArray then ["arr"] else [])
        ++ (if rep.refBox then ["refbox"] else [])
        ++ (if hasUse rep UseU64 then ["u64"] else [])
        ++ (if hasUse rep UseI64 then ["i64"] else [])
        ++ flatMap
          ((ctor, ty) =>
            if contains ty ["Option", "Result", "Ordering"]
              || isSome (declaredRuntimeType constructors ty) then
              []
            else
              [WN.wasmName (WN.WUserType ty)]
                ++ (if optionOr 0 (declaredCtorArity constructors ctor) > 0 then
                  [WN.wasmName (WN.WConstructorType ctor)]
                else
                  []))
          ctorTypes)
      omEmpty)

-- The types every program with closures declares for them.  The rest depend on the
-- closures it makes (`closureTypes`).
closPhysicalTypes : List String
closPhysicalTypes = ["argarr", "clos"]

-- The widest slot function type the type section declares.
export
slotTypeMax : Int
slotTypeMax = 64

-- The distinct slot arities of the program's interface methods, ascending, for
-- a program that fills a slot, which only an impl does, or calls one: a function
-- that takes a dictionary can outlive every impl.
slotTypeArities : CProgram -> List Int
slotTypeArities (CProgram binds _ _ impls mctx facts) =
  if isEmptyL impls && not (any bindCallsMethod binds) then
    []
  else
    let contexts = omFromPairs mctx omEmpty
    let arities = map (slotArityOfFact contexts) facts.factMethodResults
    filterList (n => anyList (== n) arities) [1..=slotTypeMax]

bindCallsMethod : CBind -> Bool
bindCallsMethod = CW.foldBindBodies (seen e => seen || isMethodRef e) False

isMethodRef : CExpr -> Bool
isMethodRef (CMethod _ _) = True
isMethodRef _ = False

slotArityOfFact : OrdMap Int -> MethodResultFact -> Int
slotArityOfFact contexts row =
  1
    + optionOr 0 (omLookup (ifaceMethodArityKey row.iface row.method) contexts)
    + row.valueArity

addUse : List WasmUse -> WasmUse -> List WasmUse
addUse uses use = if any (== use) uses then uses else use :: uses

export
helperOrder : List String
helperOrder = [
  "closApplyLines",
  "ioRuntimeLines",
  "ioStrRuntimeLines",
  "strLeafRuntimeLines",
  "strConcatRuntimeLines",
  "appendRuntimeLines",
  "valueEqRuntimeLines",
  "valueAddRuntimeLines",
  "valueSubRuntimeLines",
  "valueMulRuntimeLines",
  "valueDivRuntimeLines",
  "valueModRuntimeLines",
  "valueCmpNumRuntimeLines",
  "u64RuntimeLines",
  "i64RuntimeLines",
  "stderrRuntimeLines",
  "rngRuntimeLines",
  "hashRuntimeLines",
  "hashStringRuntimeLines",
  "floatRemRuntimeLines",
  "floatRuntimeLines",
  "hashFloatRuntimeLines",
  "randomFloatRuntimeLines",
  "strSearchRuntimeLines",
  "strToIntRuntimeLines",
  "strReverseRuntimeLines",
  "strJoinRuntimeLines",
  "utf8LossyRuntimeLines",
  "strCodecRuntimeLines",
  "byteBlockRuntimeLines",
  "charFromCodeRuntimeLines",
  "charClassRuntimeLines",
  "readJobRuntimeLines",
  "ioPushPathLines",
  "ioPushPathMoreLines",
  "ioPushGrantLines",
  "ioPushGrantMoreLines",
  "ioResultLines",
  "ioRefusedPanicLines",
  "ioReadFileLines",
  "ioFetchTextLines",
  "ioFileExistsLines",
  "ioPathEntryExistsLines",
  "ioCanonicalizeLines",
  "ioWriteFileLines",
  "ioAppendFileLines",
  "ioRenameLines",
  "ioListDirLines",
  "ioStatFileLines",
  "ioMakeDirLines",
  "ioCreatePrivateEntryLines",
  "ioRemoveFileLines",
  "ioRemoveDirLines",
  "ioFsyncLines",
  "ioFileModeLines",
  "ioWriteFileModeLines",
  "ioIsSymlinkLines",
  "ioSetFileModeLines",
  "ioMakeTempDirLines",
  "ioReadLinkLines",
  "ioCreateSymlinkLines",
  "ioSetModifiedTimeLines",
  "ioGetEnvLines",
  "ioReadLineLines",
  "ioReadAllLines",
  "ioReadAllBytesLines",
  "ioReadExactlyLines",
  "ioExecutablePathLines",
  "jsffiArrayLines",
  "jsffiResultStrLines",
  "ioArgsLines",
  "writeFileBytesLines",
  "osEntropyLines",
  "readFileBytesLines",
  "copyFileLines",
  "floatStrLines",
  "floatFixedLines",
  "floatSigLines",
  "stderrWordLines",
  "trapIntRuntimeLines",
  "intRuntimeLines",
  "siteRuntimeLines",
  "strSliceAtRuntimeLines",
  "argCheckRuntimeLines",
  "intI32RuntimeLines",
]

-- What a helper block's text holds that another function can name: the
-- functions it defines, each with the operand count a call of it supplies, and
-- the functions outside the block it calls.  The emitter declares these before
-- any body (`declarePlannedHelpers`, wasm_preamble.mdk); the sibling test
-- `wasm_preamble_test.mdk` holds each row to the text the block renders.
public export data HelperManifest =
  HelperManifest (List (String, Int)) (List String) (List (WasmSymbol, Int))
  deriving (Eq, Debug)

helperFunctions : List (String, Int) -> List String -> HelperManifest
helperFunctions defines calls = HelperManifest defines calls []

-- [name]'s manifest as [plan] selects its text.
export
helperManifest : WasmDemandPlan -> String -> HelperManifest
helperManifest plan name =
  let (HelperManifest defines calls _) =
    if name == "closApplyLines" then
      closApplyManifest (closureReach plan.closureUse)
    else
      helperManifestWith
        (hasWasmHelper plan "i64RuntimeLines")
        plan.intHelpers
        plan.nonexhaustiveRuntime
        name
  HelperManifest defines calls (helperNamedUses plan name)

closApplyManifest : ClosureReach -> HelperManifest
closApplyManifest reach =
  let codes = partialCodes reach
  let applied = ascending reach.use.applied
  helperFunctions
    (map (n => (n, 2)) (filterList (== "mdk_pap") codes)
      ++ (if appliesArray reach then [("__mdk_apply", 2)] else [])
      ++ map (n => ("mdk_ap" ++ intToString n, n + 1)) applied
      ++ map
        (n => ("mdk_pap" ++ intToString n, n + 1))
        (filterList isDirectArity (partialCounts reach)))
    []

helperManifestWith : Bool -> List String -> Bool -> String -> HelperManifest
helperManifestWith _ _ _ "closApplyLines" =
  closApplyManifest (closureReach everyClosureUse)
helperManifestWith _ _ _ "ioRuntimeLines" =
  helperFunctions
    [
      ("mdk_unbox_int", 1),
      ("mdk_box_int", 1),
      ("mdk_box_wide_int", 1),
      ("mdk_write_digits", 1),
      ("mdk_print_int", 1),
      ("mdk_print_bool", 1),
    ]
    ["mdk_write_byte"]
helperManifestWith _ _ _ "ioStrRuntimeLines" =
  helperFunctions
    [
      ("mdk_u8_word", 2),
      ("mdk_print_bytes", 1),
      ("mdk_print_str", 1),
      ("mdk_print_strln", 1),
      ("mdk_int_to_str", 1),
    ]
    ["mdk_write_words", "mdk_write_byte"]
helperManifestWith _ _ _ "strLeafRuntimeLines" =
  helperFunctions
    [
      ("mdk_cp_count", 2),
      ("mdk_byte_off", 3),
      ("mdk_str_append", 2),
      ("mdk_char_to_str", 1),
      ("mdk_str_slice", 3),
      ("mdk_str_cp_at_byte", 2),
      ("mdk_str_slice_bytes", 3),
      ("mdk_str_upper", 1),
      ("mdk_str_lower", 1),
      ("mdk_dbg_esc_byte", 4),
      ("mdk_dbg_quote", 2),
      ("mdk_debug_string_lit", 1),
      ("mdk_debug_char_lit", 1),
      ("mdk_bytes_match_at", 3),
      ("mdk_str_starts_with", 2),
      ("mdk_str_ends_with", 2),
    ]
    []
helperManifestWith _ _ _ "strConcatRuntimeLines" =
  helperFunctions [("mdk_str_concat", 1)] []
helperManifestWith _ _ _ "appendRuntimeLines" =
  helperFunctions [("mdk_append", 2)] ["mdk_str_append"]
helperManifestWith _ _ _ "valueEqRuntimeLines" =
  helperFunctions
    [
      ("mdk_value_eq", 2),
      ("mdk_value_cmp", 2),
      ("mdk_value_lt", 2),
      ("mdk_value_le", 2),
      ("mdk_value_gt", 2),
      ("mdk_value_ge", 2),
    ]
    ["mdk_str_cmp", "mdk_str_eq", "mdk_unbox_int"]
helperManifestWith _ _ _ "valueAddRuntimeLines" =
  valueArithManifest "add" ["mdk_int_add"]
helperManifestWith _ _ _ "valueSubRuntimeLines" =
  valueArithManifest "sub" ["mdk_int_sub"]
helperManifestWith _ _ _ "valueMulRuntimeLines" =
  valueArithManifest "mul" ["mdk_int_mul"]
helperManifestWith i64 _ _ "valueDivRuntimeLines" =
  valueArithManifest
    "div"
    (["mdk_int_div", "mdk_write_err_word"]
      ++ (if i64 then ["mdk_i64_div"] else []))
helperManifestWith _ _ _ "valueModRuntimeLines" =
  valueArithManifest "mod" ["mdk_float_rem", "mdk_write_err_word"]
helperManifestWith _ _ _ "valueCmpNumRuntimeLines" =
  helperFunctions
    [
      ("mdk_value_eq_num", 2),
      ("mdk_value_cmp_num", 2),
      ("mdk_value_lt_num", 2),
      ("mdk_value_le_num", 2),
      ("mdk_value_gt_num", 2),
      ("mdk_value_ge_num", 2),
    ]
    ["mdk_unbox_int"]
helperManifestWith _ _ _ "u64RuntimeLines" =
  helperFunctions
    [("mdk_u64_shl", 2), ("mdk_u64_shr", 2), ("mdk_u64_mulhi", 2)]
    []
helperManifestWith _ _ _ "i64RuntimeLines" =
  helperFunctions [("mdk_i64_div", 2)] []
helperManifestWith _ _ _ "stderrRuntimeLines" =
  helperFunctions
    [("mdk_eprint_str", 1), ("mdk_eprint_strln", 1), ("mdk_eprint_bytes", 1)]
    ["mdk_write_err_byte"]
helperManifestWith _ _ _ "rngRuntimeLines" =
  helperFunctions
    [
      ("mdk_rng_ensure", 0),
      ("mdk_next_u64", 0),
      ("mdk_random_int", 2),
      ("mdk_random_bool", 0),
      ("mdk_random_char", 0),
    ]
    ["mdk_rng_seed"]
helperManifestWith _ _ _ "hashRuntimeLines" =
  helperFunctions
    [("mdk_hash_mix64", 1), ("mdk_hash_int", 1), ("mdk_hash_bool", 1)]
    []
helperManifestWith _ _ _ "hashStringRuntimeLines" =
  helperFunctions [("mdk_hash_string", 1)] []
helperManifestWith _ _ _ "floatRemRuntimeLines" =
  helperFunctions [("mdk_float_rem", 2)] []
helperManifestWith _ _ _ "floatRuntimeLines" =
  helperFunctions
    [
      ("mdk_int_to_float", 1),
      ("mdk_float_to_int", 1),
      ("mdk_round", 1),
      ("mdk_float_to_str", 1),
    ]
    ["mdk_float_fmt", "mdk_float_fmt_byte"]
helperManifestWith _ _ _ "hashFloatRuntimeLines" =
  helperFunctions [("mdk_hash_float", 1)] ["mdk_hash_mix64"]
helperManifestWith _ _ _ "randomFloatRuntimeLines" =
  helperFunctions [("mdk_random_float", 0)] ["mdk_next_u64"]
helperManifestWith _ _ _ "strSearchRuntimeLines" =
  helperFunctions
    [
      ("mdk_str_index_of", 2),
      ("mdk_str_count_occ", 2),
      ("mdk_str_find_from", 3),
      ("mdk_str_last_index_of", 2),
      ("mdk_str_eq", 2),
      ("mdk_str_cmp", 2),
      ("mdk_str_compare", 2),
    ]
    ["mdk_cp_count", "mdk_bytes_match_at"]
helperManifestWith _ _ _ "strToIntRuntimeLines" =
  helperFunctions [("mdk_str_to_int", 1)] ["mdk_box_int"]
helperManifestWith _ _ _ "strReverseRuntimeLines" =
  helperFunctions [("mdk_str_reverse", 1)] []
helperManifestWith _ _ _ "strJoinRuntimeLines" =
  helperFunctions [("mdk_str_join", 2)] []
helperManifestWith _ _ _ "utf8LossyRuntimeLines" =
  helperFunctions
    [
      ("mdk_utf8_step", 3),
      ("mdk_utf8_valid_count", 1),
      ("mdk_u8_to_str_lossy", 1),
    ]
    []
helperManifestWith _ _ _ "strCodecRuntimeLines" =
  helperFunctions
    [
      ("mdk_str_to_chars", 1),
      ("mdk_utf8_nbytes", 1),
      ("mdk_utf8_emit_at", 3),
      ("mdk_chars_to_str", 1),
      ("mdk_str_to_utf8_bytes", 1),
      ("mdk_utf8_bytes_to_str", 1),
    ]
    ["mdk_unbox_int", "mdk_u8_to_str_lossy"]
helperManifestWith _ _ _ "byteBlockRuntimeLines" =
  helperFunctions
    [
      ("mdk_bb_copy", 2),
      ("mdk_bb_from_int_array", 1),
      ("mdk_bb_to_int_array", 1),
      ("mdk_bb_from_string", 1),
      ("mdk_bb_to_string", 1),
      ("mdk_bb_write_stdout", 1),
      ("mdk_sha_get", 2),
      ("mdk_sha_set", 3),
      ("mdk_sha_k", 1),
      ("mdk_sha_block", 4),
      ("mdk_sha256", 1),
    ]
    ["mdk_unbox_int", "mdk_u8_to_str_lossy", "mdk_print_bytes"]
helperManifestWith _ _ _ "charFromCodeRuntimeLines" =
  helperFunctions [("mdk_char_from_code", 1)] []
helperManifestWith _ _ _ "charClassRuntimeLines" =
  helperFunctions
    [
      ("mdk_char_is_alpha", 1),
      ("mdk_char_is_space", 1),
      ("mdk_char_is_upper", 1),
      ("mdk_char_is_lower", 1),
      ("mdk_char_is_punct", 1),
      ("mdk_char_to_upper", 1),
      ("mdk_char_to_lower", 1),
    ]
    []
helperManifestWith _ _ _ "readJobRuntimeLines" =
  helperFunctions [("mdk_read_job_take", 1), ("mdk_read_job_cancel", 1)] []
helperManifestWith _ _ _ "ioPushPathLines" =
  helperFunctions [("mdk_push_path", 1)] ["mdk_path_reset", "mdk_path_push"]
helperManifestWith _ _ _ "ioPushPathMoreLines" =
  helperFunctions [("mdk_push_path_more", 1)] ["mdk_path_push"]
helperManifestWith _ _ _ "ioPushGrantLines" =
  helperFunctions [("mdk_push_grant", 1)] ["mdk_grant_reset", "mdk_grant_push"]
helperManifestWith _ _ _ "ioPushGrantMoreLines" =
  helperFunctions [("mdk_push_grant_more", 1)] ["mdk_grant_push"]
helperManifestWith _ _ _ "ioResultLines" =
  helperFunctions
    [("mdk_io_result_bytes", 1), ("mdk_io_result_to_str", 0)]
    ["mdk_result_len", "mdk_result_word", "mdk_u8_to_str_lossy"]
helperManifestWith _ _ _ "ioRefusedPanicLines" =
  helperFunctions
    [("mdk_refused_panic", 0), ("mdk_err_u8arr", 1)]
    ["mdk_io_result_bytes", "mdk_write_err_byte"]
helperManifestWith _ _ _ "ioReadFileLines" =
  helperFunctions
    [("mdk_str_not_utf8", 1), ("mdk_read_file_io", 2)]
    (grantedPathCalls [
      "mdk_read_file", "mdk_io_result_bytes", "mdk_utf8_valid_count"
    ])
helperManifestWith _ _ _ "ioFetchTextLines" =
  helperFunctions
    [("mdk_fetch_text_io", 2)]
    (grantedPathCalls ["mdk_fetch_text"])
helperManifestWith _ _ _ "ioFileExistsLines" =
  helperFunctions
    [("mdk_file_exists_io", 2)]
    ["mdk_push_grant", "mdk_push_path", "mdk_file_exists", "mdk_refused_panic"]
helperManifestWith _ _ _ "ioPathEntryExistsLines" =
  helperFunctions
    [("mdk_path_entry_exists_io", 2)]
    [
      "mdk_push_grant", "mdk_push_path", "mdk_path_entry_exists",
      "mdk_refused_panic"
    ]
helperManifestWith _ _ _ "ioCanonicalizeLines" =
  helperFunctions
    [("mdk_canonicalize_path_io", 2)]
    (grantedPathCalls ["mdk_canonicalize_path"])
helperManifestWith _ _ _ "ioWriteFileLines" =
  helperFunctions [("mdk_write_file_io", 3)] (writtenPathCalls "mdk_write_file")
helperManifestWith _ _ _ "ioAppendFileLines" =
  helperFunctions
    [("mdk_append_file_io", 3)]
    (writtenPathCalls "mdk_append_file")
helperManifestWith _ _ _ "ioRenameLines" =
  helperFunctions
    [("mdk_rename_io", 4)]
    (grantedPathCalls [
      "mdk_grant_push", "mdk_push_grant_more", "mdk_push_path_more",
      "mdk_rename"
    ])
helperManifestWith _ _ _ "ioListDirLines" =
  helperFunctions
    [("mdk_list_dir_io", 2)]
    (grantedPathCalls [
      "mdk_list_dir", "mdk_io_result_bytes", "mdk_u8_to_str_lossy"
    ])
helperManifestWith _ _ _ "ioStatFileLines" =
  helperFunctions
    [("mdk_stat_file_io", 2)]
    (grantedPathCalls ["mdk_stat_file", "mdk_box_int", "mdk_stat_field"])
helperManifestWith _ _ _ "ioCreatePrivateEntryLines" =
  helperFunctions
    [("mdk_create_private_entry_io", 3)]
    (grantedPathCalls ["mdk_create_private_entry"])
helperManifestWith _ _ _ "ioMakeDirLines" =
  helperFunctions [("mdk_make_dir_io", 2)] (grantedPathCalls ["mdk_make_dir"])
helperManifestWith _ _ _ "ioRemoveFileLines" =
  helperFunctions
    [("mdk_remove_file_io", 2)]
    (grantedPathCalls ["mdk_remove_file"])
helperManifestWith _ _ _ "ioRemoveDirLines" =
  helperFunctions
    [("mdk_remove_dir_io", 2)]
    (grantedPathCalls ["mdk_remove_dir"])
helperManifestWith _ _ _ "ioFsyncLines" =
  helperFunctions [("mdk_fsync_io", 2)] (grantedPathCalls ["mdk_fsync"])
helperManifestWith _ _ _ "ioFileModeLines" =
  helperFunctions
    [("mdk_file_mode_io", 2)]
    (grantedPathCalls ["mdk_file_mode", "mdk_box_int", "mdk_stat_field"])
helperManifestWith _ _ _ "ioWriteFileModeLines" =
  helperFunctions
    [("mdk_write_file_mode_io", 4)]
    ("mdk_unbox_int" :: writtenPathCalls "mdk_write_file_mode")
helperManifestWith _ _ _ "ioIsSymlinkLines" =
  helperFunctions
    [("mdk_is_symlink_io", 2)]
    (grantedPathCalls ["mdk_is_symlink"])
helperManifestWith _ _ _ "ioSetFileModeLines" =
  helperFunctions
    [("mdk_set_file_mode_io", 3)]
    ("mdk_unbox_int" :: grantedPathCalls ["mdk_set_file_mode"])
helperManifestWith _ _ _ "ioMakeTempDirLines" =
  helperFunctions
    [("mdk_make_temp_dir_io", 1)]
    ["mdk_push_path", "mdk_make_temp_dir", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "ioReadLinkLines" =
  helperFunctions [("mdk_read_link_io", 2)] (grantedPathCalls ["mdk_read_link"])
helperManifestWith _ _ _ "ioCreateSymlinkLines" =
  helperFunctions
    [("mdk_create_symlink_io", 3)]
    (grantedPathCalls ["mdk_push_path_more", "mdk_create_symlink"])
helperManifestWith _ _ _ "ioSetModifiedTimeLines" =
  helperFunctions
    [("mdk_set_modified_time_io", 3)]
    (grantedPathCalls ["mdk_set_modified_time"])
helperManifestWith _ _ _ "ioGetEnvLines" =
  helperFunctions
    [("mdk_get_env_io", 1)]
    ["mdk_push_path", "mdk_get_env", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "ioReadLineLines" =
  helperFunctions
    [("mdk_read_line_io", 0), ("mdk_read_line_opt_io", 0)]
    ["mdk_read_line", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "ioReadAllLines" =
  helperFunctions
    [("mdk_read_all_io", 0)]
    ["mdk_read_all", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "ioReadAllBytesLines" =
  helperFunctions
    [("mdk_read_all_bytes_io", 0)]
    ["mdk_read_all", "mdk_io_result_bytes"]
helperManifestWith _ _ _ "ioReadExactlyLines" =
  helperFunctions
    [("mdk_read_exactly_io", 1)]
    ["mdk_read_exactly", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "ioExecutablePathLines" =
  helperFunctions
    [("mdk_executable_path_io", 0)]
    ["mdk_executable_path", "mdk_io_result_to_str"]
helperManifestWith _ _ _ "jsffiArrayLines" =
  helperFunctions
    [
      ("mdk_jsffi_push_ints", 1),
      ("mdk_jsffi_result_i64", 1),
      ("mdk_jsffi_copy_back", 2),
    ]
    ["mdk_unbox_int", "mdk_path_push", "mdk_result_word", "mdk_box_int"]
helperManifestWith _ _ _ "jsffiResultStrLines" =
  helperFunctions
    [("mdk_jsffi_result_str", 1)]
    ["mdk_io_result_bytes", "mdk_u8_to_str_lossy"]
helperManifestWith _ _ _ "ioArgsLines" =
  helperFunctions
    [("mdk_arg_to_str", 1), ("mdk_args_io", 0)]
    ["mdk_arg_len", "mdk_arg_byte", "mdk_u8_to_str_lossy", "mdk_args_count"]
helperManifestWith _ _ _ "writeFileBytesLines" =
  helperFunctions
    [("mdk_write_file_bytes_io", 3)]
    ("mdk_unbox_int" :: writtenPathCalls "mdk_write_file_commit")
helperManifestWith _ _ _ "osEntropyLines" =
  helperFunctions
    [("mdk_os_entropy_io", 1)]
    ["mdk_os_entropy", "mdk_refused_panic", "mdk_io_result_bytes"]
helperManifestWith _ _ _ "copyFileLines" =
  helperFunctions
    [("mdk_copy_file_io", 4)]
    [
      "mdk_read_file_bytes_io",
      "mdk_write_file_bytes_io",
      "mdk_u8_to_str_lossy",
    ]
helperManifestWith _ _ _ "readFileBytesLines" =
  helperFunctions
    [("mdk_read_file_bytes_io", 2)]
    (grantedPathCalls ["mdk_read_file", "mdk_io_result_bytes"])
helperManifestWith _ _ _ "floatStrLines" =
  helperFunctions
    [("mdk_string_to_float", 1)]
    [
      "mdk_path_reset", "mdk_path_push", "mdk_str_to_float",
      "mdk_str_to_float_ok"
    ]
helperManifestWith _ _ _ "floatFixedLines" =
  helperFunctions
    [("mdk_float_to_fixed", 2)]
    ["mdk_float_fixed", "mdk_float_fixed_byte"]
helperManifestWith _ _ _ "floatSigLines" =
  helperFunctions
    [("mdk_float_to_significant", 2)]
    ["mdk_float_sig", "mdk_float_sig_byte"]
helperManifestWith _ _ _ "stderrWordLines" =
  helperFunctions [("mdk_write_err_word", 1)] ["mdk_write_err_byte"]
helperManifestWith _ _ _ "trapIntRuntimeLines" =
  helperFunctions
    [("mdk_write_err_digits", 1), ("mdk_write_err_int", 1)]
    ["mdk_write_err_byte"]
helperManifestWith _ ints _ "intRuntimeLines" = intHelperManifest ints
helperManifestWith _ _ nonexhaustive "siteRuntimeLines" = helperFunctions ((
    "mdk_write_err_loc",
    1,
  )
  :: (if nonexhaustive then [("mdk_trap_nonexh", 1)] else [])) [
  "mdk_write_err_byte", "mdk_write_err_int", "mdk_write_err_word"
]
helperManifestWith _ _ _ "strSliceAtRuntimeLines" =
  helperFunctions
    [("mdk_str_slice_bytes_at", 4)]
    ["mdk_str_slice_bytes", "mdk_write_err_loc", "mdk_write_err_word"]
helperManifestWith _ _ _ "argCheckRuntimeLines" =
  helperFunctions
    [("mdk_array_size", 1), ("mdk_bb_size", 1), ("mdk_float64_offset", 2)]
    ["mdk_unbox_int", "mdk_write_err_word", "mdk_write_err_int"]
helperManifestWith _ _ _ "intI32RuntimeLines" =
  helperFunctions [("mdk_int_i32", 1)] ["mdk_unbox_int"]
helperManifestWith _ _ _ name =
  panic ("internal error: unknown-wasm-helper-manifest: " ++ name)

export
helperFunctionNames : List String
helperFunctionNames =
  flatMap
    (name =>
      match (helperManifestWith
        True
        ["add", "sub", "mul", "div", "neg", "left", "right"]
        True
        name)
        HelperManifest defs _ _ => map fst defs)
    helperOrder

-- a `$mdk_value_<op>` helper: the Int arm through the box seam and [more]
valueArithManifest : String -> List String -> HelperManifest
valueArithManifest op more =
  helperFunctions
    [("mdk_value_" ++ op, 2)]
    (["mdk_box_int", "mdk_unbox_int"] ++ more)

-- an IO helper that pushes its grant and path, calls [rest], and returns its
-- result as a String
grantedPathCalls : List String -> List String
grantedPathCalls rest =
  ["mdk_push_grant", "mdk_push_path", "mdk_io_result_to_str"] ++ rest

-- an IO helper that also pushes the bytes it writes, then calls [commit]
writtenPathCalls : String -> List String
writtenPathCalls commit =
  grantedPathCalls ["mdk_write_file_reset", "mdk_write_file_push", commit]

-- `intRuntimeLines`' functions for the operators in [used]: the overflow writer
-- every checked operator calls, then the operators and the shifts, each in its
-- own fixed order.
intHelperManifest : List String -> HelperManifest
intHelperManifest used =
  let arith =
    filterList (op => contains op used) ["add", "sub", "mul", "div", "neg"]
  let shifts = filterList (dir => contains dir used) ["left", "right"]
  let core =
    if isEmptyL arith then
      []
    else
      [("mdk_int_operand", 1), ("mdk_int_overflow", 4)]
  let traps =
    if isEmptyL arith && isEmptyL shifts then
      []
    else
      ["mdk_write_err_byte", "mdk_write_err_int", "mdk_write_err_word"]
  helperFunctions
    (core
      ++ map intOpFunc arith
      ++ map (dir => ("mdk_shift_" ++ dir, 2)) shifts)
    (traps ++ (if isEmptyL arith then [] else ["mdk_write_err_loc"]))

intOpFunc : String -> (String, Int)
intOpFunc "neg" = ("mdk_int_neg", 2)
intOpFunc op = ("mdk_int_" ++ op, 3)

-- The types a helper that returns `Ok`/`Err` over one string uses once each.
resultStrUses : List (WasmSymbol, Int)
resultStrUses =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 1)]

-- Counts include signatures, locals and instructions, so repeated uses cannot
-- disappear behind a set-valued dependency. These rows never read rendered text.
helperNamedUses : WasmDemandPlan -> String -> List (WasmSymbol, Int)
-- The counts are those of `everyClosureUse`; a narrower one names fewer types.
helperNamedUses plan "closApplyLines" =
  let declared =
    closPhysicalTypes ++ closureTypes (closureReach plan.closureUse)
  map
    ((name, count) => (WasmType name, count))
    (filterList
      ((name, _) => contains name declared)
      [
        ("argarr", 78),
        ("clos", 8),
        ("clos1", 8),
        ("clos2", 10),
        ("clos3", 12),
        ("clos4", 14),
        ("closn", 3),
        ("codety", 2),
        ("slot2", 3),
        ("slot3", 4),
        ("slot4", 5),
        ("slot5", 6),
      ])
helperNamedUses _ "ioRuntimeLines" = [(WasmType "boxint", 3)]
helperNamedUses _ "ioStrRuntimeLines" =
  [(WasmType "str", 5), (WasmType "u8arr", 7)]
helperNamedUses _ "strLeafRuntimeLines" =
  [(WasmType "str", 52), (WasmType "u8arr", 81)]
helperNamedUses _ "strConcatRuntimeLines" =
  [(WasmType "C_Cons", 9), (WasmType "str", 8), (WasmType "u8arr", 5)]
helperNamedUses _ "appendRuntimeLines" =
  [(WasmType "C_Cons", 15), (WasmType "str", 3)]
helperNamedUses _ "stderrRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 4)]
helperNamedUses _ "hashStringRuntimeLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 2)]
helperNamedUses _ "floatRuntimeLines" =
  [(WasmType "float", 4), (WasmType "str", 2), (WasmType "u8arr", 3)]
helperNamedUses _ "hashFloatRuntimeLines" = [(WasmType "float", 2)]
helperNamedUses _ "randomFloatRuntimeLines" = [(WasmType "float", 2)]
helperNamedUses _ "strSearchRuntimeLines" =
  [(WasmType "C_Some", 4), (WasmType "str", 27), (WasmType "u8arr", 18)]
helperNamedUses _ "strToIntRuntimeLines" =
  [(WasmType "C_Some", 1), (WasmType "str", 2), (WasmType "u8arr", 3)]
helperNamedUses _ "strReverseRuntimeLines" =
  [(WasmType "str", 5), (WasmType "u8arr", 6)]
helperNamedUses _ "strJoinRuntimeLines" =
  [(WasmType "C_Cons", 9), (WasmType "str", 11), (WasmType "u8arr", 8)]
helperNamedUses _ "utf8LossyRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 15)]
helperNamedUses _ "strCodecRuntimeLines" =
  [(WasmType "arr", 13), (WasmType "str", 8), (WasmType "u8arr", 21)]
helperNamedUses _ "byteBlockRuntimeLines" =
  [(WasmType "arr", 6), (WasmType "str", 3), (WasmType "u8arr", 59)]
helperNamedUses _ "charFromCodeRuntimeLines" = [(WasmType "C_Some", 1)]
helperNamedUses _ "readJobRuntimeLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Some", 1),
  (WasmType "refbox", 6),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "ioPushPathLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 2)]
helperNamedUses _ "ioPushPathMoreLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 2)]
helperNamedUses _ "ioPushGrantLines" =
  [(WasmType "C_Cons", 5), (WasmType "str", 2), (WasmType "u8arr", 2)]
helperNamedUses _ "ioPushGrantMoreLines" =
  [(WasmType "C_Cons", 5), (WasmType "str", 2), (WasmType "u8arr", 2)]
helperNamedUses _ "ioResultLines" = [(WasmType "str", 1), (WasmType "u8arr", 4)]
helperNamedUses _ "ioRefusedPanicLines" = [(WasmType "u8arr", 3)]
helperNamedUses _ "ioReadFileLines" = [
  (WasmType "C_Err", 2),
  (WasmType "C_Ok", 1),
  (WasmType "str", 7),
  (WasmType "u8arr", 14),
]
helperNamedUses _ "ioFetchTextLines" = resultStrUses
helperNamedUses _ "ioFileExistsLines" = [(WasmType "str", 1)]
helperNamedUses _ "ioPathEntryExistsLines" = [(WasmType "str", 1)]
helperNamedUses _ "ioCanonicalizeLines" = resultStrUses
helperNamedUses _ "ioWriteFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "ioAppendFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "ioRenameLines" =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 3)]
helperNamedUses _ "ioListDirLines" = [
  (WasmType "C_Cons", 1),
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 1),
  (WasmType "u8arr", 6),
]
helperNamedUses _ "ioStatFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "C_Tup4", 1),
  (WasmType "float", 1),
  (WasmType "str", 1),
]
helperNamedUses _ "ioCreatePrivateEntryLines" = resultStrUses
helperNamedUses _ "ioMakeDirLines" = resultStrUses
helperNamedUses _ "ioRemoveFileLines" = resultStrUses
helperNamedUses _ "ioRemoveDirLines" = resultStrUses
helperNamedUses _ "ioFsyncLines" = resultStrUses
helperNamedUses _ "ioFileModeLines" = resultStrUses
helperNamedUses _ "ioWriteFileModeLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "ioIsSymlinkLines" = resultStrUses
helperNamedUses _ "ioSetFileModeLines" = resultStrUses
helperNamedUses _ "ioMakeTempDirLines" = resultStrUses
helperNamedUses _ "ioReadLinkLines" = resultStrUses
helperNamedUses _ "ioCreateSymlinkLines" =
  [(WasmType "C_Err", 1), (WasmType "C_Ok", 1), (WasmType "str", 3)]
helperNamedUses _ "ioSetModifiedTimeLines" = resultStrUses
helperNamedUses _ "ioGetEnvLines" =
  [(WasmType "C_Some", 1), (WasmType "str", 1)]
helperNamedUses _ "ioReadLineLines" = [(WasmType "C_Some", 1)]
helperNamedUses _ "ioReadExactlyLines" = [(WasmType "C_Some", 1)]
helperNamedUses _ "jsffiArrayLines" = [(WasmType "arr", 4)]
helperNamedUses _ "jsffiResultStrLines" = [(WasmType "str", 1)]
helperNamedUses _ "ioArgsLines" =
  [(WasmType "C_Cons", 1), (WasmType "str", 1), (WasmType "u8arr", 3)]
helperNamedUses _ "writeFileBytesLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "arr", 2),
  (WasmType "str", 1),
]
helperNamedUses _ "osEntropyLines" =
  [(WasmType "arr", 3), (WasmType "u8arr", 2)]
helperNamedUses _ "copyFileLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 2),
  (WasmType "T_Result", 2),
  (WasmType "arr", 1),
  (WasmType "str", 3),
  (WasmType "u8arr", 3),
]
helperNamedUses _ "readFileBytesLines" = [
  (WasmType "C_Err", 1),
  (WasmType "C_Ok", 1),
  (WasmType "arr", 3),
  (WasmType "str", 1),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "floatStrLines" = [
  (WasmType "C_Some", 1),
  (WasmType "float", 1),
  (WasmType "str", 2),
  (WasmType "u8arr", 2),
]
helperNamedUses _ "floatFixedLines" =
  [(WasmType "str", 2), (WasmType "u8arr", 3)]
helperNamedUses _ "floatSigLines" = [(WasmType "str", 2), (WasmType "u8arr", 3)]
helperNamedUses _ "rngRuntimeLines" =
  [(WasmGlobal "mdk_rng_seeded", 2), (WasmGlobal "mdk_rng_state", 4)]
helperNamedUses plan "valueEqRuntimeLines" =
  [(WasmType "boxint", 2), (WasmType "float", 31)]
    ++ wideNamedUses plan 10
    ++ [(WasmType "str", 8)]
helperNamedUses plan "valueCmpNumRuntimeLines" =
  [(WasmType "float", 30)] ++ wideNamedUses plan 10
helperNamedUses plan "valueAddRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses plan 6
helperNamedUses plan "valueSubRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses plan 6
helperNamedUses plan "valueMulRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses plan 6
helperNamedUses plan "valueDivRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses plan 6
helperNamedUses plan "valueModRuntimeLines" =
  [(WasmType "float", 6)] ++ wideNamedUses plan 6
helperNamedUses _ "u64RuntimeLines" = []
helperNamedUses _ "i64RuntimeLines" = []
helperNamedUses _ "hashRuntimeLines" = []
helperNamedUses _ "floatRemRuntimeLines" = []
helperNamedUses _ "charClassRuntimeLines" = []
helperNamedUses _ "ioReadAllLines" = []
helperNamedUses _ "ioReadAllBytesLines" =
  [(WasmType "arr", 3), (WasmType "u8arr", 2)]
helperNamedUses _ "ioExecutablePathLines" = []
helperNamedUses _ "stderrWordLines" = []
helperNamedUses _ "trapIntRuntimeLines" = []
helperNamedUses _ "intRuntimeLines" = []
helperNamedUses _ "siteRuntimeLines" = []
helperNamedUses _ "strSliceAtRuntimeLines" =
  [(WasmType "str", 3), (WasmType "u8arr", 3)]
helperNamedUses _ "argCheckRuntimeLines" = []
helperNamedUses _ "intI32RuntimeLines" = []
helperNamedUses _ name =
  panic ("internal error: unknown-wasm-helper-uses: " ++ name)

wideNamedUses : WasmDemandPlan -> Int -> List (WasmSymbol, Int)
wideNamedUses plan count =
  (if hasWasmHelper plan "i64RuntimeLines" then
      [(WasmType "i64", count)]
    else
      [])
    ++ (if hasWasmHelper plan "u64RuntimeLines" then
      [(WasmType "u64", count)]
    else
      [])

-- Each parameter crosses through its own conversion, including repeated heads.
-- Array copy-back and String channel packing add uses beyond the wire value.
export
jsWrapperUses : JsImport -> List (WasmSymbol, Int)
jsWrapperUses imp = flatMap jsParamUses imp.params ++ jsResultUses imp.result

jsParamUses : String -> List (WasmSymbol, Int)
jsParamUses "Array" = [(WasmType "arr", 3)]
jsParamUses "String" = [(WasmType "str", 3)]
jsParamUses "Float" = [(WasmType "float", 2)]
jsParamUses "U64" = [(WasmType "u64", 2)]
jsParamUses "I64" = [(WasmType "i64", 2)]
jsParamUses _ = []

jsResultUses : String -> List (WasmSymbol, Int)
jsResultUses "Float" = [(WasmType "float", 1)]
jsResultUses "U64" = [(WasmType "u64", 1)]
jsResultUses "I64" = [(WasmType "i64", 1)]
jsResultUses _ = []

helperDependencies : Bool -> String -> List String
helperDependencies _ "appendRuntimeLines" = ["strLeafRuntimeLines"]
helperDependencies _ "byteBlockRuntimeLines" =
  ["ioRuntimeLines", "ioStrRuntimeLines", "utf8LossyRuntimeLines"]
helperDependencies _ "floatRuntimeLines" = ["floatFmtImportLines"]
helperDependencies _ "hashFloatRuntimeLines" = ["hashRuntimeLines"]
helperDependencies _ "intRuntimeLines" =
  ["siteRuntimeLines", "stderrWordLines", "trapIntRuntimeLines"]
helperDependencies _ "ioAppendFileLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioArgsLines" = ["utf8LossyRuntimeLines"]
helperDependencies _ "ioCanonicalizeLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioExecutablePathLines" = ["ioResultLines"]
helperDependencies _ "ioFetchTextLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioFileExistsLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioRefusedPanicLines"]
helperDependencies _ "ioPathEntryExistsLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioRefusedPanicLines"]
helperDependencies _ "ioFileModeLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines", "ioRuntimeLines"]
helperDependencies _ "ioFsyncLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioGetEnvLines" = ["ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioMakeTempDirLines" = ["ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioReadLinkLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioCreateSymlinkLines" = [
  "ioPushGrantLines", "ioPushPathLines", "ioPushPathMoreLines", "ioResultLines"
]
helperDependencies _ "ioSetModifiedTimeLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioIsSymlinkLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioSetFileModeLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines", "ioRuntimeLines"]
helperDependencies _ "ioListDirLines" = [
  "ioPushGrantLines", "ioPushPathLines", "ioResultLines",
  "utf8LossyRuntimeLines"
]
helperDependencies _ "ioCreatePrivateEntryLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioMakeDirLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioReadAllLines" = ["ioResultLines"]
helperDependencies _ "ioReadAllBytesLines" = ["ioResultLines"]
helperDependencies _ "ioReadExactlyLines" = ["ioResultLines"]
helperDependencies _ "ioReadFileLines" = [
  "ioPushGrantLines", "ioPushPathLines", "ioResultLines",
  "utf8LossyRuntimeLines"
]
helperDependencies _ "ioReadLineLines" = ["ioResultLines"]
helperDependencies _ "ioRefusedPanicLines" =
  ["ioResultLines", "stderrByteImportLines"]
helperDependencies _ "ioRemoveDirLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioRemoveFileLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioRenameLines" = [
  "ioPushGrantLines", "ioPushGrantMoreLines", "ioPushPathLines",
  "ioPushPathMoreLines", "ioResultLines"
]
helperDependencies _ "ioResultLines" = ["utf8LossyRuntimeLines"]
helperDependencies _ "ioRuntimeLines" = ["ioByteImportLines"]
helperDependencies _ "ioStatFileLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines", "ioRuntimeLines"]
helperDependencies _ "ioStrRuntimeLines" = ["ioByteImportLines"]
helperDependencies _ "ioWriteFileLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "ioWriteFileModeLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines", "ioRuntimeLines"]
helperDependencies _ "jsffiArrayLines" = ["ioRuntimeLines"]
helperDependencies _ "jsffiResultStrLines" =
  ["ioResultLines", "utf8LossyRuntimeLines"]
helperDependencies _ "osEntropyLines" = ["ioRefusedPanicLines"]
helperDependencies _ "randomFloatRuntimeLines" = ["rngRuntimeLines"]
helperDependencies _ "copyFileLines" =
  ["readFileBytesLines", "utf8LossyRuntimeLines", "writeFileBytesLines"]
helperDependencies _ "readFileBytesLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines"]
helperDependencies _ "siteRuntimeLines" =
  ["stderrWordLines", "trapIntRuntimeLines"]
helperDependencies _ "stderrRuntimeLines" = ["stderrByteImportLines"]
helperDependencies _ "stderrWordLines" = ["stderrByteImportLines"]
helperDependencies _ "strCodecRuntimeLines" =
  ["ioRuntimeLines", "utf8LossyRuntimeLines"]
helperDependencies _ "strSearchRuntimeLines" = ["strLeafRuntimeLines"]
helperDependencies _ "strSliceAtRuntimeLines" = [
  "siteRuntimeLines", "stderrWordLines", "strLeafRuntimeLines",
  "trapIntRuntimeLines"
]
helperDependencies _ "argCheckRuntimeLines" =
  ["ioRuntimeLines", "stderrWordLines", "trapIntRuntimeLines"]
helperDependencies _ "intI32RuntimeLines" = ["ioRuntimeLines"]
helperDependencies _ "strToIntRuntimeLines" = ["ioRuntimeLines"]
helperDependencies _ "trapIntRuntimeLines" = ["stderrByteImportLines"]
helperDependencies _ "valueAddRuntimeLines" =
  ["intRuntimeLines", "ioRuntimeLines"]
helperDependencies _ "valueCmpNumRuntimeLines" = ["ioRuntimeLines"]
helperDependencies wide "valueDivRuntimeLines" =
  ["intRuntimeLines", "ioRuntimeLines", "stderrWordLines"]
    ++ (if wide then ["i64RuntimeLines"] else [])
helperDependencies _ "valueEqRuntimeLines" =
  ["ioRuntimeLines", "strSearchRuntimeLines"]
helperDependencies _ "valueModRuntimeLines" =
  ["floatRemRuntimeLines", "ioRuntimeLines", "stderrWordLines"]
helperDependencies _ "valueMulRuntimeLines" =
  ["intRuntimeLines", "ioRuntimeLines"]
helperDependencies _ "valueSubRuntimeLines" =
  ["intRuntimeLines", "ioRuntimeLines"]
helperDependencies _ "writeFileBytesLines" =
  ["ioPushGrantLines", "ioPushPathLines", "ioResultLines", "ioRuntimeLines"]
helperDependencies _ _ = []

helperHostKeys : String -> List String
helperHostKeys "floatFmtImportLines" = ["mdk_float_fmt", "mdk_float_fmt_byte"]
helperHostKeys "floatFixedLines" = ["mdk_float_fixed", "mdk_float_fixed_byte"]
helperHostKeys "floatSigLines" = ["mdk_float_sig", "mdk_float_sig_byte"]
helperHostKeys "floatStrLines" =
  ["mdk_path_push", "mdk_path_reset", "mdk_str_to_float", "mdk_str_to_float_ok"]
helperHostKeys "ioAppendFileLines" =
  ["mdk_append_file", "mdk_write_file_push", "mdk_write_file_reset"]
helperHostKeys "ioArgsLines" = ["mdk_arg_byte", "mdk_arg_len", "mdk_args_count"]
helperHostKeys "ioByteImportLines" = ["mdk_write_byte"]
helperHostKeys "ioCanonicalizeLines" = ["mdk_canonicalize_path"]
helperHostKeys "ioExecutablePathLines" = ["mdk_executable_path"]
helperHostKeys "ioFetchTextLines" = ["mdk_fetch_text"]
helperHostKeys "ioFileExistsLines" = ["mdk_file_exists"]
helperHostKeys "ioPathEntryExistsLines" = ["mdk_path_entry_exists"]
helperHostKeys "ioFileModeLines" = ["mdk_file_mode", "mdk_stat_field"]
helperHostKeys "ioFsyncLines" = ["mdk_fsync"]
helperHostKeys "ioGetEnvLines" = ["mdk_get_env"]
helperHostKeys "ioIsSymlinkLines" = ["mdk_is_symlink"]
helperHostKeys "ioSetFileModeLines" = ["mdk_set_file_mode"]
helperHostKeys "ioMakeTempDirLines" = ["mdk_make_temp_dir"]
helperHostKeys "ioReadLinkLines" = ["mdk_read_link"]
helperHostKeys "ioCreateSymlinkLines" = ["mdk_create_symlink"]
helperHostKeys "ioSetModifiedTimeLines" = ["mdk_set_modified_time"]
helperHostKeys "ioListDirLines" = ["mdk_list_dir"]
helperHostKeys "ioCreatePrivateEntryLines" = ["mdk_create_private_entry"]
helperHostKeys "ioMakeDirLines" = ["mdk_make_dir"]
helperHostKeys "ioPushGrantLines" = ["mdk_grant_push", "mdk_grant_reset"]
helperHostKeys "ioPushGrantMoreLines" = ["mdk_grant_push"]
helperHostKeys "ioPushPathLines" = ["mdk_path_push", "mdk_path_reset"]
helperHostKeys "ioPushPathMoreLines" = ["mdk_path_push"]
helperHostKeys "ioReadAllLines" = ["mdk_read_all"]
helperHostKeys "ioReadAllBytesLines" = ["mdk_read_all"]
helperHostKeys "ioReadExactlyLines" = ["mdk_read_exactly"]
helperHostKeys "ioReadFileLines" = ["mdk_read_file"]
helperHostKeys "ioReadLineLines" = ["mdk_read_line"]
helperHostKeys "ioRemoveDirLines" = ["mdk_remove_dir"]
helperHostKeys "ioRemoveFileLines" = ["mdk_remove_file"]
helperHostKeys "ioRenameLines" = ["mdk_grant_push", "mdk_rename"]
helperHostKeys "ioResultLines" = ["mdk_result_word", "mdk_result_len"]
helperHostKeys "ioStatFileLines" = ["mdk_stat_field", "mdk_stat_file"]
helperHostKeys "ioStrRuntimeLines" = ["mdk_write_words"]
helperHostKeys "ioWriteFileLines" =
  ["mdk_write_file", "mdk_write_file_push", "mdk_write_file_reset"]
helperHostKeys "ioWriteFileModeLines" =
  ["mdk_write_file_mode", "mdk_write_file_push", "mdk_write_file_reset"]
helperHostKeys "jsffiArrayLines" = ["mdk_path_push", "mdk_result_word"]
helperHostKeys "rngRuntimeLines" = ["mdk_rng_seed"]
helperHostKeys "osEntropyLines" = ["mdk_os_entropy"]
helperHostKeys "readFileBytesLines" = ["mdk_read_file"]
helperHostKeys "stderrByteImportLines" = ["mdk_write_err_byte"]
helperHostKeys "writeFileBytesLines" =
  ["mdk_write_file_commit", "mdk_write_file_push", "mdk_write_file_reset"]
helperHostKeys _ = []

helperTypes : String -> List String
helperTypes "appendRuntimeLines" = ["C_Cons", "str"]
helperTypes "byteBlockRuntimeLines" = ["arr", "str", "u8arr"]
helperTypes "charFromCodeRuntimeLines" = ["C_Some"]
helperTypes "readJobRuntimeLines" =
  ["C_Err", "C_Some", "refbox", "str", "u8arr"]
helperTypes "closApplyLines" = closPhysicalTypes
helperTypes "floatRuntimeLines" = ["float", "str", "u8arr"]
helperTypes "floatFixedLines" = ["str", "u8arr"]
helperTypes "floatSigLines" = ["str", "u8arr"]
helperTypes "floatStrLines" = ["C_Some", "float", "str", "u8arr"]
helperTypes "hashFloatRuntimeLines" = ["float"]
helperTypes "hashStringRuntimeLines" = ["str", "u8arr"]
helperTypes "ioAppendFileLines" = ["C_Err", "C_Ok", "str", "u8arr"]
helperTypes "ioArgsLines" = ["C_Cons", "str", "u8arr"]
helperTypes "ioCanonicalizeLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioFetchTextLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioFileExistsLines" = ["str"]
helperTypes "ioPathEntryExistsLines" = ["str"]
helperTypes "ioFileModeLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioFsyncLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioGetEnvLines" = ["C_Some", "str"]
helperTypes "ioIsSymlinkLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioSetFileModeLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioMakeTempDirLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioReadLinkLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioCreateSymlinkLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioSetModifiedTimeLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioListDirLines" = ["C_Cons", "C_Err", "C_Ok", "str", "u8arr"]
helperTypes "ioCreatePrivateEntryLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioMakeDirLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioPushGrantLines" = ["C_Cons", "str", "u8arr"]
helperTypes "ioPushGrantMoreLines" = ["C_Cons", "str", "u8arr"]
helperTypes "ioPushPathLines" = ["str", "u8arr"]
helperTypes "ioPushPathMoreLines" = ["str", "u8arr"]
helperTypes "ioReadExactlyLines" = ["C_Some"]
helperTypes "ioReadFileLines" = ["C_Err", "C_Ok", "str", "u8arr"]
helperTypes "ioReadLineLines" = ["C_Some"]
helperTypes "ioRefusedPanicLines" = ["u8arr"]
helperTypes "ioRemoveDirLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioRemoveFileLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioRenameLines" = ["C_Err", "C_Ok", "str"]
helperTypes "ioResultLines" = ["str", "u8arr"]
helperTypes "ioRuntimeLines" = ["boxint"]
helperTypes "ioStatFileLines" = ["C_Err", "C_Ok", "C_Tup4", "float", "str"]
helperTypes "ioStrRuntimeLines" = ["str", "u8arr"]
helperTypes "ioWriteFileLines" = ["C_Err", "C_Ok", "str", "u8arr"]
helperTypes "ioWriteFileModeLines" = ["C_Err", "C_Ok", "str", "u8arr"]
helperTypes "jsffiArrayLines" = ["arr"]
helperTypes "jsffiResultStrLines" = ["str", "u8arr"]
helperTypes "osEntropyLines" = ["arr", "u8arr"]
helperTypes "ioReadAllBytesLines" = ["arr", "u8arr"]
helperTypes "randomFloatRuntimeLines" = ["float"]
helperTypes "copyFileLines" =
  ["C_Err", "C_Ok", "T_Result", "arr", "str", "u8arr"]
helperTypes "readFileBytesLines" = ["C_Err", "C_Ok", "arr", "str", "u8arr"]
helperTypes "stderrRuntimeLines" = ["str", "u8arr"]
helperTypes "strCodecRuntimeLines" = ["arr", "str", "u8arr"]
helperTypes "strConcatRuntimeLines" = ["C_Cons", "str", "u8arr"]
helperTypes "strJoinRuntimeLines" = ["C_Cons", "str", "u8arr"]
helperTypes "strLeafRuntimeLines" = ["str", "u8arr"]
helperTypes "strReverseRuntimeLines" = ["str", "u8arr"]
helperTypes "strSearchRuntimeLines" = ["C_Some", "str", "u8arr"]
helperTypes "strSliceAtRuntimeLines" = ["str", "u8arr"]
helperTypes "strToIntRuntimeLines" = ["C_Some", "str", "u8arr"]
helperTypes "utf8LossyRuntimeLines" = ["str", "u8arr"]
helperTypes "valueAddRuntimeLines" = ["float"]
helperTypes "valueCmpNumRuntimeLines" = ["float"]
helperTypes "valueDivRuntimeLines" = ["float"]
helperTypes "valueEqRuntimeLines" = ["boxint", "float", "str"]
helperTypes "valueModRuntimeLines" = ["float"]
helperTypes "valueMulRuntimeLines" = ["float"]
helperTypes "valueSubRuntimeLines" = ["float"]
helperTypes "writeFileBytesLines" = ["C_Err", "C_Ok", "arr", "str"]
helperTypes _ = []

closeHelpers : Bool -> HelperAcc -> HelperAcc
closeHelpers wide acc =
  let next =
    fold
      (a h => needMany a (helperDependencies wide h))
      acc
      (omKeys acc.helpers)
  if omKeys next.helpers == omKeys acc.helpers then
    next
  else
    closeHelpers wide next

physicalImports : HelperAcc ->
  List String ->
  List JsImport ->
  List PlannedImport
physicalImports acc sourceKeys js =
  let keys =
    omKeys
      (omFromNames
        (sourceKeys ++ flatMap helperHostKeys (omKeys acc.helpers))
        omEmpty)
  let first =
    ["mdk_write_byte"]
      ++ (if contains "mdk_float_fmt" keys then
        ["mdk_float_fmt", "mdk_float_fmt_byte"]
      else
        [])
  let rest =
    filterList
      (k =>
        not
          (contains k [
            "mdk_write_byte", "mdk_float_fmt", "mdk_float_fmt_byte",
            "mdk_write_err_byte"
          ]))
      keys
  map plannedEnv (first ++ rest)
    ++ map plannedJs js
    ++ (if contains "mdk_write_err_byte" keys then
      [plannedEnv "mdk_write_err_byte"]
    else
      [])

plannedEnv : String -> PlannedImport
plannedEnv key =
  let (params, result) = optionOr ([], None) (hostImportAbiOf key)
  PlannedImport {
    namespace = "env",
    field = key,
    watSymbol = key,
    signature = wireSignature params result,
    parameterCount = listLen params,
  }

plannedJs : JsImport -> PlannedImport
plannedJs imp =
  let params = filterList (/= "") (map jsWireParam imp.params)
  PlannedImport {
    namespace = "jsffi",
    field = jsImportField imp,
    watSymbol = WN.wasmName (WN.WJSImport imp.medakaName),
    signature = joinWith "" params ++ jsWireResult imp.result,
    parameterCount = listLen params,
  }

wireSignature : List String -> Option String -> String
wireSignature params result =
  joinWith "" (map (p => " (param \{p})") params)
    ++ (match result
      Some r => " (result \{r})"
      None => "")

-- `<jsName>:<P1>,...,<Pn>-><R>`, each head as declared.
export
jsImportField : JsImport -> String
jsImportField imp = "\{imp.jsName}:\{joinWith "," imp.params}->\{imp.result}"

-- the signature the host function [key] is imported with, or `None` for no such function
export
hostImportSigOf : String -> Option String
hostImportSigOf key =
  map ((params, result) => wireSignature params result) (hostImportAbiOf key)

-- `mdk_exit` does not return, so its call is followed by `unreachable`.  A clock is read
-- in seconds and a sleep given in milliseconds.  Wasm has no trigonometric, exponential
-- or power instruction, so those Float functions are the host's `Math.*`; a last-digit
-- difference from libm is a row of `test/engine_divergence.txt`.
hostImportAbiOf : String -> Option (List String, Option String)
hostImportAbiOf "mdk_write_byte" = Some (["i32"], None)
hostImportAbiOf "mdk_write_words" =
  Some (["i32", "i32", "i32", "i32", "i32"], None)
hostImportAbiOf "mdk_write_err_byte" = Some (["i32"], None)
hostImportAbiOf "mdk_float_fmt" = Some (["f64"], Some "i32")
hostImportAbiOf "mdk_float_fmt_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_exit" = Some (["i32"], None)
hostImportAbiOf "mdk_wall_time_sec" = Some ([], Some "f64")
hostImportAbiOf "mdk_monotonic_sec" = Some ([], Some "f64")
hostImportAbiOf "mdk_sleep_ms" = Some (["i64"], None)
hostImportAbiOf "mdk_fetch_text" = Some ([], Some "i32")
hostImportAbiOf "mdk_cbrt" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_exp" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log2" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_log10" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_sin" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_cos" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_tan" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_asin" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_acos" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_atan" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_sinh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_cosh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_tanh" = Some (["f64"], Some "f64")
hostImportAbiOf "mdk_pow" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_atan2" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_hypot" = Some (["f64", "f64"], Some "f64")
hostImportAbiOf "mdk_path_reset" = Some ([], None)
hostImportAbiOf "mdk_path_push" = Some (["i32"], None)
hostImportAbiOf "mdk_read_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_file_exists" = Some ([], Some "i32")
hostImportAbiOf "mdk_path_entry_exists" = Some ([], Some "i32")
hostImportAbiOf "mdk_get_env" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_line" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_all" = Some ([], None)
hostImportAbiOf "mdk_read_exactly" = Some (["i64"], Some "i32")
hostImportAbiOf "mdk_os_entropy" = Some (["i64"], Some "i32")
hostImportAbiOf "mdk_rng_seed" = Some ([], Some "i64")
hostImportAbiOf "mdk_executable_path" = Some ([], Some "i32")
hostImportAbiOf "mdk_args_count" = Some ([], Some "i32")
hostImportAbiOf "mdk_arg_len" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_arg_byte" = Some (["i32", "i32"], Some "i32")
hostImportAbiOf "mdk_result_len" = Some ([], Some "i32")
hostImportAbiOf "mdk_result_word" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_write_file_reset" = Some ([], None)
hostImportAbiOf "mdk_write_file_push" = Some (["i32"], None)
hostImportAbiOf "mdk_write_file_commit" = Some ([], Some "i32")
hostImportAbiOf "mdk_float_fixed" = Some (["i32", "f64"], Some "i32")
hostImportAbiOf "mdk_float_fixed_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_float_sig" = Some (["i32", "f64"], Some "i32")
hostImportAbiOf "mdk_float_sig_byte" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_str_to_float" = Some ([], Some "f64")
hostImportAbiOf "mdk_str_to_float_ok" = Some ([], Some "i32")
hostImportAbiOf "mdk_grant_reset" = Some ([], None)
hostImportAbiOf "mdk_grant_push" = Some (["i32"], None)
hostImportAbiOf "mdk_canonicalize_path" = Some ([], Some "i32")
hostImportAbiOf "mdk_write_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_append_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_create_private_entry" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_make_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_remove_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_remove_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_fsync" = Some ([], Some "i32")
hostImportAbiOf "mdk_file_mode" = Some ([], Some "i32")
hostImportAbiOf "mdk_write_file_mode" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_is_symlink" = Some ([], Some "i32")
hostImportAbiOf "mdk_set_file_mode" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_make_temp_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_read_link" = Some ([], Some "i32")
hostImportAbiOf "mdk_create_symlink" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_set_modified_time" = Some (["f64"], Some "i32")
hostImportAbiOf "mdk_rename" = Some (["i32"], Some "i32")
hostImportAbiOf "mdk_list_dir" = Some ([], Some "i32")
hostImportAbiOf "mdk_stat_file" = Some ([], Some "i32")
hostImportAbiOf "mdk_stat_field" = Some (["i32"], Some "f64")
hostImportAbiOf "mdk_file_bound_enter" = Some (["i32", "i32"], Some "i32")
hostImportAbiOf "mdk_file_bound_exit" = Some ([], None)
hostImportAbiOf _ = None

export
jsWireParam : String -> String
jsWireParam "Unit" = ""
jsWireParam head = " (param \{jsWireTy head})"

-- The wasm result a head comes back as; a `String` comes back on the result
-- channel and a `Unit` as nothing.
export
jsWireResult : String -> String
jsWireResult "Unit" = ""
jsWireResult "String" = ""
jsWireResult head = " (result \{jsWireTy head})"

-- the wasm type a head crosses as
export
jsWireTy : String -> String
jsWireTy "Int" = "i64"
jsWireTy "U64" = "i64"
jsWireTy "I64" = "i64"
jsWireTy "Float" = "f64"
jsWireTy _ = "i32"

export
validateWasmDemand : ConstructorFacts ->
  WasmDemandInputs ->
  CProgram ->
  ExternRequirements ->
  WasmDemandPlan ->
  List String
validateWasmDemand constructors inputs cp requirements actual =
  let expected = planWasmDemand constructors inputs cp requirements
  let actualTypes = omFromNames actual.representationTypes omEmpty
  let expectedKeys = map (i => "\{i.namespace}:\{i.field}") expected.imports
  let actualKeys = map (i => "\{i.namespace}:\{i.field}") actual.imports
  let expectedSet = omFromNames expectedKeys omEmpty
  let actualSet = omFromNames actualKeys omEmpty
  (if omKeys expected.fnValues /= omKeys actual.fnValues then
      ["wasm-function-value-demand-mismatch"]
    else
      [])
    ++ (if expected.useRef /= actual.useRef
      || expected.useClos /= actual.useClos
      || expected.stringOps /= actual.stringOps then
      ["wasm-mode-mismatch"]
    else
      [])
    ++ (if expected.sourceDemand /= actual.sourceDemand
      || expected.representation /= actual.representation
      || expected.intHelpers /= actual.intHelpers
      || expected.siteRuntime /= actual.siteRuntime
      || expected.nonexhaustiveRuntime /= actual.nonexhaustiveRuntime then
      ["missing-wasm-helper-prerequisite: physical branches"]
    else
      [])
    ++ (if expected.censusHelpers /= actual.censusHelpers
      || expected.censusIntHelpers /= actual.censusIntHelpers then
      ["wasm-census-demand-mismatch"]
    else
      [])
    ++ flatMap
      (name =>
        if omHasKey name actualTypes then
          []
        else
          ["missing-wasm-type-prerequisite: " ++ name])
      expected.representationTypes
    ++ (if expected.representationTypes == actual.representationTypes then
      []
    else
      ["wasm-representation-types-mismatch"])
    ++ flatMap
      (h =>
        if contains h actual.helpers then
          []
        else
          ["missing-wasm-helper-prerequisite: " ++ h])
      expected.helpers
    ++ (if expected.helpers == actual.helpers then
      []
    else if all (h => contains h actual.helpers) expected.helpers then
      ["unexpected-wasm-helper"]
    else
      [])
    ++ (if map
        ((key, family) => (key, wasmFamilyTag family))
        expected.catalogFamilies
      /= map
        ((key, family) => (key, wasmFamilyTag family))
        actual.catalogFamilies then
      ["wasm-catalog-disposition-mismatch"]
    else
      [])
    ++ flatMap
      (key =>
        if omHasKey key actualSet then
          []
        else
          ["missing-wasm-host-key: " ++ key])
      expectedKeys
    ++ flatMap
      (key =>
        if omHasKey key expectedSet then
          []
        else
          ["unexpected-wasm-host-key: " ++ key])
      actualKeys
    ++ (if expected.imports == actual.imports then
      []
    else
      ["wasm-import-order"])
    ++ (if expected.sourceHostKeys == actual.sourceHostKeys
      && expected.jsImports == actual.jsImports then
      []
    else
      ["wasm-source-demand-mismatch"])

ctorToFloatIdxs : (String, List String) -> (String, List Int)
ctorToFloatIdxs (ctor, typeNames) = (ctor, floatFieldIndices typeNames 0)

-- collect the 0-based indices of "Float" fields from a type-head list.
floatFieldIndices : List String -> Int -> List Int
floatFieldIndices [] _ = []
floatFieldIndices ("Float" :: rest) i = i :: floatFieldIndices rest (i + 1)
floatFieldIndices (_ :: rest) i = floatFieldIndices rest (i + 1)

export
ctorFloatFieldIndex : List (String, List String) -> OrdMap (List Int)
ctorFloatFieldIndex fields =
  omFromPairs (reverseL (map ctorToFloatIdxs fields)) omEmpty

export
exprHasFallthrough : CExpr -> Bool
exprHasFallthrough (CVar x _) = x == fallthroughName
exprHasFallthrough (CApp f args _) =
  exprHasFallthrough f || anyList exprHasFallthrough args
exprHasFallthrough (CIf c t f) =
  exprHasFallthrough c || exprHasFallthrough t || exprHasFallthrough f
exprHasFallthrough (CLet _ _ e1 e2) =
  exprHasFallthrough e1 || exprHasFallthrough e2
exprHasFallthrough (CLetGroup _ body) = exprHasFallthrough body
exprHasFallthrough (CStatic e) = exprHasFallthrough e
exprHasFallthrough (CBlock stmts) = anyList stmtHasFallthrough stmts
exprHasFallthrough (CDecision scrut arms _) =
  exprHasFallthrough scrut || anyList (a => exprHasFallthrough (armBody a)) arms
exprHasFallthrough (CLit _ | CLam _ _ | CMatch _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  False

stmtHasFallthrough : CStmt -> Bool
stmtHasFallthrough (CSExpr e) = exprHasFallthrough e
stmtHasFallthrough (CSLet _ _ e) = exprHasFallthrough e
stmtHasFallthrough (CSAssign _ e) = exprHasFallthrough e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "ClosureUse" true) (mem "appliesArray" false) (mem "ascending" false) (mem "closureReach" false) (mem "closureTypes" false) (mem "everyClosureUse" false) (mem "isDirectArity" false) (mem "partialCodes" false) (mem "partialCounts" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("backend" "wasm_fn_values") ((mem "fnValueUses" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "BinderId" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CallSite" true) (mem "CallMode" true) (mem "FailSite" true) (mem "litRuntimeType" false) (mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true) (mem "isRuntimeBoundHead" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementHostRows" false) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "Disposition" true) (mem "wasmUses" false) (mem "wasmHostKeys" false) (mem "wasmTupleArities" false) (mem "wasmFamily" false) (mem "isWasmExternFamily" false) (mem "fileBoundHostKeys" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false) (mem "DispGroup" false) (mem "bindName" false) (mem "clauseBodyOf" false) (mem "armBody" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omRestrict" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "listLen" false) (mem "contains" false) (mem "startsWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "lookupAssoc" false) (mem "joinWith" false) (mem "lenKey" false) (mem "fallthroughName" false))))
(DData Public "JsImport" () ((variant "JsImport" (ConNamed (field "medakaName" (TyCon "String")) (field "jsName" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "result" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "JsImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) (PRec "JsImport" ((rf "medakaName" (PVar "$der$b0")) (rf "jsName" (PVar "$der$b1")) (rf "params" (PVar "$der$b2")) (rf "result" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "JsImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "JsImport {")) (ELit (LString " medakaName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", jsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", params = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "WasmDemand" () ((variant "WasmDemand" (ConNamed (field "uses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "refBox" (TyCon "Bool")) (field "divGuard" (TyCon "Bool")) (field "tupleArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "WasmDemand")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) (PRec "WasmDemand" ((rf "uses" (PVar "$der$b0")) (rf "refBox" (PVar "$der$b1")) (rf "divGuard" (PVar "$der$b2")) (rf "tupleArities" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "WasmDemand")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WasmDemand {")) (ELit (LString " uses = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", refBox = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", divGuard = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tupleArities = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "DemandAcc" () ((variant "DemandAcc" (ConNamed (field "seenUses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "seenKeys" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "seenJs" (TyApp (TyCon "OrdMap") (TyCon "JsImport"))) (field "seenRefBox" (TyCon "Bool")) (field "seenDivGuard" (TyCon "Bool")) (field "seenArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "DemandScope" () ((variant "DemandScope" (ConNamed (field "locals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topVals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "jsBinds" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")))))) ())
(DTypeSig false "wasmDemandOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyTuple (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "JsImport"))))))))
(DFunDef false "wasmDemandOf" ((PVar "externFacts") (PVar "jsBinds") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "DemandAcc" ((fa "seenUses" (EListLit)) (fa "seenKeys" (EVar "omEmpty")) (fa "seenJs" (EVar "omEmpty")) (fa "seenRefBox" (EVar "False")) (fa "seenDivGuard" (EVar "False")) (fa "seenArities" (EListLit))))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))))) (EVar "groups"))) (DoLet false false (PVar "sc") (ERecordCreate "DemandScope" ((fa "locals" (EVar "omEmpty")) (fa "topFns" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))) (EVar "tops")))) (EVar "omEmpty"))) (fa "topVals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "tops")))) (EVar "omEmpty"))) (fa "jsBinds" (EVar "jsBinds")) (fa "externFacts" (EVar "externFacts"))))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dImpl") (EVar "sc"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dBind") (EVar "sc"))) (EVar "start")) (EVar "groups"))) (EVar "impls"))) (DoExpr (ETuple (ERecordCreate "WasmDemand" ((fa "uses" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenUses"))) (fa "refBox" (EFieldAccess (EVar "acc") "seenRefBox")) (fa "divGuard" (EFieldAccess (EVar "acc") "seenDivGuard")) (fa "tupleArities" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenArities"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenKeys")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "seenJs")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenJs")))))))
(DTypeSig false "noteUse" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "WasmUse") (TyCon "DemandAcc"))))
(DFunDef false "noteUse" ((PVar "acc") (PVar "u")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "acc") "seenUses")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenUses" (EBinOp "::" (EVar "u") (EFieldAccess (EVar "acc") "seenUses")))))))
(DTypeSig false "noteKey" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteKey" ((PVar "acc") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "acc") "seenKeys")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EFieldAccess (EVar "acc") "seenKeys")))))))
(DTypeSig false "noteArity" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Int") (TyCon "DemandAcc"))))
(DFunDef false "noteArity" ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "acc") "seenArities")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenArities" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "acc") "seenArities")))))))
(DTypeSig false "noteRefBox" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteRefBox" ((PVar "acc")) (EIf (EFieldAccess (EVar "acc") "seenRefBox") (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenRefBox" (EVar "True"))))))
(DTypeSig false "isHostBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHostBoundHead" ((PVar "name")) (EBinOp "&&" (EApp (EVar "isRuntimeBoundHead") (EVar "name")) (EBinOp "/=" (EVar "name") (ELit (LString "$withExecBound")))))
(DTypeSig false "noteName" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteName" ((PVar "acc") (PVar "name")) (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "acc") (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmRefCell")) () (EApp (EVar "noteRefBox") (EVar "acc"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "noteArity")) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EApp (EVar "fold") (EVar "noteUse")) (EVar "acc")) (EApp (EVar "wasmUses") (EVar "name")))) (EApp (EVar "wasmHostKeys") (EVar "name")))) (EApp (EVar "wasmTupleArities") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteExtern" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "noteExtern" ((PVar "sc") (PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "sc") "jsBinds")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "sc") "externFacts")) (EVar "name")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "noteName") (EVar "acc")) (EVar "key"))) (arm (PCon "None") () (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EVar "acc"))))) (arm (PCon "Some" (PTuple (PVar "js") (PTuple (PVar "params") (PVar "result")))) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "acc") "seenJs")) (EVar "acc") (EBlock (DoLet false false (PVar "imp") (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "js")) (fa "params" (EVar "params")) (fa "result" (EVar "result"))))) (DoExpr (EApp (EApp (EVar "noteJsResult") (EApp (EApp (EApp (EVar "fold") (EVar "noteJsParam")) (ERecordUpdate (EVar "acc") ((fa "seenJs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "imp")) (EFieldAccess (EVar "acc") "seenJs")))))) (EVar "params"))) (EVar "result"))))))))
(DTypeSig false "noteJsParam" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsPathKeys")))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "Array"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EBinOp "++" (EVar "jsPathKeys") (EVar "jsResultKeys"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsResult" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsResult" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsResultKeys")))
(DFunDef false "noteJsResult" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsBoxed" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "Float"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "jsPathKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsPathKeys" () (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push"))))
(DTypeSig false "jsResultKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsResultKeys" () (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word"))))
(DTypeSig false "noteFileBound" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteFileBound" ((PVar "acc")) (EApp (EApp (EApp (EVar "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "UseList"))) (EVar "fileBoundHostKeys")))
(DTypeSig false "noteTag" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteTag" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteBinop" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "++"))) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStrLeaf"))) (EVar "UseStr"))) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "::"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "/"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "%"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig true "isValBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValBind" (PWild) (EVar "False"))
(DTypeSig false "bindIn" (TyFun (TyCon "DemandScope") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "DemandScope"))))
(DFunDef false "bindIn" ((PVar "sc") (PVar "pats")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "CW.patBinders")) (EVar "pats")) (arm (PList) () (EVar "sc")) (arm (PVar "names") () (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "sc") "locals"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "locals")))
(DTypeSig false "isCoreFn" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCoreFn" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (EFieldAccess (EVar "sc") "topFns")))
(DTypeSig false "dVar" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "dVar" ((PVar "sc") (PVar "acc") (PVar "x")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topVals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "x"))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "x"))))
(DTypeSig false "dBind" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CBind") (TyCon "DemandAcc")))))
(DFunDef false "dBind" ((PVar "sc") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dClause") (EVar "sc"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "dClause" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CClause") (TyCon "DemandAcc")))))
(DFunDef false "dClause" ((PVar "sc") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "dImpl" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CImplEntry") (TyCon "DemandAcc")))))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DTypeSig false "dExpr" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "es")))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EVar "acc")) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "ex")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EApp (EVar "dAppHead") (EVar "sc")) (EVar "acc")) (EVar "hd"))) (EVar "args")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "dVar") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LFloat" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LString" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LChar" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EVar "acc")) (EVar "b")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteBinop") (EApp (EApp (EVar "noteTag") (EVar "acc")) (EVar "tag"))) (EVar "op"))) (EVar "l"))) (EVar "r")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "a"))) (EVar "b")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds"))) (EFieldAccess (EVar "sc") "locals")))))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "dBind") (EVar "inner"))) (EVar "acc")) (EVar "binds"))) (EVar "b")))))
(DFunDef false "dExpr" (PWild (PVar "acc") (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc"))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dAppHead" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "f")))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "f"))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PVar "h")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "h")))
(DTypeSig false "dField" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CField") (TyCon "DemandAcc")))))
(DFunDef false "dField" ((PVar "sc") (PVar "acc") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dArm" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CArm") (TyCon "DemandAcc")))))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")) (EVar "body")))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")))
(DTypeSig false "dGuards" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "DemandAcc")))))
(DFunDef false "dGuards" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dGuarded" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyCon "DemandAcc"))))))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "dStmts" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "DemandAcc")))))
(DFunDef false "dStmts" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dStmts") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "e"))) (EVar "rest")))))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dPat" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Pat") (TyCon "DemandAcc"))))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "h"))) (EVar "t")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EApp (EVar "fold") (EVar "dPat")) (EVar "acc")) (EVar "args")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p")))
(DFunDef false "dPat" ((PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "dTree" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTree") (TyCon "DemandAcc"))))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTGuard" PWild (PVar "fail"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "fail")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "sub")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EVar "fold") (EVar "dBranch")) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "dTree" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "dBranch" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTBranch") (TyCon "DemandAcc"))))
(DFunDef false "dBranch" ((PVar "acc") (PCon "CTBranch" (PVar "h") (PVar "sub"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EVar "dSwitchHead") (EVar "acc")) (EVar "h"))) (EVar "sub")))
(DTypeSig false "dSwitchHead" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CHead") (TyCon "DemandAcc"))))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HCons")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HNil")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HTuple" (PVar "n"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EVar "n")))
(DFunDef false "dSwitchHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "programUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "programUsesStr" ((PVar "facts") (PVar "groups")) (EApp (EApp (EVar "anyList") (EApp (EVar "bindUsesStr") (EVar "facts"))) (EVar "groups")))
(DTypeSig false "bindUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindUsesStr" ((PVar "facts") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "exprUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LChar" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" PWild)) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVar" (PVar "symbol") (PCon "AGlobal"))) (EBinOp "||" (EApp (EVar "isStrModeNameW") (EVar "symbol")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EVar "facts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "isStrModeNameW") (EVar "key"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "exprUsesStr" (PWild (PCon "CVar" (PVar "symbol") PWild)) (EApp (EVar "isStrModeNameW") (EVar "symbol")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "headUsesStr") (EVar "facts")) (EVar "hd")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "args"))))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "r"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "x")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "f"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "a")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "CW.stmtExpr") (EVar "s"))))) (EVar "stmts")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "ex")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" (PWild (POr (PCon "CLetGroup" PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "fieldUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CField") (TyCon "Bool"))))
(DFunDef false "fieldUsesStr" ((PVar "facts") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "armsUseStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsUseStr" ((PVar "facts") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EApp (EApp (EVar "flatMap") (EVar "CW.armChildren")) (EVar "arms"))))
(DTypeSig false "headUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "headUsesStr" ((PVar "facts") (PVar "h")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "h")))
(DTypeSig false "isStrModeNameW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStrModeNameW" ((PVar "name")) (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmStr")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "bindUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "clauseUsesClosures") (EVar "fnNames")) (EVar "ctorArs"))) (EVar "clauses"))))
(DTypeSig false "multiOrPatternClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "multiOrPatternClauses" ((PList)) (EVar "False"))
(DFunDef false "multiOrPatternClauses" ((PList (PCon "CClause" (PVar "pats") PWild))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats")))
(DFunDef false "multiOrPatternClauses" (PWild) (EVar "True"))
(DTypeSig true "isPlainParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPlainParam" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPlainParam" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isPlainParam" (PWild) (EVar "False"))
(DTypeSig false "clauseUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "clauseUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EApp (EApp (EVar "envExtendUnstamped") (EApp (EApp (EVar "flatMap") (EVar "CW.patBinders")) (EVar "pats"))) (EVar "envEmpty"))) (EVar "body")))
(DTypeSig false "exprUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "exprUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_locals") (PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PVar "locals") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "app"))) (clause ((PVar "locals") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "locals"))) (EApp (EApp (EVar "fnMemberIndexW") (EVar "fnNames")) (EVar "x")))) (clause ((PVar "_locals") (PCon "CLit" PWild)) (EVar "False")) (clause ((PVar "locals") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "e"))) (clause ((PVar "locals") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "r")))) (clause ((PVar "locals") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "x"))) (clause ((PVar "locals") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "f")))) (clause ((PVar "locals") (PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "a")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "b")))) (clause ((PVar "locals") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "stmts"))) (clause ((PVar "locals") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "locals") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "_locals") (POr (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "app0"))))
(DTypeSig false "armUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CArm") (TyCon "Bool"))))))
(DFunDef false "armUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "arm")) (ELetGroup ((lgb "uses" (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "env")) (EVar "e")))) (lgb "go" (clause ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EVar "any") (EApp (EVar "uses") (EVar "env"))) (EVar "body"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")) (EVar "body")))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "p"))) (EVar "env"))) (EVar "rest")) (EVar "body")))))) (EMatch (EVar "arm") (arm (PCon "CArm" PWild (PVar "guards") (PVar "body")) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EApp (EVar "Some") (EVar "body")))) (arm (PCon "CArmAlt" PWild (PVar "guards") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EVar "None"))))))
(DTypeSig false "blockUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "blockUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "locals") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "xs0"))))
(DTypeSig false "appUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "appUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoLet false false (PVar "argsClos") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "args"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "envHas") (EVar "f")) (EVar "locals")) (EVar "True") (EIf (EApp (EApp (EVar "fnMemberIndexW") (EVar "fnNames")) (EVar "f")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "argsClos")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "ctorArs"))) (EApp (EVar "isReservedCtor") (EVar "f"))) (EVar "argsClos") (EVar "True"))))) (arm PWild () (EVar "True"))))))
(DTypeSig false "programUsesAdt" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "programUsesAdt" ((PVar "groups") (PVar "ctorArs")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "ctorArs")) (ELit (LInt 0))) (EApp (EVar "anyBindHasDecision") (EVar "groups"))))
(DTypeSig false "anyBindHasDecision" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool")))
(DFunDef false "anyBindHasDecision" ((PList)) (EVar "False"))
(DFunDef false "anyBindHasDecision" ((PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "anyClauseHasDecision") (EVar "clauses")) (EVar "True") (EApp (EVar "anyBindHasDecision") (EVar "rest"))))
(DTypeSig false "anyClauseHasDecision" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "anyClauseHasDecision" ((PList)) (EVar "False"))
(DFunDef false "anyClauseHasDecision" ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EIf (EApp (EVar "exprHasDecision") (EVar "body")) (EVar "True") (EApp (EVar "anyClauseHasDecision") (EVar "rest"))))
(DTypeSig false "exprHasDecision" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasDecision" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CMatch" PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "c")) (EApp (EVar "exprHasDecision") (EVar "t"))) (EApp (EVar "exprHasDecision") (EVar "f"))))
(DFunDef false "exprHasDecision" ((PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CStatic" (PVar "a"))) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasDecision")) (EVar "args"))))
(DFunDef false "exprHasDecision" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasDecision")) (EVar "stmts")))
(DFunDef false "exprHasDecision" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasDecision" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasDecision" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" (PWild) (EVar "False"))
(DTypeSig false "fnMemberIndexW" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "fnMemberIndexW" ((PVar "names") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))
(DTypeSig true "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "n")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "n")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "ctor")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DData Public "WasmTypeContext" () ((variant "WasmTypeContext" (ConNamed (field "rows" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "tops" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "ctorArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DTypeSig true "wasmTypeContext" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyCon "WasmTypeContext"))))
(DFunDef false "wasmTypeContext" ((PVar "ctorFields") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "row")))) (EFieldAccess (EVar "facts") "factBinders")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "WasmTypeContext" ((fa "rows" (EVar "rows")) (fa "tops" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "filterMap") (ELam ((PCon "CBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EVar "n") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "rows"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b")))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "isValBind") (EVar "b"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "externFacts" (EFieldAccess (EVar "facts") "factExterns")) (fa "ctorFloatFields" (EVar "ctorFields")) (fa "ctorArities" (EVar "ctorArs")))))))
(DTypeSig false "runtimeKeyD" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeKeyD" ((PVar "ctx") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol"))))
(DTypeAlias true "Env" () (TyApp (TyCon "OrdMap") (TyCon "EnvRef")))
(DData Public "EnvRef" () ((variant "NotLocal" (ConPos)) (variant "LocalUnstamped" (ConPos)) (variant "LocalBinder" (ConPos (TyCon "String"))) (variant "LocalSynthetic" (ConPos (TyCon "Int"))) (variant "LocalFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "envEmpty" (TyCon "Env"))
(DFunDef false "envEmpty" () (EVar "omEmpty"))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" ((PVar "x") (PVar "bid") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "LocalBinder") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (EVar "env")))
(DTypeSig true "envBindFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))))
(DFunDef false "envBindFunction" ((PVar "x") (PVar "bid") (PVar "symbol") (PVar "arity") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "LocalFunction") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "symbol")) (EVar "arity"))) (EVar "env")))
(DTypeSig true "envBindUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindUnstamped" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "LocalUnstamped")) (EVar "env")))
(DTypeSig true "envHas" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Bool"))))
(DFunDef false "envHas" () (EVar "omHasKey"))
(DTypeSig true "envLookup" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "EnvRef"))))
(DFunDef false "envLookup" ((PVar "x") (PVar "env")) (EApp (EApp (EVar "optionOr") (EVar "NotLocal")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DTypeSig true "paramEnvOver" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramEnvOver" ((PVar "pats") (PVar "base")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "paramBind") (EVar "p")) (EVar "acc")))) (EVar "base")) (EVar "pats")))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" ((PVar "pats")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "envEmpty")))
(DTypeSig true "paramBind" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramBind" ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))
(DFunDef false "paramBind" (PWild (PVar "env")) (EVar "env"))
(DTypeSig true "envRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envRestrict" () (EVar "omRestrict"))
(DTypeSig true "envExtendUnstamped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envExtendUnstamped" ((PVar "names") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "acc")) (EVar "acc") (EApp (EApp (EVar "envBindUnstamped") (EVar "x")) (EVar "acc"))))) (EVar "env")) (EVar "names")))
(DTypeSig true "envBindPat" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindPat" ((PVar "pat") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "envBind") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EApp (EVar "CW.patBinderIds") (EVar "pat"))))
(DTypeSig false "stampRowOf" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow")))))
(DFunDef false "stampRowOf" ((PVar "prog") (PVar "ord")) (EApp (EApp (EVar "omLookup") (EVar "ord")) (EFieldAccess (EVar "prog") "rows")))
(DTypeSig true "varRow" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow"))))))
(DFunDef false "varRow" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (POr (PCon "LocalBinder" (PVar "ord")) (PCon "LocalFunction" (PVar "ord") PWild PWild)) () (EApp (EApp (EVar "stampRowOf") (EVar "prog")) (EVar "ord"))) (arm (PCon "LocalUnstamped") () (EVar "None")) (arm (PCon "LocalSynthetic" PWild) () (EVar "None")) (arm (PCon "NotLocal") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "prog") "tops")))))
(DTypeSig true "varStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brType")) (arm (PCon "None") () (EVar "RTValue"))))
(DTypeSig true "returnStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog") (PVar "env") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "fn")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "envHas") (EVar "fn")) (EVar "env")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "fnNames"))) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "valNames"))) (EVar "RTValue") (EApp (EVar "externResultStamp") (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "fn")))))))
(DTypeSig false "externResultStamp" (TyFun (TyCon "String") (TyCon "RuntimeType")))
(DFunDef false "externResultStamp" ((PVar "fn")) (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "stringConcat")) (ELit (LString "stringSlice")) (ELit (LString "stringSliceBytes")) (ELit (LString "stringToUpper")) (ELit (LString "stringToLower")) (ELit (LString "floatToString")) (ELit (LString "stringFromChars")) (ELit (LString "stringFromUtf8Bytes")))) (EVar "RTString") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomBool")) (ELit (LString "charIsAlpha")) (ELit (LString "charIsSpace")) (ELit (LString "charIsUpper")) (ELit (LString "charIsLower")) (ELit (LString "charIsPunct")))) (EVar "RTBool") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomChar")) (ELit (LString "charToUpper")) (ELit (LString "charToLower")))) (EVar "RTChar") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToFloat")) (ELit (LString "randomFloat")))) (EVar "RTFloat") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))) (EVar "RTUnit") (EVar "RTValue")))))))
(DTypeSig true "cexprStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litRuntimeType") (EVar "l")))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "True")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "False")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "pi"))) (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "e")))) (EVar "RTFloat") (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "env")) (EVar "x"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "RTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "RTCon") (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "arithStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "appendStamp") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r")))))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "negationStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "x")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "t"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "f"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EVar "mode") (arm (PCon "CallPartial" PWild) () (EVar "RTValue")) (arm (PCon "CallOver" PWild) () (EVar "RTValue")) (arm PWild () (EMatch (EApp (EVar "appHead") (EVar "app")) (arm (PCon "CVar" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm (PCon "CDict" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm PWild () (EVar "RTValue"))))))
(DFunDef false "cexprStamp" ((PVar "prog") PWild (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ord")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "recName")) (EFieldAccess (EVar "prog") "ctorFloatFields"))))) (EVar "RTFloat") (EVar "RTValue")))
(DFunDef false "cexprStamp" (PWild PWild (POr (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "RTValue"))
(DTypeSig false "appendStamp" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "appendStamp" ((PCon "RTValue") (PCon "RTValue")) (EVar "RTString"))
(DFunDef false "appendStamp" ((PVar "a") (PCon "RTValue")) (EVar "a"))
(DFunDef false "appendStamp" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "negationStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))))
(DFunDef false "negationStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "x")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EVar "RTInt") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arithStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))))
(DFunDef false "arithStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "l") (PVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "RTU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "RTI64") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EVar "RTInt") (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r"))))))))
(DTypeSig false "stampOrElse" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "stampOrElse" ((PCon "RTValue") (PVar "b")) (EVar "b"))
(DFunDef false "stampOrElse" ((PVar "a") PWild) (EVar "a"))
(DTypeSig true "envBindGroup" (TyFun (TyCon "CBind") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroup" ((PCon "CBind" (PVar "name") PWild PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env")))
(DTypeSig true "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" ((PVar "binds") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "envBindGroup") (EVar "g")) (EVar "acc")))) (EVar "env")) (EVar "binds")))
(DTypeSig false "blockStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "RuntimeType")))))
(DFunDef false "blockStamp" (PWild PWild (PList)) (EVar "RTValue"))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "rest")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "rest")))
(DTypeSig false "armsStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "RuntimeType")))))
(DFunDef false "armsStamp" ((PVar "prog") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "RTValue")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "isPolyNumBinop" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isPolyNumBinop" ((PVar "prog") (PVar "env") (PVar "l") (PVar "r")) (EBinOp "||" (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "l")) (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "r"))))
(DTypeSig false "isPolyNumOperand" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isPolyNumOperand" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue"))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "isPolyNumOperand" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))))
(DTypeSig true "appHead" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "appHead" ((PCon "CApp" (PVar "f") PWild PWild)) (EApp (EVar "appHead") (EVar "f")))
(DFunDef false "appHead" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "appHead") (EVar "e")))
(DFunDef false "appHead" ((PVar "e")) (EVar "e"))
(DData Public "WasmDemandInputs" () ((variant "WasmDemandInputs" (ConNamed (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "trmcVerdicts" (TyCon "TrmcVerdicts")) (field "dispatchGroups" (TyApp (TyCon "List") (TyCon "DispGroup")))))) ())
(DData Public "PlannedImport" () ((variant "PlannedImport" (ConNamed (field "namespace" (TyCon "String")) (field "field" (TyCon "String")) (field "watSymbol" (TyCon "String")) (field "signature" (TyCon "String")) (field "parameterCount" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlannedImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) (PRec "PlannedImport" ((rf "namespace" (PVar "$der$b0")) (rf "field" (PVar "$der$b1")) (rf "watSymbol" (PVar "$der$b2")) (rf "signature" (PVar "$der$b3")) (rf "parameterCount" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlannedImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlannedImport {")) (ELit (LString " namespace = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", field = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", watSymbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parameterCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "WasmDemandPlan" () ((variant "WasmDemandPlan" (ConNamed (field "sourceDemand" (TyCon "WasmDemand")) (field "sourceHostKeys" (TyApp (TyCon "List") (TyCon "String"))) (field "jsImports" (TyApp (TyCon "List") (TyCon "JsImport"))) (field "useRef" (TyCon "Bool")) (field "useClos" (TyCon "Bool")) (field "stringOps" (TyCon "Bool")) (field "representation" (TyCon "WasmDemand")) (field "representationTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "helpers" (TyApp (TyCon "List") (TyCon "String"))) (field "intHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusIntHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "siteRuntime" (TyCon "Bool")) (field "nonexhaustiveRuntime" (TyCon "Bool")) (field "imports" (TyApp (TyCon "List") (TyCon "PlannedImport"))) (field "catalogFamilies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "methodSlotTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "closureUse" (TyCon "ClosureUse"))))) ())
(DData Private "HelperAcc" () ((variant "HelperAcc" (ConNamed (field "helpers" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ints" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "site" (TyCon "Bool")) (field "nonexh" (TyCon "Bool")) (field "patternTuples" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "patternList" (TyCon "Bool")) (field "refRead" (TyCon "Bool"))))) ())
(DTypeSig false "emptyHelpers" (TyCon "HelperAcc"))
(DFunDef false "emptyHelpers" () (ERecordCreate "HelperAcc" ((fa "helpers" (EVar "omEmpty")) (fa "ints" (EVar "omEmpty")) (fa "site" (EVar "False")) (fa "nonexh" (EVar "False")) (fa "patternTuples" (EVar "omEmpty")) (fa "patternList" (EVar "False")) (fa "refRead" (EVar "False")))))
(DTypeSig false "need" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "need" ((PVar "acc") (PVar "name")) (ERecordUpdate (EVar "acc") ((fa "helpers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "helpers"))))))
(DTypeSig false "needMany" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperAcc"))))
(DFunDef false "needMany" () (EApp (EVar "fold") (EVar "need")))
(DTypeSig false "needTrap" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needTrap" ((PVar "acc")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "stderrByteImportLines")))))
(DTypeSig false "needSite" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needSite" ((PVar "acc")) (ERecordUpdate (EApp (EApp (EVar "needMany") (EApp (EVar "needTrap") (EVar "acc"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "trapIntRuntimeLines")))) ((fa "site" (EVar "True")))))
(DTypeSig false "needInt" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "needInt" ((PVar "acc") (PVar "name")) (ERecordUpdate (EApp (EVar "needSite") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intRuntimeLines")))) ((fa "ints" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "ints"))))))
(DTypeSig true "wasmFamilyTag" (TyFun (TyCon "WasmFamily") (TyCon "String")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmStr")) (ELit (LString "str")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmLeaf")) (ELit (LString "leaf")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmArray")) (ELit (LString "array")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmByteBlock")) (ELit (LString "bytes")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmRefCell")) (ELit (LString "ref")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmConstant")) (ELit (LString "constant")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmFallthrough")) (ELit (LString "fallthrough")))
(DTypeSig false "catalogFamilies" (TyFun (TyCon "ExternRequirements") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))))
(DFunDef false "catalogFamilies" ((PVar "req")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EApp (EApp (EVar "map") (ELam ((PVar "family")) (ETuple (EVar "key") (EVar "family")))) (EApp (EVar "wasmFamily") (EVar "key")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "req") "rows")))
(DTypeSig false "selectedFallthroughSymbols" (TyFun (TyCon "ExternRequirements") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "selectedFallthroughSymbols" ((PVar "requirements") (PVar "families")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EVar "families")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "selected") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "index")) (arm (PCon "Some" (PCon "WasmFallthrough")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "row") "declaration") "symbol")) (ELit LUnit)) (EVar "selected"))) (arm PWild () (EVar "selected")))) (arm (PCon "ForeignRequirement" PWild PWild) () (EVar "selected"))))) (EVar "omEmpty")) (EFieldAccess (EVar "requirements") "rows")))))
(DTypeSig true "planWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyCon "WasmDemandPlan"))))))
(DFunDef false "planWasmDemand" ((PVar "constructors") (PVar "inputs") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild (PVar "facts"))) (PVar "req")) (EBlock (DoLet false false (PTuple (PVar "source") (PVar "hostKeys") PWild) (EApp (EApp (EApp (EApp (EVar "wasmDemandOf") (EApp (EVar "requirementFacts") (EVar "req"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "requirementHostRows") (EVar "req")))) (EVar "omEmpty"))) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "js") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "symbol") (PTuple (PVar "host") (PTuple (PVar "params") (PVar "result"))))) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "symbol")) (fa "jsName" (EVar "host")) (fa "params" (EVar "params")) (fa "result" (EVar "result")))))) (EApp (EVar "requirementHostRows") (EVar "req")))) (DoLet false false (PVar "str") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesStr") (EFieldAccess (EVar "facts") "factExterns")) (EVar "groups")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStr"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")))) (DoLet false false (PVar "ctx") (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EVar "inputs") "ctorFloatFields")) (EVar "cp"))) (DoLet false false (PVar "clos") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bindUsesClosures") (EFieldAccess (EVar "ctx") "fnNames")) (EVar "ctorArs"))) (EVar "groups"))) (DoLet false false (PVar "refMode") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "clos") (EApp (EApp (EVar "programUsesAdt") (EVar "groups")) (EVar "ctorArs"))) (EApp (EVar "isNonEmptyL") (EVar "impls"))) (EVar "str")) (EFieldAccess (EVar "source") "refBox")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "source") "tupleArities"))) (EApp (EApp (EVar "any") (EApp (EVar "hasUse") (EVar "source"))) (EListLit (EVar "UseList") (EVar "UseArray") (EVar "UseRng") (EVar "UseHash") (EVar "UseFloat") (EVar "UseU64") (EVar "UseI64") (EVar "UseStrSearch") (EVar "UseCharClass") (EVar "UseReadJob")))) (EApp (EVar "isNonEmptyL") (EVar "hostKeys"))) (EApp (EVar "isNonEmptyL") (EVar "js"))) (EApp (EApp (EVar "any") (EVar "bindCallsMethod")) (EVar "groups")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "need") (EVar "emptyHelpers")) (ELit (LString "ioRuntimeLines")))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sourceRoots") (EVar "source")) (EVar "str")) (EVar "clos")) (EVar "hostKeys")) (EVar "js")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "walk") (ERecordCreate "HelperWalk" ((fa "types" (EVar "ctx")) (fa "refMode" (EVar "refMode")) (fa "strings" (EVar "str"))))) (DoLet false false (PVar "roots") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "envEmpty"))) (EVar "roots")) (EVar "groups"))) (DoLet false false (PVar "roots") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hImpl") (EVar "walk"))) (EVar "roots")) (EVar "impls"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EVar "implFailureRoots") (EVar "roots")) (EVar "impls")) (EVar "roots"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EVar "printRoots") (EVar "ctx")) (EFieldAccess (EVar "facts") "factEntryOutcome")) (EVar "groups")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "families") (EApp (EVar "catalogFamilies") (EVar "req"))) (DoLet false false (PVar "selected") (EApp (EApp (EVar "selectedFallthroughSymbols") (EVar "req")) (EVar "families"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "fnValueUses") (EVar "selected")) (EVar "cp"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closeHelpers") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (EVar "roots"))) (DoLet false false (PVar "census") (EIf (EVar "refMode") (EVar "closed") (EApp (EApp (EVar "closeHelpers") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hImpl") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True")))))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hBind") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True"))))) (EVar "envEmpty"))) (EVar "closed")) (EVar "groups"))) (EVar "impls"))))) (DoLet false false (PVar "renderClos") (EBinOp "||" (EVar "clos") (EApp (EApp (EVar "omHasKey") (ELit (LString "closApplyLines"))) (EFieldAccess (EVar "closed") "helpers")))) (DoLet false false (PVar "representation") (EApp (EApp (EApp (EVar "representationOf") (EVar "source")) (EVar "str")) (EVar "closed"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "physicalImports") (EVar "closed")) (EVar "hostKeys")) (EVar "js"))) (DoExpr (ERecordCreate "WasmDemandPlan" ((fa "sourceDemand" (EVar "source")) (fa "sourceHostKeys" (EVar "hostKeys")) (fa "jsImports" (EVar "js")) (fa "useRef" (EVar "refMode")) (fa "useClos" (EVar "renderClos")) (fa "stringOps" (EVar "str")) (fa "representation" (EVar "representation")) (fa "representationTypes" (EApp (EApp (EApp (EApp (EApp (EVar "physicalTypes") (EVar "constructors")) (EVar "cp")) (EVar "refMode")) (EVar "renderClos")) (EVar "representation"))) (fa "helpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "helpers"))) (fa "intHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "ints"))) (fa "censusHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "helpers"))) (fa "censusIntHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "ints"))) (fa "siteRuntime" (EFieldAccess (EVar "closed") "site")) (fa "nonexhaustiveRuntime" (EFieldAccess (EVar "closed") "nonexh")) (fa "imports" (EVar "imports")) (fa "catalogFamilies" (EVar "families")) (fa "fnValues" (EVar "values")) (fa "methodSlotTypes" (EApp (EApp (EVar "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (fa "closureUse" (EVar "everyClosureUse")))))))
(DTypeSig false "hasUse" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "WasmUse") (TyCon "Bool"))))
(DFunDef false "hasUse" ((PVar "demand") (PVar "u")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "demand") "uses")))
(DTypeSig false "sourceRoots" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))))
(DFunDef false "sourceRoots" ((PVar "source") (PVar "str") (PVar "clos") (PVar "keys") (PVar "js") (PVar "acc")) (EBlock (DoLet false false (PVar "acc") (EIf (EVar "clos") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EVar "str") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioStrRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PTuple (PVar "u") (PVar "block"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "u")) (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc")) (EListLit (ETuple (EVar "UseStrLeaf") (ELit (LString "strLeafRuntimeLines"))) (ETuple (EVar "UseRng") (ELit (LString "rngRuntimeLines"))) (ETuple (EVar "UseHash") (ELit (LString "hashRuntimeLines"))) (ETuple (EVar "UseFloatHash") (ELit (LString "hashFloatRuntimeLines"))) (ETuple (EVar "UseFloatRng") (ELit (LString "randomFloatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRuntimeLines"))) (ETuple (EVar "UseU64") (ELit (LString "u64RuntimeLines"))) (ETuple (EVar "UseI64") (ELit (LString "i64RuntimeLines"))) (ETuple (EVar "UseStrSearch") (ELit (LString "strSearchRuntimeLines"))) (ETuple (EVar "UseStrToInt") (ELit (LString "strToIntRuntimeLines"))) (ETuple (EVar "UseStrReverse") (ELit (LString "strReverseRuntimeLines"))) (ETuple (EVar "UseStrJoin") (ELit (LString "strJoinRuntimeLines"))) (ETuple (EVar "UseStrCodec") (ELit (LString "strCodecRuntimeLines"))) (ETuple (EVar "UseByteBlock") (ELit (LString "byteBlockRuntimeLines"))) (ETuple (EVar "UseCharFromCode") (ELit (LString "charFromCodeRuntimeLines"))) (ETuple (EVar "UseCharClass") (ELit (LString "charClassRuntimeLines"))) (ETuple (EVar "UseEPut") (ELit (LString "stderrRuntimeLines"))) (ETuple (EVar "UseStdinBytes") (ELit (LString "ioReadAllBytesLines"))) (ETuple (EVar "UseReadJob") (ELit (LString "readJobRuntimeLines")))))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStrLeaf")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseList"))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseHash")) (EVar "str")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "hashStringRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "floatRemRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PTuple (PVar "key") (PVar "block"))) (EIf (EApp (EApp (EVar "contains") (EVar "key")) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc")) (EVar "hostHelperRoots"))) (DoLet false false (PVar "acc") (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "mdk_file_exists"))) (EVar "keys")) (EApp (EApp (EVar "contains") (ELit (LString "mdk_path_entry_exists"))) (EVar "keys"))) (EApp (EApp (EVar "contains") (ELit (LString "mdk_os_entropy"))) (EVar "keys"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioRefusedPanicLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_os_entropy"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "osEntropyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "mdk_read_file"))) (EVar "keys")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFileBytes"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "readFileBytesLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_file_commit"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "writeFileBytesLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "mdk_read_file"))) (EVar "keys")) (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_file_commit"))) (EVar "keys"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFileBytes"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "copyFileLines"))) (EVar "acc"))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "params"))) (EVar "js"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "h")) (EBinOp "||" (EBinOp "==" (EVar "h") (ELit (LString "String"))) (EBinOp "==" (EVar "h") (ELit (LString "Array")))))) (EVar "heads")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioPushPathMoreLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "jsffiArrayLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "imp")) (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "String"))))) (EVar "js")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "jsffiResultStrLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "imp")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Int"))) (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Char")))) (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EFieldAccess (EVar "imp") "params"))))) (EVar "js")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "stderrByteImportLines"))) (EVar "acc")))))
(DTypeSig false "hostHelperRoots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostHelperRoots" () (EListLit (ETuple (ELit (LString "mdk_path_push")) (ELit (LString "ioPushPathLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_grant_push")) (ELit (LString "ioPushGrantLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushGrantMoreLines"))) (ETuple (ELit (LString "mdk_result_len")) (ELit (LString "ioResultLines"))) (ETuple (ELit (LString "mdk_read_file")) (ELit (LString "ioReadFileLines"))) (ETuple (ELit (LString "mdk_fetch_text")) (ELit (LString "ioFetchTextLines"))) (ETuple (ELit (LString "mdk_file_exists")) (ELit (LString "ioFileExistsLines"))) (ETuple (ELit (LString "mdk_path_entry_exists")) (ELit (LString "ioPathEntryExistsLines"))) (ETuple (ELit (LString "mdk_canonicalize_path")) (ELit (LString "ioCanonicalizeLines"))) (ETuple (ELit (LString "mdk_write_file")) (ELit (LString "ioWriteFileLines"))) (ETuple (ELit (LString "mdk_append_file")) (ELit (LString "ioAppendFileLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioRenameLines"))) (ETuple (ELit (LString "mdk_list_dir")) (ELit (LString "ioListDirLines"))) (ETuple (ELit (LString "mdk_stat_file")) (ELit (LString "ioStatFileLines"))) (ETuple (ELit (LString "mdk_make_dir")) (ELit (LString "ioMakeDirLines"))) (ETuple (ELit (LString "mdk_create_private_entry")) (ELit (LString "ioCreatePrivateEntryLines"))) (ETuple (ELit (LString "mdk_remove_file")) (ELit (LString "ioRemoveFileLines"))) (ETuple (ELit (LString "mdk_remove_dir")) (ELit (LString "ioRemoveDirLines"))) (ETuple (ELit (LString "mdk_fsync")) (ELit (LString "ioFsyncLines"))) (ETuple (ELit (LString "mdk_file_mode")) (ELit (LString "ioFileModeLines"))) (ETuple (ELit (LString "mdk_write_file_mode")) (ELit (LString "ioWriteFileModeLines"))) (ETuple (ELit (LString "mdk_is_symlink")) (ELit (LString "ioIsSymlinkLines"))) (ETuple (ELit (LString "mdk_set_file_mode")) (ELit (LString "ioSetFileModeLines"))) (ETuple (ELit (LString "mdk_make_temp_dir")) (ELit (LString "ioMakeTempDirLines"))) (ETuple (ELit (LString "mdk_read_link")) (ELit (LString "ioReadLinkLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioCreateSymlinkLines"))) (ETuple (ELit (LString "mdk_set_modified_time")) (ELit (LString "ioSetModifiedTimeLines"))) (ETuple (ELit (LString "mdk_get_env")) (ELit (LString "ioGetEnvLines"))) (ETuple (ELit (LString "mdk_read_line")) (ELit (LString "ioReadLineLines"))) (ETuple (ELit (LString "mdk_read_all")) (ELit (LString "ioReadAllLines"))) (ETuple (ELit (LString "mdk_read_exactly")) (ELit (LString "ioReadExactlyLines"))) (ETuple (ELit (LString "mdk_executable_path")) (ELit (LString "ioExecutablePathLines"))) (ETuple (ELit (LString "mdk_args_count")) (ELit (LString "ioArgsLines"))) (ETuple (ELit (LString "mdk_str_to_float")) (ELit (LString "floatStrLines"))) (ETuple (ELit (LString "mdk_float_fixed")) (ELit (LString "floatFixedLines"))) (ETuple (ELit (LString "mdk_float_sig")) (ELit (LString "floatSigLines")))))
(DTypeSig true "hasWasmHelper" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWasmHelper" ((PVar "plan") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "plan") "helpers")))
(DTypeSig true "censusWasmDemand" (TyFun (TyCon "WasmDemandPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "censusWasmDemand" ((PVar "plan")) (ERecordUpdate (EVar "plan") ((fa "helpers" (EFieldAccess (EVar "plan") "censusHelpers")) (fa "intHelpers" (EFieldAccess (EVar "plan") "censusIntHelpers")))))
(DTypeSig true "selectWasmBin" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Bool") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "String")))))))))
(DFunDef false "selectWasmBin" ((PVar "ctx") (PVar "str") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EIf (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))) (ELit (LString "int-fixed")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "U64")))) (ELit (LString "u64")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "I64")))) (ELit (LString "i64")) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "Int")))) (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EVar "isWordTag") (EVar "tag")))) (ELit (LString "int")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EBinOp "==" (EVar "tag") (ELit (LString "String")))) (ELit (LString "string")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "RTFloat"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "r")) (EVar "RTFloat")))) (ELit (LString "float")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EVar "str")) (ELit (LString "compare")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r"))) (ELit (LString "compare-number")) (EIf (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r"))) (EBinOp "++" (ELit (LString "value-")) (EVar "op")) (ELit (LString "int"))))))))))))
(DTypeSig false "isWordTag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordTag" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Char"))) (EBinOp "==" (EVar "tag") (ELit (LString "Bool")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DData Private "HelperWalk" () ((variant "HelperWalk" (ConNamed (field "types" (TyCon "WasmTypeContext")) (field "refMode" (TyCon "Bool")) (field "strings" (TyCon "Bool"))))) ())
(DTypeSig false "hBind" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CBind") (TyCon "HelperAcc"))))))
(DFunDef false "hBind" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "env"))) (EVar "acc")) (EVar "clauses")))))
(DTypeSig false "hClause" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CClause") (TyCon "HelperAcc"))))))
(DFunDef false "hClause" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EVar "acc")) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "hImpl" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CImplEntry") (TyCon "HelperAcc")))))
(DFunDef false "hImpl" ((PVar "walk") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b"))))))
(DTypeSig false "implFailureRoots" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "HelperAcc"))))
(DFunDef false "implFailureRoots" ((PVar "acc") (PVar "entries")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "clause")) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))))) (DoLet false false (PVar "groupKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "groupKey")) (EBinOp "::" (EVar "clause") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "groupKey")) (EVar "index"))))) (EVar "index")))))) (EVar "omEmpty")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "key")) (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (EApp (EVar "needTrap") (EVar "a")) (EVar "a")))))) (EVar "acc")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "lamParamTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "HelperAcc"))))
(DFunDef false "lamParamTrap" ((PVar "acc") (PVar "pats")) (EIf (EApp (EApp (EVar "any") (EVar "isTestedParam")) (EVar "pats")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "isTestedParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isTestedParam" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "any") (EVar "isTestedParam")) (EVar "ps")))
(DFunDef false "isTestedParam" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "isTestedParam") (EVar "p")))
(DFunDef false "isTestedParam" ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))
(DTypeSig false "localFunctionRoots" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "localFunctionRoots" ((PVar "refMode") (PVar "acc") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EVar "refMode") (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "hPat" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyCon "HelperAcc")))))
(DFunDef false "hPat" ((PCon "True") (PVar "acc") (PCon "PLit" (PCon "LString" PWild))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (EVar "acc")) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps")))) (EApp (EVar "listLen") (EVar "ps"))) (EFieldAccess (EVar "acc") "patternTuples")))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "a"))) (EVar "b")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EVar "p")))
(DFunDef false "hPat" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "hExpr" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "hExpr" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "branch") (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "walk") "strings")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (ELit (LString "int")))) (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "branch") (ELit (LString "compare"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueEqRuntimeLines"))) (EIf (EBinOp "==" (EVar "branch") (ELit (LString "compare-number"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueCmpNumRuntimeLines"))) (EIf (EBinOp "==" (EVar "branch") (ELit (LString "string"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "strSearchRuntimeLines"))) (EVar "acc"))))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch")) (EApp (EApp (EVar "need") (EVar "acc")) (EBinOp "++" (EBinOp "++" (ELit (LString "value")) (EApp (EVar "valueOpBlock") (EVar "op"))) (ELit (LString "RuntimeLines")))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "branch") (ELit (LString "int"))) (EApp (EVar "not") (EApp (EVar "isTaggedFixedHead") (EVar "tag")))) (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch"))) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (EApp (EVar "intOpName") (EVar "op"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "/=" (EVar "branch") (ELit (LString "float")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "l"))) (EVar "env")) (EVar "r"))))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "negationStamp") (EFieldAccess (EVar "walk") "types")) (EVar "env")) (EVar "tag")) (EVar "x")) (EVar "RTFloat"))) (EVar "acc") (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "neg"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))))) (clause ((PVar "acc") (PVar "env") (PAs "app" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "ctorArities")) (EVar "env")) (EVar "app"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EMatch (EVar "f") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "loc")) (EVar "name")) (EVar "args"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EMatch (EVar "f") (arm (PCon "CVar" PWild PWild) () (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "f"))))) (EVar "args"))))) (clause ((PVar "acc") (PVar "env") (PCon "CVar" (PVar "name") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EApp (EApp (EVar "externNeedsClosure") (EFieldAccess (EVar "walk") "types")) (EVar "name")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "noDeclLoc")) (EVar "name")) (EListLit))))) (clause ((PVar "acc") PWild (PCon "CMethod" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") PWild (PCon "CDict" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EApp (EApp (EVar "lamParamTrap") (EVar "acc")) (EVar "pats"))) (ELit (LString "closApplyLines"))) (EVar "acc"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "b"))) (clause ((PVar "acc") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PVar "env") (PCon "CLet" (PVar "recFlag") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PVar "acc") (EMatch (ETuple (EVar "recFlag") (EVar "pat") (EVar "a")) (arm (PTuple (PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "a"))) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CBind" PWild (PVar "cs") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "inner")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "CBind") (ELit (LString "$local"))) (EVar "cs")) (EVar "loc")) (EVar "bid"))))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "hStmts") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "stmts"))) (clause ((PVar "acc") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "hTree") (EFieldAccess (EVar "walk") "refMode")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "acc") (PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PVar "env") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") (PLit (LString "value")) (PLit (LString "")) PWild)) (EApp (EApp (EApp (EVar "go") (ERecordUpdate (EVar "acc") ((fa "refRead" (EVar "True"))))) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "e"))) (clause ((PVar "acc") PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "externNeedsClosure" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "externNeedsClosure" ((PVar "ctx") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "ctx") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "Some" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "shape") "loweredCoreArity") (ELit (LInt 0))) (EMatch (EApp (EVar "wasmFamily") (EVar "key")) (arm (PCon "Some" (PVar "family")) () (EApp (EVar "isWasmExternFamily") (EVar "family"))) (arm (PCon "None") () (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hStmts" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "HelperAcc"))))))
(DFunDef false "hStmts" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "lam"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "x"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "hArm" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CArm") (TyCon "HelperAcc"))))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "acc") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "inner")) (EVar "b")))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))))
(DTypeSig false "hGuards" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "HelperAcc") (TyCon "Env"))))))))
(DFunDef false "hGuards" ((PVar "walk") (PVar "env") (PVar "acc") (PVar "pat") (PVar "guards")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "a") (PVar "scope")) (PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBool" (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "a")) (EVar "scope")) (EVar "x")) (EVar "scope"))) (arm (PCon "CGBind" (PVar "p") (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "a")) (EVar "p"))) (EVar "scope")) (EVar "x")) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "scope"))))))) (ETuple (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env")))) (EVar "guards")))
(DTypeSig false "hTree" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTree") (TyCon "HelperAcc")))))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTGuard" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "hBranch") (EVar "refMode"))) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "hTree" (PWild (PVar "acc") (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild))) (EVar "acc"))
(DTypeSig false "hBranch" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTBranch") (TyCon "HelperAcc")))))
(DFunDef false "hBranch" ((PVar "refMode") (PVar "acc") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "head") (arm (PCon "HLit" (PVar "lit")) () (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EApp (EVar "PLit") (EVar "lit")))) (arm (PCon "HCons") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HNil") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HTuple" (PVar "n")) () (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "n"))) (EVar "n")) (EFieldAccess (EVar "acc") "patternTuples")))))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "tree")))))
(DTypeSig false "locatedTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedTrap" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (EApp (EVar "needSite") (EVar "acc")) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "locatedNonexh" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedNonexh" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (ERecordUpdate (EApp (EVar "needSite") (EVar "acc")) ((fa "nonexh" (EVar "True")))) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "argCheckedExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "argCheckedExterns" () (EListLit (ELit (LString "arrayMake")) (ELit (LString "arrayMakeWith")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "bytesToFloat64"))))
(DTypeSig false "i32ArgExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i32ArgExterns" () (EListLit (ELit (LString "stringSlice")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "floatToFixed")) (ELit (LString "floatToSignificant")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockBlit"))))
(DTypeSig false "runtimeRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "HelperAcc")))))))
(DFunDef false "runtimeRoots" ((PVar "ctx") (PVar "acc") (PVar "loc") (PVar "symbol") (PVar "args")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftLeft")) (ELit (LString "intShiftLeft")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "left")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftRight")) (ELit (LString "intShiftRight")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "right")))) (arm (PCon "Some" (PLit (LString "panic"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "argCheckedExterns")))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "argCheckRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "i32ArgExterns")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intI32RuntimeLines")))) (arm (PCon "Some" (PLit (LString "stringSliceBytes"))) () (EApp (EApp (EVar "needMany") (EApp (EVar "needSite") (EVar "acc"))) (EListLit (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))) (arm (PCon "Some" (PLit (LString "indexError"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAt"))) (EBinOp "==" (EVar "key") (ELit (LString "sliceError")))))) (EApp (EApp (EVar "need") (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (ELit (LString "trapIntRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "==" (EVar "key") (ELit (LString "panicAt")))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "trapIntRuntimeLines"))) (EApp (EVar "needTrap") (EVar "acc")))) (DoExpr (EMatch (EVar "args") (arm (PCons (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) PWild) () (EVar "acc")) (arm PWild () (EApp (EVar "needSite") (EVar "acc"))))))) (arm PWild () (EVar "acc"))))
(DTypeSig false "intOpName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOpName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOpName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOpName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOpName" (PWild) (ELit (LString "div")))
(DTypeSig false "valueOpBlock" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueOpBlock" ((PLit (LString "+"))) (ELit (LString "Add")))
(DFunDef false "valueOpBlock" ((PLit (LString "-"))) (ELit (LString "Sub")))
(DFunDef false "valueOpBlock" ((PLit (LString "*"))) (ELit (LString "Mul")))
(DFunDef false "valueOpBlock" ((PLit (LString "/"))) (ELit (LString "Div")))
(DFunDef false "valueOpBlock" (PWild) (ELit (LString "Mod")))
(DTypeSig false "printRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyApp (TyCon "Option") (TyCon "EntryFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))
(DFunDef false "printRoots" ((PVar "ctx") (PVar "outcome") (PVar "groups") (PVar "acc")) (EBlock (DoLet false false (PVar "body") (EApp (EApp (EVar "filterMap") (EVar "mainBodyD")) (EVar "groups"))) (DoExpr (EMatch (EVar "body") (arm (PCons (PVar "e") PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "varStamp") (EVar "ctx")) (EVar "envEmpty")) (ELit (LString "main")))) (DoLet false false (PVar "stamp") (EMatch (EVar "outcome") (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsUnit"))) (EVar "RTUnit")) (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsFloat"))) (EVar "RTFloat")) (arm PWild () (EIf (EBinOp "==" (EVar "own") (EVar "RTValue")) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "envEmpty")) (EVar "e")) (EVar "own"))))) (DoExpr (EIf (EBinOp "==" (EVar "stamp") (EVar "RTFloat")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "floatRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))) (EIf (EBinOp "==" (EVar "stamp") (EVar "RTChar")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")))) (EVar "acc")))))) (arm (PList) () (EVar "acc"))))))
(DTypeSig false "mainBodyD" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "mainBodyD" ((PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "e"))) PWild PWild)) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "mainBodyD" (PWild) (EVar "None"))
(DTypeSig false "representationOf" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "WasmDemand")))))
(DFunDef false "representationOf" ((PVar "source") (PVar "str") (PVar "acc")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "flatMap") (EVar "helperTypes")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EBinOp "||" (EVar "str") (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EVar "types"))) (EApp (EApp (EVar "contains") (ELit (LString "u8arr"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EFieldAccess (EVar "source") "uses")) (EVar "UseStr")) (EFieldAccess (EVar "source") "uses"))) (DoLet false false (PVar "uses") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EVar "types")) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseArray")) (EVar "uses"))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EFieldAccess (EVar "acc") "patternList") (EApp (EApp (EVar "contains") (ELit (LString "C_Cons"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseList")) (EVar "uses"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "intToString")) (EFieldAccess (EVar "source") "tupleArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "extraTuples") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "patternTuples"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "patternTuples")))) (DoExpr (ERecordUpdate (EVar "source") ((fa "uses" (EVar "uses")) (fa "refBox" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "source") "refBox") (EFieldAccess (EVar "acc") "refRead")) (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EVar "types")))) (fa "tupleArities" (EBinOp "++" (EFieldAccess (EVar "source") "tupleArities") (EVar "extraTuples"))))))))
(DTypeSig true "reservedTypeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reservedTypeRootName" ((PVar "name")) (EBinOp "++" (ELit (LString "T_")) (EApp (EVar "injectiveIdent") (EVar "name"))))
(DTypeSig false "physicalTypes" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "physicalTypes" (PWild PWild (PCon "False") PWild PWild) (EListLit (ELit (LString "boxint")) (ELit (LString "float"))))
(DFunDef false "physicalTypes" ((PVar "constructors") (PAs "cp" (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (PCon "True") (PVar "clos") (PVar "rep")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "dictarr")) (ELit (LString "slotarr")) (ELit (LString "dict")) (ELit (LString "T_Option")) (ELit (LString "C_Some")) (ELit (LString "T_Result")) (ELit (LString "C_Ok")) (ELit (LString "C_Err")) (ELit (LString "T_Ordering"))) (EApp (EApp (EVar "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (EIf (EVar "clos") (EVar "closPhysicalTypes") (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseStr")) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseList")) (EListLit (ELit (LString "T_List")) (ELit (LString "C_Cons"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EListLit (EApp (EVar "reservedTypeRootName") (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EVar "n")))) (EBinOp "++" (ELit (LString "C_Tup")) (EApp (EVar "intToString") (EVar "n")))))) (EFieldAccess (EVar "rep") "tupleArities"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseArray")) (EListLit (ELit (LString "arr"))) (EListLit))) (EIf (EFieldAccess (EVar "rep") "refBox") (EListLit (ELit (LString "refbox"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseU64")) (EListLit (ELit (LString "u64"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseI64")) (EListLit (ELit (LString "i64"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "ty")) (EListLit (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Ordering")))) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredRuntimeType") (EVar "constructors")) (EVar "ty")))) (EListLit) (EBinOp "++" (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EVar "constructors")) (EVar "ctor"))) (ELit (LInt 0))) (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor")))) (EListLit)))))) (EVar "ctorTypes")))) (EVar "omEmpty"))))
(DTypeSig false "closPhysicalTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "closPhysicalTypes" () (EListLit (ELit (LString "argarr")) (ELit (LString "clos"))))
(DTypeSig true "slotTypeMax" (TyCon "Int"))
(DFunDef false "slotTypeMax" () (ELit (LInt 64)))
(DTypeSig false "slotTypeArities" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "slotTypeArities" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") (PVar "mctx") (PVar "facts"))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "impls")) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "bindCallsMethod")) (EVar "binds")))) (EListLit) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EVar "omFromPairs") (EVar "mctx")) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EVar "map") (EApp (EVar "slotArityOfFact") (EVar "contexts"))) (EFieldAccess (EVar "facts") "factMethodResults"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EVar "arities")))) (ERangeList (ELit (LInt 1)) (EVar "slotTypeMax") true))))))
(DTypeSig false "bindCallsMethod" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindCallsMethod" () (EApp (EApp (EVar "CW.foldBindBodies") (ELam ((PVar "seen") (PVar "e")) (EBinOp "||" (EVar "seen") (EApp (EVar "isMethodRef") (EVar "e"))))) (EVar "False")))
(DTypeSig false "isMethodRef" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isMethodRef" ((PCon "CMethod" PWild PWild)) (EVar "True"))
(DFunDef false "isMethodRef" (PWild) (EVar "False"))
(DTypeSig false "slotArityOfFact" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "MethodResultFact") (TyCon "Int"))))
(DFunDef false "slotArityOfFact" ((PVar "contexts") (PVar "row")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EFieldAccess (EVar "row") "iface")) (EFieldAccess (EVar "row") "method"))) (EVar "contexts")))) (EFieldAccess (EVar "row") "valueArity")))
(DTypeSig false "addUse" (TyFun (TyApp (TyCon "List") (TyCon "WasmUse")) (TyFun (TyCon "WasmUse") (TyApp (TyCon "List") (TyCon "WasmUse")))))
(DFunDef false "addUse" ((PVar "uses") (PVar "use")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "use")))) (EVar "uses")) (EVar "uses") (EBinOp "::" (EVar "use") (EVar "uses"))))
(DTypeSig true "helperOrder" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperOrder" () (EListLit (ELit (LString "closApplyLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")) (ELit (LString "valueEqRuntimeLines")) (ELit (LString "valueAddRuntimeLines")) (ELit (LString "valueSubRuntimeLines")) (ELit (LString "valueMulRuntimeLines")) (ELit (LString "valueDivRuntimeLines")) (ELit (LString "valueModRuntimeLines")) (ELit (LString "valueCmpNumRuntimeLines")) (ELit (LString "u64RuntimeLines")) (ELit (LString "i64RuntimeLines")) (ELit (LString "stderrRuntimeLines")) (ELit (LString "rngRuntimeLines")) (ELit (LString "hashRuntimeLines")) (ELit (LString "hashStringRuntimeLines")) (ELit (LString "floatRemRuntimeLines")) (ELit (LString "floatRuntimeLines")) (ELit (LString "hashFloatRuntimeLines")) (ELit (LString "randomFloatRuntimeLines")) (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strToIntRuntimeLines")) (ELit (LString "strReverseRuntimeLines")) (ELit (LString "strJoinRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "strCodecRuntimeLines")) (ELit (LString "byteBlockRuntimeLines")) (ELit (LString "charFromCodeRuntimeLines")) (ELit (LString "charClassRuntimeLines")) (ELit (LString "readJobRuntimeLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRefusedPanicLines")) (ELit (LString "ioReadFileLines")) (ELit (LString "ioFetchTextLines")) (ELit (LString "ioFileExistsLines")) (ELit (LString "ioPathEntryExistsLines")) (ELit (LString "ioCanonicalizeLines")) (ELit (LString "ioWriteFileLines")) (ELit (LString "ioAppendFileLines")) (ELit (LString "ioRenameLines")) (ELit (LString "ioListDirLines")) (ELit (LString "ioStatFileLines")) (ELit (LString "ioMakeDirLines")) (ELit (LString "ioCreatePrivateEntryLines")) (ELit (LString "ioRemoveFileLines")) (ELit (LString "ioRemoveDirLines")) (ELit (LString "ioFsyncLines")) (ELit (LString "ioFileModeLines")) (ELit (LString "ioWriteFileModeLines")) (ELit (LString "ioIsSymlinkLines")) (ELit (LString "ioSetFileModeLines")) (ELit (LString "ioMakeTempDirLines")) (ELit (LString "ioReadLinkLines")) (ELit (LString "ioCreateSymlinkLines")) (ELit (LString "ioSetModifiedTimeLines")) (ELit (LString "ioGetEnvLines")) (ELit (LString "ioReadLineLines")) (ELit (LString "ioReadAllLines")) (ELit (LString "ioReadAllBytesLines")) (ELit (LString "ioReadExactlyLines")) (ELit (LString "ioExecutablePathLines")) (ELit (LString "jsffiArrayLines")) (ELit (LString "jsffiResultStrLines")) (ELit (LString "ioArgsLines")) (ELit (LString "writeFileBytesLines")) (ELit (LString "osEntropyLines")) (ELit (LString "readFileBytesLines")) (ELit (LString "copyFileLines")) (ELit (LString "floatStrLines")) (ELit (LString "floatFixedLines")) (ELit (LString "floatSigLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines")) (ELit (LString "intRuntimeLines")) (ELit (LString "siteRuntimeLines")) (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "argCheckRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))
(DData Public "HelperManifest" () ((variant "HelperManifest" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "HelperManifest")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HelperManifest" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "HelperManifest" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "HelperManifest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HelperManifest" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HelperManifest ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig false "helperFunctions" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest"))))
(DFunDef false "helperFunctions" ((PVar "defines") (PVar "calls")) (EApp (EApp (EApp (EVar "HelperManifest") (EVar "defines")) (EVar "calls")) (EListLit)))
(DTypeSig true "helperManifest" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "HelperManifest"))))
(DFunDef false "helperManifest" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PCon "HelperManifest" (PVar "defines") (PVar "calls") PWild) (EIf (EBinOp "==" (EVar "name") (ELit (LString "closApplyLines"))) (EApp (EVar "closApplyManifest") (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse"))) (EApp (EApp (EApp (EApp (EVar "helperManifestWith") (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines")))) (EFieldAccess (EVar "plan") "intHelpers")) (EFieldAccess (EVar "plan") "nonexhaustiveRuntime")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "HelperManifest") (EVar "defines")) (EVar "calls")) (EApp (EApp (EVar "helperNamedUses") (EVar "plan")) (EVar "name"))))))
(DTypeSig false "closApplyManifest" (TyFun (TyCon "ClosureReach") (TyCon "HelperManifest")))
(DFunDef false "closApplyManifest" ((PVar "reach")) (EBlock (DoLet false false (PVar "codes") (EApp (EVar "partialCodes") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EApp (EApp (EVar "helperFunctions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "mdk_pap"))))) (EVar "codes"))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EListLit (ETuple (ELit (LString "__mdk_apply")) (ELit (LInt 2)))) (EListLit))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EVar "applied"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "isDirectArity")) (EApp (EVar "partialCounts") (EVar "reach")))))) (EListLit)))))
(DTypeSig false "helperManifestWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "HelperManifest"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "closApplyLines"))) (EApp (EVar "closApplyManifest") (EApp (EVar "closureReach") (EVar "everyClosureUse"))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_unbox_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_wide_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_bool")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioStrRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_u8_word")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_print_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_words")) (ELit (LString "mdk_write_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strLeafRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_cp_count")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_byte_off")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_append")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_char_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_slice")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_cp_at_byte")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_slice_bytes")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_dbg_esc_byte")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_dbg_quote")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_debug_string_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_debug_char_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bytes_match_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_starts_with")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_ends_with")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strConcatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_concat")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "appendRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_append")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_append")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueEqRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_cmp")) (ELit (LString "mdk_str_eq")) (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueAddRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "add"))) (EListLit (ELit (LString "mdk_int_add")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueSubRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "sub"))) (EListLit (ELit (LString "mdk_int_sub")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueMulRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "mul"))) (EListLit (ELit (LString "mdk_int_mul")))))
(DFunDef false "helperManifestWith" ((PVar "i64") PWild PWild (PLit (LString "valueDivRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "div"))) (EBinOp "++" (EListLit (ELit (LString "mdk_int_div")) (ELit (LString "mdk_write_err_word"))) (EIf (EVar "i64") (EListLit (ELit (LString "mdk_i64_div"))) (EListLit)))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueModRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "mod"))) (EListLit (ELit (LString "mdk_float_rem")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge_num")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "u64RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_u64_shl")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_shr")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_mulhi")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "i64RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_i64_div")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "stderrRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_eprint_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_bytes")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "rngRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_rng_ensure")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_next_u64")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_int")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_random_bool")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_char")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_rng_seed")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_mix64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_bool")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashStringRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_string")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatRemRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_rem")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_to_float")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_round")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashFloatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_hash_mix64")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "randomFloatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_random_float")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_next_u64")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strSearchRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_count_occ")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_find_from")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_last_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_compare")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_cp_count")) (ELit (LString "mdk_bytes_match_at")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strToIntRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_box_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strReverseRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_reverse")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strJoinRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_join")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "utf8LossyRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_utf8_step")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_utf8_valid_count")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strCodecRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_chars")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_nbytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_emit_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_chars_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_to_utf8_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_bytes_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "byteBlockRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_bb_copy")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_bb_from_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_from_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_write_stdout")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_get")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_sha_set")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_sha_k")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_block")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_sha256")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_print_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "charFromCodeRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_from_code")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "charClassRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_is_alpha")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_space")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_punct")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_lower")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "readJobRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_job_take")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_job_cancel")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushPathLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushPathMoreLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushGrantLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_reset")) (ELit (LString "mdk_grant_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushGrantMoreLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioResultLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_io_result_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_io_result_to_str")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRefusedPanicLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_refused_panic")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_err_u8arr")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_not_utf8")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_utf8_valid_count"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFetchTextLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_fetch_text_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fetch_text"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFileExistsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_file_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPathEntryExistsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_path_entry_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_path_entry_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCanonicalizeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_canonicalize_path_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_canonicalize_path"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioWriteFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioAppendFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_append_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_append_file")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRenameLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_rename_io")) (ELit (LInt 4))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_push_grant_more")) (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_rename"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioListDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_list_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_list_dir")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioStatFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_stat_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_stat_file")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_private_entry_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_create_private_entry"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioMakeDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_make_dir"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRemoveFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_file"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRemoveDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_dir"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFsyncLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_fsync_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fsync"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_mode_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioWriteFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_mode_io")) (ELit (LInt 4))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_mode"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioIsSymlinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_is_symlink_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_is_symlink"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioSetFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_file_mode_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_file_mode")))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioMakeTempDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_temp_dir_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_make_temp_dir")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadLinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_link_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_link"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCreateSymlinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_symlink_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_create_symlink"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioSetModifiedTimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_modified_time_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_modified_time"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioGetEnvLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_get_env_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_get_env")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadLineLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_line_io")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_read_line_opt_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_line")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadAllLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadAllBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_bytes_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadExactlyLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_exactly_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_read_exactly")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioExecutablePathLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_executable_path_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_executable_path")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "jsffiArrayLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_push_ints")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_result_i64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_copy_back")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_box_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "jsffiResultStrLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_result_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioArgsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_arg_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_args_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_args_count")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "writeFileBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_bytes_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_commit"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "osEntropyLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_os_entropy_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_os_entropy")) (ELit (LString "mdk_refused_panic")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "copyFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_copy_file_io")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_read_file_bytes_io")) (ELit (LString "mdk_write_file_bytes_io")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "readFileBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_file_bytes_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatStrLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_string_to_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatFixedLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_fixed")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatSigLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_significant")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "stderrWordLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_word")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "trapIntRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_err_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild (PVar "ints") PWild (PLit (LString "intRuntimeLines"))) (EApp (EVar "intHelperManifest") (EVar "ints")))
(DFunDef false "helperManifestWith" (PWild PWild (PVar "nonexhaustive") (PLit (LString "siteRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EBinOp "::" (ETuple (ELit (LString "mdk_write_err_loc")) (ELit (LInt 1))) (EIf (EVar "nonexhaustive") (EListLit (ETuple (ELit (LString "mdk_trap_nonexh")) (ELit (LInt 1)))) (EListLit)))) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strSliceAtRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_slice_bytes_at")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_str_slice_bytes")) (ELit (LString "mdk_write_err_loc")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "argCheckRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_array_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float64_offset")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_write_err_word")) (ELit (LString "mdk_write_err_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "intI32RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_i32")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-manifest: ")) (EVar "name"))))
(DTypeSig true "helperFunctionNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperFunctionNames" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "helperManifestWith") (EVar "True")) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg")) (ELit (LString "left")) (ELit (LString "right")))) (EVar "True")) (EVar "name")) (arm (PCon "HelperManifest" (PVar "defs") PWild PWild) () (EApp (EApp (EVar "map") (EVar "fst")) (EVar "defs")))))) (EVar "helperOrder")))
(DTypeSig false "valueArithManifest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest"))))
(DFunDef false "valueArithManifest" ((PVar "op") (PVar "more")) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (EBinOp "++" (ELit (LString "mdk_value_")) (EVar "op")) (ELit (LInt 2))))) (EBinOp "++" (EListLit (ELit (LString "mdk_box_int")) (ELit (LString "mdk_unbox_int"))) (EVar "more"))))
(DTypeSig false "grantedPathCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedPathCalls" ((PVar "rest")) (EBinOp "++" (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_io_result_to_str"))) (EVar "rest")))
(DTypeSig false "writtenPathCalls" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writtenPathCalls" ((PVar "commit")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_write_file_reset")) (ELit (LString "mdk_write_file_push")) (EVar "commit"))))
(DTypeSig false "intHelperManifest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest")))
(DFunDef false "intHelperManifest" ((PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "dir")) (EApp (EApp (EVar "contains") (EVar "dir")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ETuple (ELit (LString "mdk_int_operand")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_overflow")) (ELit (LInt 4)))))) (DoLet false false (PVar "traps") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "arith")) (EApp (EVar "isEmptyL") (EVar "shifts"))) (EListLit) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word"))))) (DoExpr (EApp (EApp (EVar "helperFunctions") (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EVar "map") (EVar "intOpFunc")) (EVar "arith"))) (EApp (EApp (EVar "map") (ELam ((PVar "dir")) (ETuple (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir")) (ELit (LInt 2))))) (EVar "shifts")))) (EBinOp "++" (EVar "traps") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ELit (LString "mdk_write_err_loc")))))))))
(DTypeSig false "intOpFunc" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "intOpFunc" ((PLit (LString "neg"))) (ETuple (ELit (LString "mdk_int_neg")) (ELit (LInt 2))))
(DFunDef false "intOpFunc" ((PVar "op")) (ETuple (EBinOp "++" (ELit (LString "mdk_int_")) (EVar "op")) (ELit (LInt 3))))
(DTypeSig false "resultStrUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))
(DFunDef false "resultStrUses" () (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DTypeSig false "helperNamedUses" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "closApplyLines"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "closPhysicalTypes") (EApp (EVar "closureTypes") (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "count"))) (ETuple (EApp (EVar "WasmType") (EVar "name")) (EVar "count")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "declared")))) (EListLit (ETuple (ELit (LString "argarr")) (ELit (LInt 78))) (ETuple (ELit (LString "clos")) (ELit (LInt 8))) (ETuple (ELit (LString "clos1")) (ELit (LInt 8))) (ETuple (ELit (LString "clos2")) (ELit (LInt 10))) (ETuple (ELit (LString "clos3")) (ELit (LInt 12))) (ETuple (ELit (LString "clos4")) (ELit (LInt 14))) (ETuple (ELit (LString "closn")) (ELit (LInt 3))) (ETuple (ELit (LString "codety")) (ELit (LInt 2))) (ETuple (ELit (LString "slot2")) (ELit (LInt 3))) (ETuple (ELit (LString "slot3")) (ELit (LInt 4))) (ETuple (ELit (LString "slot4")) (ELit (LInt 5))) (ETuple (ELit (LString "slot5")) (ELit (LInt 6)))))))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 7)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strLeafRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 52))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 81)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strConcatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 5)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 15))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashStringRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 27))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 18)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strReverseRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strJoinRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 11))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 8)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 15)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 13))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 21)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 59)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "readJobRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "refbox"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushPathLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushPathMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushGrantLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioResultLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 7))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 14)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFetchTextLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCanonicalizeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Tup4"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioMakeDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRemoveFileLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRemoveDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFsyncLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioIsSymlinkLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioSetFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioMakeTempDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadLinkLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "copyFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "T_Result"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatFixedLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatSigLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "rngRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_seeded"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_state"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueEqRuntimeLines"))) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 31)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 10)))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueCmpNumRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 30)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 10)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueAddRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueSubRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueMulRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueModRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "u64RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "i64RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatRemRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "charClassRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadAllLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "stderrWordLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "intRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-uses: ")) (EVar "name"))))
(DTypeSig false "wideNamedUses" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "wideNamedUses" ((PVar "plan") (PVar "count")) (EBinOp "++" (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (EVar "count"))) (EListLit)) (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (EVar "count"))) (EListLit))))
(DTypeSig true "jsWrapperUses" (TyFun (TyCon "JsImport") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsWrapperUses" ((PVar "imp")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "jsParamUses")) (EFieldAccess (EVar "imp") "params")) (EApp (EVar "jsResultUses") (EFieldAccess (EVar "imp") "result"))))
(DTypeSig false "jsParamUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsParamUses" ((PLit (LString "Array"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "String"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" (PWild) (EListLit))
(DTypeSig false "jsResultUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsResultUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" (PWild) (EListLit))
(DTypeSig false "helperDependencies" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ELit (LString "strLeafRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ELit (LString "floatFmtImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ELit (LString "hashRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "intRuntimeLines"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadAllLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ELit (LString "ioResultLines")) (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioResultLines"))) (EListLit (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ELit (LString "ioByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "ioByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ELit (LString "rngRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "copyFileLines"))) (EListLit (ELit (LString "readFileBytesLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "writeFileBytesLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "stderrWordLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ELit (LString "strLeafRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueAddRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" ((PVar "wide") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines"))) (EIf (EVar "wide") (EListLit (ELit (LString "i64RuntimeLines"))) (EListLit))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueEqRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "strSearchRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueModRuntimeLines"))) (EListLit (ELit (LString "floatRemRuntimeLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueMulRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueSubRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild PWild) (EListLit))
(DTypeSig false "helperHostKeys" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatFmtImportLines"))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatFixedLines"))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatSigLines"))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatStrLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "mdk_append_file")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_args_count"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioByteImportLines"))) (EListLit (ELit (LString "mdk_write_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "mdk_canonicalize_path"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioExecutablePathLines"))) (EListLit (ELit (LString "mdk_executable_path"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "mdk_fetch_text"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "mdk_file_exists"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "mdk_path_entry_exists"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_stat_field"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "mdk_fsync"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "mdk_get_env"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "mdk_is_symlink"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "mdk_set_file_mode"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "mdk_make_temp_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "mdk_read_link"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "mdk_create_symlink"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "mdk_set_modified_time"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "mdk_list_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "mdk_create_private_entry"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "mdk_make_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushGrantLines"))) (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_grant_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushGrantMoreLines"))) (EListLit (ELit (LString "mdk_grant_push"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushPathLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_path_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushPathMoreLines"))) (EListLit (ELit (LString "mdk_path_push"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadAllLines"))) (EListLit (ELit (LString "mdk_read_all"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "mdk_read_all"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "mdk_read_exactly"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "mdk_read_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "mdk_read_line"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "mdk_remove_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "mdk_remove_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_rename"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioResultLines"))) (EListLit (ELit (LString "mdk_result_word")) (ELit (LString "mdk_result_len"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "mdk_stat_field")) (ELit (LString "mdk_stat_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "mdk_write_words"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "mdk_write_file")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "mdk_write_file_mode")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word"))))
(DFunDef false "helperHostKeys" ((PLit (LString "rngRuntimeLines"))) (EListLit (ELit (LString "mdk_rng_seed"))))
(DFunDef false "helperHostKeys" ((PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "mdk_os_entropy"))))
(DFunDef false "helperHostKeys" ((PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "mdk_read_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "stderrByteImportLines"))) (EListLit (ELit (LString "mdk_write_err_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "mdk_write_file_commit")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" (PWild) (EListLit))
(DTypeSig false "helperTypes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperTypes" ((PLit (LString "appendRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "byteBlockRuntimeLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "readJobRuntimeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Some")) (ELit (LString "refbox")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "closApplyLines"))) (EVar "closPhysicalTypes"))
(DFunDef false "helperTypes" ((PLit (LString "floatRuntimeLines"))) (EListLit (ELit (LString "float")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatFixedLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatSigLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatStrLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "float")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "hashFloatRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "hashStringRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushGrantLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushGrantMoreLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushPathLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushPathMoreLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRefusedPanicLines"))) (EListLit (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioResultLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRuntimeLines"))) (EListLit (ELit (LString "boxint"))))
(DFunDef false "helperTypes" ((PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "C_Tup4")) (ELit (LString "float")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "arr"))))
(DFunDef false "helperTypes" ((PLit (LString "jsffiResultStrLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "randomFloatRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "copyFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "T_Result")) (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "stderrRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strCodecRuntimeLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strConcatRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strJoinRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strLeafRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strReverseRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strSearchRuntimeLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strToIntRuntimeLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "valueAddRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueCmpNumRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueDivRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueEqRuntimeLines"))) (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "valueModRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueMulRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueSubRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "arr")) (ELit (LString "str"))))
(DFunDef false "helperTypes" (PWild) (EListLit))
(DTypeSig false "closeHelpers" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))
(DFunDef false "closeHelpers" ((PVar "wide") (PVar "acc")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "h")) (EApp (EApp (EVar "needMany") (EVar "a")) (EApp (EApp (EVar "helperDependencies") (EVar "wide")) (EVar "h"))))) (EVar "acc")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omKeys") (EFieldAccess (EVar "next") "helpers")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))) (EVar "next") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EVar "next"))))))
(DTypeSig false "physicalImports" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyApp (TyCon "List") (TyCon "PlannedImport"))))))
(DFunDef false "physicalImports" ((PVar "acc") (PVar "sourceKeys") (PVar "js")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "sourceKeys") (EApp (EApp (EVar "flatMap") (EVar "helperHostKeys")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))))) (EVar "omEmpty")))) (DoLet false false (PVar "first") (EBinOp "++" (EListLit (ELit (LString "mdk_write_byte"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_float_fmt"))) (EVar "keys")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))) (EListLit)))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "k")) (EListLit (ELit (LString "mdk_write_byte")) (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")) (ELit (LString "mdk_write_err_byte"))))))) (EVar "keys"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "plannedEnv")) (EBinOp "++" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "map") (EVar "plannedJs")) (EVar "js"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EListLit (EApp (EVar "plannedEnv") (ELit (LString "mdk_write_err_byte")))) (EListLit))))))
(DTypeSig false "plannedEnv" (TyFun (TyCon "String") (TyCon "PlannedImport")))
(DFunDef false "plannedEnv" ((PVar "key")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "result")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "None"))) (EApp (EVar "hostImportAbiOf") (EVar "key")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "env"))) (fa "field" (EVar "key")) (fa "watSymbol" (EVar "key")) (fa "signature" (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result"))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "plannedJs" (TyFun (TyCon "JsImport") (TyCon "PlannedImport")))
(DFunDef false "plannedJs" ((PVar "imp")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "jsffi"))) (fa "field" (EApp (EVar "jsImportField") (EVar "imp"))) (fa "watSymbol" (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EFieldAccess (EVar "imp") "medakaName")))) (fa "signature" (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "params")) (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "wireSignature" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "wireSignature" ((PVar "params") (PVar "result")) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (EVar "params"))) (EMatch (EVar "result") (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ")")))) (arm (PCon "None") () (ELit (LString ""))))))
(DTypeSig true "jsImportField" (TyFun (TyCon "JsImport") (TyCon "String")))
(DFunDef false "jsImportField" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "imp") "params")))) (ELit (LString "->"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "result"))) (ELit (LString ""))))
(DTypeSig true "hostImportSigOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostImportSigOf" ((PVar "key")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "params") (PVar "result"))) (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result")))) (EApp (EVar "hostImportAbiOf") (EVar "key"))))
(DTypeSig false "hostImportAbiOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_words"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_err_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exit"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_wall_time_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_monotonic_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sleep_ms"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fetch_text"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cbrt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exp"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log10"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_asin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_acos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sinh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cosh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tanh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_pow"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_hypot"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_entry_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_get_env"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_line"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_all"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_exactly"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_os_entropy"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rng_seed"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_executable_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_args_count"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_len"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_len"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_word"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_commit"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float_ok"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_canonicalize_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_append_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_private_entry"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fsync"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_is_symlink"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_temp_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_link"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_symlink"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_modified_time"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rename"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_list_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_field"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_enter"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_exit"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" (PWild) (EVar "None"))
(DTypeSig true "jsWireParam" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireParam" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireParam" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireResult" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireResult" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PLit (LString "String"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireTy" ((PLit (LString "Int"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "U64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "I64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "Float"))) (ELit (LString "f64")))
(DFunDef false "jsWireTy" (PWild) (ELit (LString "i32")))
(DTypeSig true "validateWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "validateWasmDemand" ((PVar "constructors") (PVar "inputs") (PVar "cp") (PVar "requirements") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "planWasmDemand") (EVar "constructors")) (EVar "inputs")) (EVar "cp")) (EVar "requirements"))) (DoLet false false (PVar "actualTypes") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "actual") "representationTypes")) (EVar "omEmpty"))) (DoLet false false (PVar "expectedKeys") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "expected") "imports"))) (DoLet false false (PVar "actualKeys") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "actual") "imports"))) (DoLet false false (PVar "expectedSet") (EApp (EApp (EVar "omFromNames") (EVar "expectedKeys")) (EVar "omEmpty"))) (DoLet false false (PVar "actualSet") (EApp (EApp (EVar "omFromNames") (EVar "actualKeys")) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "/=" (EApp (EVar "omKeys") (EFieldAccess (EVar "expected") "fnValues")) (EApp (EVar "omKeys") (EFieldAccess (EVar "actual") "fnValues"))) (EListLit (ELit (LString "wasm-function-value-demand-mismatch"))) (EListLit)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "useRef") (EFieldAccess (EVar "actual") "useRef")) (EBinOp "/=" (EFieldAccess (EVar "expected") "useClos") (EFieldAccess (EVar "actual") "useClos"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "stringOps") (EFieldAccess (EVar "actual") "stringOps"))) (EListLit (ELit (LString "wasm-mode-mismatch"))) (EListLit))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceDemand") (EFieldAccess (EVar "actual") "sourceDemand")) (EBinOp "/=" (EFieldAccess (EVar "expected") "representation") (EFieldAccess (EVar "actual") "representation"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "intHelpers") (EFieldAccess (EVar "actual") "intHelpers"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "siteRuntime") (EFieldAccess (EVar "actual") "siteRuntime"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "nonexhaustiveRuntime") (EFieldAccess (EVar "actual") "nonexhaustiveRuntime"))) (EListLit (ELit (LString "missing-wasm-helper-prerequisite: physical branches"))) (EListLit))) (EIf (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "censusHelpers") (EFieldAccess (EVar "actual") "censusHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "censusIntHelpers") (EFieldAccess (EVar "actual") "censusIntHelpers"))) (EListLit (ELit (LString "wasm-census-demand-mismatch"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "actualTypes")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-type-prerequisite: ")) (EVar "name")))))) (EFieldAccess (EVar "expected") "representationTypes"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "representationTypes") (EFieldAccess (EVar "actual") "representationTypes")) (EListLit) (EListLit (ELit (LString "wasm-representation-types-mismatch"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "h")) (EIf (EApp (EApp (EVar "contains") (EVar "h")) (EFieldAccess (EVar "actual") "helpers")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-helper-prerequisite: ")) (EVar "h")))))) (EFieldAccess (EVar "expected") "helpers"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "helpers") (EFieldAccess (EVar "actual") "helpers")) (EListLit) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EFieldAccess (EVar "actual") "helpers")))) (EFieldAccess (EVar "expected") "helpers")) (EListLit (ELit (LString "unexpected-wasm-helper"))) (EListLit)))) (EIf (EBinOp "/=" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "expected") "catalogFamilies")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "actual") "catalogFamilies"))) (EListLit (ELit (LString "wasm-catalog-disposition-mismatch"))) (EListLit))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "actualSet")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-host-key: ")) (EVar "key")))))) (EVar "expectedKeys"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "expectedSet")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "unexpected-wasm-host-key: ")) (EVar "key")))))) (EVar "actualKeys"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "imports") (EFieldAccess (EVar "actual") "imports")) (EListLit) (EListLit (ELit (LString "wasm-import-order"))))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "expected") "sourceHostKeys") (EFieldAccess (EVar "actual") "sourceHostKeys")) (EBinOp "==" (EFieldAccess (EVar "expected") "jsImports") (EFieldAccess (EVar "actual") "jsImports"))) (EListLit) (EListLit (ELit (LString "wasm-source-demand-mismatch"))))))))
(DTypeSig false "ctorToFloatIdxs" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorToFloatIdxs" ((PTuple (PVar "ctor") (PVar "typeNames"))) (ETuple (EVar "ctor") (EApp (EApp (EVar "floatFieldIndices") (EVar "typeNames")) (ELit (LInt 0)))))
(DTypeSig false "floatFieldIndices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "floatFieldIndices" ((PList) PWild) (EListLit))
(DFunDef false "floatFieldIndices" ((PCons (PLit (LString "Float")) (PVar "rest")) (PVar "i")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "floatFieldIndices" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "ctorFloatFieldIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorFloatFieldIndex" ((PVar "fields")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (EVar "ctorToFloatIdxs")) (EVar "fields")))) (EVar "omEmpty")))
(DTypeSig true "exprHasFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "exprHasFallthrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasFallthrough")) (EVar "args"))))
(DFunDef false "exprHasFallthrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "c")) (EApp (EVar "exprHasFallthrough") (EVar "t"))) (EApp (EVar "exprHasFallthrough") (EVar "f"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "e1")) (EApp (EVar "exprHasFallthrough") (EVar "e2"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "exprHasFallthrough") (EVar "body")))
(DFunDef false "exprHasFallthrough" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "exprHasFallthrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasFallthrough")) (EVar "stmts")))
(DFunDef false "exprHasFallthrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "scrut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))))
(DFunDef false "exprHasFallthrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasFallthrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmSymbol" true))))
(DUse false (UseGroup ("backend" "wasm_closures") ((mem "ClosureReach" true) (mem "ClosureUse" true) (mem "appliesArray" false) (mem "ascending" false) (mem "closureReach" false) (mem "closureTypes" false) (mem "everyClosureUse" false) (mem "isDirectArity" false) (mem "partialCodes" false) (mem "partialCounts" false) (mem "slotTypeName" false))))
(DUse false (UseGroup ("backend" "wasm_fn_values") ((mem "fnValueUses" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false) (mem "declaredRuntimeType" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Addr" true) (mem "BinderId" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CStmt" true) (mem "CArm" true) (mem "CHead" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CallSite" true) (mem "CallMode" true) (mem "FailSite" true) (mem "litRuntimeType" false) (mem "ifaceMethodArityKey" false) (mem "MethodResultFact" true) (mem "isRuntimeBoundHead" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementHostRows" false) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmUse" true) (mem "WasmFamily" true) (mem "Disposition" true) (mem "wasmUses" false) (mem "wasmHostKeys" false) (mem "wasmTupleArities" false) (mem "wasmFamily" false) (mem "isWasmExternFamily" false) (mem "fileBoundHostKeys" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false) (mem "DispGroup" false) (mem "bindName" false) (mem "clauseBodyOf" false) (mem "armBody" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "injectiveIdent" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omRestrict" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "filterList" false) (mem "listLen" false) (mem "contains" false) (mem "startsWith" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "anyList" false) (mem "lookupAssoc" false) (mem "joinWith" false) (mem "lenKey" false) (mem "fallthroughName" false))))
(DData Public "JsImport" () ((variant "JsImport" (ConNamed (field "medakaName" (TyCon "String")) (field "jsName" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "result" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "JsImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) (PRec "JsImport" ((rf "medakaName" (PVar "$der$b0")) (rf "jsName" (PVar "$der$b1")) (rf "params" (PVar "$der$b2")) (rf "result" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "JsImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "JsImport" ((rf "medakaName" (PVar "$der$a0")) (rf "jsName" (PVar "$der$a1")) (rf "params" (PVar "$der$a2")) (rf "result" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "JsImport {")) (ELit (LString " medakaName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", jsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", params = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", result = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "WasmDemand" () ((variant "WasmDemand" (ConNamed (field "uses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "refBox" (TyCon "Bool")) (field "divGuard" (TyCon "Bool")) (field "tupleArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "WasmDemand")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) (PRec "WasmDemand" ((rf "uses" (PVar "$der$b0")) (rf "refBox" (PVar "$der$b1")) (rf "divGuard" (PVar "$der$b2")) (rf "tupleArities" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "WasmDemand")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WasmDemand" ((rf "uses" (PVar "$der$a0")) (rf "refBox" (PVar "$der$a1")) (rf "divGuard" (PVar "$der$a2")) (rf "tupleArities" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WasmDemand {")) (ELit (LString " uses = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", refBox = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", divGuard = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", tupleArities = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Private "DemandAcc" () ((variant "DemandAcc" (ConNamed (field "seenUses" (TyApp (TyCon "List") (TyCon "WasmUse"))) (field "seenKeys" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "seenJs" (TyApp (TyCon "OrdMap") (TyCon "JsImport"))) (field "seenRefBox" (TyCon "Bool")) (field "seenDivGuard" (TyCon "Bool")) (field "seenArities" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "DemandScope" () ((variant "DemandScope" (ConNamed (field "locals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topFns" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "topVals" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "jsBinds" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")))))) ())
(DTypeSig false "wasmDemandOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyTuple (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "JsImport"))))))))
(DFunDef false "wasmDemandOf" ((PVar "externFacts") (PVar "jsBinds") (PVar "groups") (PVar "impls")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "DemandAcc" ((fa "seenUses" (EListLit)) (fa "seenKeys" (EVar "omEmpty")) (fa "seenJs" (EVar "omEmpty")) (fa "seenRefBox" (EVar "False")) (fa "seenDivGuard" (EVar "False")) (fa "seenArities" (EListLit))))) (DoLet false false (PVar "tops") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))))) (EVar "groups"))) (DoLet false false (PVar "sc") (ERecordCreate "DemandScope" ((fa "locals" (EVar "omEmpty")) (fa "topFns" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))) (EVar "tops")))) (EVar "omEmpty"))) (fa "topVals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "tops")))) (EVar "omEmpty"))) (fa "jsBinds" (EVar "jsBinds")) (fa "externFacts" (EVar "externFacts"))))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dImpl") (EVar "sc"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dBind") (EVar "sc"))) (EVar "start")) (EVar "groups"))) (EVar "impls"))) (DoExpr (ETuple (ERecordCreate "WasmDemand" ((fa "uses" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenUses"))) (fa "refBox" (EFieldAccess (EVar "acc") "seenRefBox")) (fa "divGuard" (EFieldAccess (EVar "acc") "seenDivGuard")) (fa "tupleArities" (EApp (EVar "reverseL") (EFieldAccess (EVar "acc") "seenArities"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenKeys")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "seenJs")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "seenJs")))))))
(DTypeSig false "noteUse" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "WasmUse") (TyCon "DemandAcc"))))
(DFunDef false "noteUse" ((PVar "acc") (PVar "u")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "acc") "seenUses")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenUses" (EBinOp "::" (EVar "u") (EFieldAccess (EVar "acc") "seenUses")))))))
(DTypeSig false "noteKey" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteKey" ((PVar "acc") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EVar "acc") "seenKeys")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenKeys" (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EFieldAccess (EVar "acc") "seenKeys")))))))
(DTypeSig false "noteArity" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Int") (TyCon "DemandAcc"))))
(DFunDef false "noteArity" ((PVar "acc") (PVar "n")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EFieldAccess (EVar "acc") "seenArities")) (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenArities" (EBinOp "::" (EVar "n") (EFieldAccess (EVar "acc") "seenArities")))))))
(DTypeSig false "noteRefBox" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteRefBox" ((PVar "acc")) (EIf (EFieldAccess (EVar "acc") "seenRefBox") (EVar "acc") (ERecordUpdate (EVar "acc") ((fa "seenRefBox" (EVar "True"))))))
(DTypeSig false "isHostBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHostBoundHead" ((PVar "name")) (EBinOp "&&" (EApp (EVar "isRuntimeBoundHead") (EVar "name")) (EBinOp "/=" (EVar "name") (ELit (LString "$withExecBound")))))
(DTypeSig false "noteName" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteName" ((PVar "acc") (PVar "name")) (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "acc") (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmRefCell")) () (EApp (EVar "noteRefBox") (EVar "acc"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteArity")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteUse")) (EVar "acc")) (EApp (EVar "wasmUses") (EVar "name")))) (EApp (EVar "wasmHostKeys") (EVar "name")))) (EApp (EVar "wasmTupleArities") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteExtern" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "noteExtern" ((PVar "sc") (PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "sc") "jsBinds")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "sc") "externFacts")) (EVar "name")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "noteName") (EVar "acc")) (EVar "key"))) (arm (PCon "None") () (EIf (EApp (EVar "isHostBoundHead") (EVar "name")) (EApp (EVar "noteFileBound") (EVar "acc")) (EVar "acc"))))) (arm (PCon "Some" (PTuple (PVar "js") (PTuple (PVar "params") (PVar "result")))) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "acc") "seenJs")) (EVar "acc") (EBlock (DoLet false false (PVar "imp") (ERecordCreate "JsImport" ((fa "medakaName" (EVar "name")) (fa "jsName" (EVar "js")) (fa "params" (EVar "params")) (fa "result" (EVar "result"))))) (DoExpr (EApp (EApp (EVar "noteJsResult") (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteJsParam")) (ERecordUpdate (EVar "acc") ((fa "seenJs" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "imp")) (EFieldAccess (EVar "acc") "seenJs")))))) (EVar "params"))) (EVar "result"))))))))
(DTypeSig false "noteJsParam" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsPathKeys")))
(DFunDef false "noteJsParam" ((PVar "acc") (PLit (LString "Array"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EBinOp "++" (EVar "jsPathKeys") (EVar "jsResultKeys"))))
(DFunDef false "noteJsParam" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsResult" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsResult" ((PVar "acc") (PLit (LString "String"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "jsResultKeys")))
(DFunDef false "noteJsResult" ((PVar "acc") (PVar "head")) (EApp (EApp (EVar "noteJsBoxed") (EVar "acc")) (EVar "head")))
(DTypeSig false "noteJsBoxed" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "Float"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteJsBoxed" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "jsPathKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsPathKeys" () (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push"))))
(DTypeSig false "jsResultKeys" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "jsResultKeys" () (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word"))))
(DTypeSig false "noteFileBound" (TyFun (TyCon "DemandAcc") (TyCon "DemandAcc")))
(DFunDef false "noteFileBound" ((PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteKey")) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr"))) (EVar "UseList"))) (EVar "fileBoundHostKeys")))
(DTypeSig false "noteTag" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "U64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "noteTag" ((PVar "acc") (PLit (LString "I64"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "noteTag" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "noteBinop" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc"))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "++"))) (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStrLeaf"))) (EVar "UseStr"))) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "::"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "/"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") (PLit (LString "%"))) (ERecordUpdate (EVar "acc") ((fa "seenDivGuard" (EVar "True")))))
(DFunDef false "noteBinop" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig true "isValBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValBind" (PWild) (EVar "False"))
(DTypeSig false "bindIn" (TyFun (TyCon "DemandScope") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "DemandScope"))))
(DFunDef false "bindIn" ((PVar "sc") (PVar "pats")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "CW.patBinders")) (EVar "pats")) (arm (PList) () (EVar "sc")) (arm (PVar "names") () (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EVar "names")) (EFieldAccess (EVar "sc") "locals"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isLocal" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "locals")))
(DTypeSig false "isCoreFn" (TyFun (TyCon "DemandScope") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isCoreFn" ((PVar "sc") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x"))) (EFieldAccess (EVar "sc") "topFns")))
(DTypeSig false "dVar" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "String") (TyCon "DemandAcc")))))
(DFunDef false "dVar" ((PVar "sc") (PVar "acc") (PVar "x")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topVals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "x"))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "x"))))
(DTypeSig false "dBind" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CBind") (TyCon "DemandAcc")))))
(DFunDef false "dBind" ((PVar "sc") (PVar "acc") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dClause") (EVar "sc"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "dClause" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CClause") (TyCon "DemandAcc")))))
(DFunDef false "dClause" ((PVar "sc") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "dImpl" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CImplEntry") (TyCon "DemandAcc")))))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DFunDef false "dImpl" ((PVar "sc") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "pats"))) (EVar "b")))
(DTypeSig false "dExpr" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "es")))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "es")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseArray"))) (EVar "lo"))) (EVar "hi")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EVar "acc")) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "ex")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dField") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "base"))) (EVar "fields")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dExpr") (EVar "sc"))) (EApp (EApp (EApp (EVar "dAppHead") (EVar "sc")) (EVar "acc")) (EVar "hd"))) (EVar "args")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "dVar") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LFloat" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseFloat")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseU64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseI64")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LString" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" (PWild (PVar "acc") (PCon "CLit" (PCon "LChar" PWild))) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseStr")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "dExpr") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EVar "pats"))) (EVar "acc")) (EVar "b")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "noteBinop") (EApp (EApp (EVar "noteTag") (EVar "acc")) (EVar "tag"))) (EVar "op"))) (EVar "l"))) (EVar "r")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "x")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "c"))) (EVar "t"))) (EVar "f")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "a"))) (EVar "b")))))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EVar "acc")) (EVar "stmts")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dArm") (EVar "sc"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (ERecordUpdate (EVar "sc") ((fa "locals" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds"))) (EFieldAccess (EVar "sc") "locals")))))) (DoExpr (EApp (EApp (EApp (EVar "dExpr") (EVar "inner")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "dBind") (EVar "inner"))) (EVar "acc")) (EVar "binds"))) (EVar "b")))))
(DFunDef false "dExpr" (PWild (PVar "acc") (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc"))
(DFunDef false "dExpr" ((PVar "sc") (PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dAppHead" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CExpr") (TyCon "DemandAcc")))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PCon "CVar" (PVar "f") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "sc")) (EVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "f")) (EFieldAccess (EVar "sc") "topFns"))) (EApp (EApp (EVar "isCoreFn") (EVar "sc")) (EVar "f")))) (EVar "acc") (EApp (EApp (EApp (EVar "noteExtern") (EVar "sc")) (EVar "acc")) (EVar "f"))))
(DFunDef false "dAppHead" ((PVar "sc") (PVar "acc") (PVar "h")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "h")))
(DTypeSig false "dField" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CField") (TyCon "DemandAcc")))))
(DFunDef false "dField" ((PVar "sc") (PVar "acc") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e")))
(DTypeSig false "dArm" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CArm") (TyCon "DemandAcc")))))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")) (EVar "body")))
(DFunDef false "dArm" ((PVar "sc") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "guards")))
(DTypeSig false "dGuards" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "DemandAcc")))))
(DFunDef false "dGuards" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")))
(DFunDef false "dGuards" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dGuards") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dGuarded" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyCon "DemandAcc"))))))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "g"))) (EVar "rest")) (EVar "body")))
(DFunDef false "dGuarded" ((PVar "sc") (PVar "acc") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "dGuarded") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "p")))) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p"))) (EVar "e"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "dStmts" (TyFun (TyCon "DemandScope") (TyFun (TyCon "DemandAcc") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "DemandAcc")))))
(DFunDef false "dStmts" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindIn") (EVar "sc")) (EListLit (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "dStmts") (EVar "inner")) (EApp (EApp (EApp (EVar "dExpr") (EIf (EVar "r") (EVar "inner") (EVar "sc"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "pat"))) (EVar "e"))) (EVar "rest")))))
(DFunDef false "dStmts" ((PVar "sc") (PVar "acc") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EVar "dStmts") (EVar "sc")) (EApp (EApp (EApp (EVar "dExpr") (EVar "sc")) (EVar "acc")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "dPat" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "Pat") (TyCon "DemandAcc"))))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "dPat") (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "h"))) (EVar "t")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList"))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EApp (EVar "listLen") (EVar "ps")))) (EVar "ps")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "dPat")) (EVar "acc")) (EVar "args")))
(DFunDef false "dPat" ((PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "dPat") (EVar "acc")) (EVar "p")))
(DFunDef false "dPat" ((PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "dTree" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTree") (TyCon "DemandAcc"))))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTGuard" PWild (PVar "fail"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EVar "fail")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "dTree") (EVar "acc")) (EMethodRef "sub")))
(DFunDef false "dTree" ((PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EApp (EMethodRef "fold") (EVar "dBranch")) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "dTree" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "dBranch" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CTBranch") (TyCon "DemandAcc"))))
(DFunDef false "dBranch" ((PVar "acc") (PCon "CTBranch" (PVar "h") (PVar "sub"))) (EApp (EApp (EVar "dTree") (EApp (EApp (EVar "dSwitchHead") (EVar "acc")) (EVar "h"))) (EMethodRef "sub")))
(DTypeSig false "dSwitchHead" (TyFun (TyCon "DemandAcc") (TyFun (TyCon "CHead") (TyCon "DemandAcc"))))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HCons")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HNil")) (EApp (EApp (EVar "noteUse") (EVar "acc")) (EVar "UseList")))
(DFunDef false "dSwitchHead" ((PVar "acc") (PCon "HTuple" (PVar "n"))) (EApp (EApp (EVar "noteArity") (EVar "acc")) (EVar "n")))
(DFunDef false "dSwitchHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "programUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "programUsesStr" ((PVar "facts") (PVar "groups")) (EApp (EApp (EVar "anyList") (EApp (EVar "bindUsesStr") (EVar "facts"))) (EVar "groups")))
(DTypeSig false "bindUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindUsesStr" ((PVar "facts") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "exprUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LChar" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" PWild)) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVar" (PVar "symbol") (PCon "AGlobal"))) (EBinOp "||" (EApp (EVar "isStrModeNameW") (EVar "symbol")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EVar "facts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "isStrModeNameW") (EVar "key"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "exprUsesStr" (PWild (PCon "CVar" (PVar "symbol") PWild)) (EApp (EVar "isStrModeNameW") (EVar "symbol")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "headUsesStr") (EVar "facts")) (EVar "hd")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "args"))))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "r"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "x")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "f"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "a")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "CW.stmtExpr") (EVar "s"))))) (EVar "stmts")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "ex")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" (PWild (POr (PCon "CLetGroup" PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "fieldUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CField") (TyCon "Bool"))))
(DFunDef false "fieldUsesStr" ((PVar "facts") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "armsUseStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsUseStr" ((PVar "facts") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EApp (EApp (EDictApp "flatMap") (EVar "CW.armChildren")) (EVar "arms"))))
(DTypeSig false "headUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "headUsesStr" ((PVar "facts") (PVar "h")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "h")))
(DTypeSig false "isStrModeNameW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStrModeNameW" ((PVar "name")) (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmStr")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "bindUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "clauseUsesClosures") (EVar "fnNames")) (EVar "ctorArs"))) (EVar "clauses"))))
(DTypeSig false "multiOrPatternClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "multiOrPatternClauses" ((PList)) (EVar "False"))
(DFunDef false "multiOrPatternClauses" ((PList (PCon "CClause" (PVar "pats") PWild))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats")))
(DFunDef false "multiOrPatternClauses" (PWild) (EVar "True"))
(DTypeSig true "isPlainParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPlainParam" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPlainParam" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isPlainParam" (PWild) (EVar "False"))
(DTypeSig false "clauseUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "clauseUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EApp (EApp (EVar "envExtendUnstamped") (EApp (EApp (EDictApp "flatMap") (EVar "CW.patBinders")) (EVar "pats"))) (EVar "envEmpty"))) (EVar "body")))
(DTypeSig false "exprUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "exprUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_locals") (PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PVar "locals") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "app"))) (clause ((PVar "locals") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "locals"))) (EApp (EApp (EVar "fnMemberIndexW") (EVar "fnNames")) (EVar "x")))) (clause ((PVar "_locals") (PCon "CLit" PWild)) (EVar "False")) (clause ((PVar "locals") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "e"))) (clause ((PVar "locals") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "r")))) (clause ((PVar "locals") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "x"))) (clause ((PVar "locals") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "f")))) (clause ((PVar "locals") (PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "a")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "b")))) (clause ((PVar "locals") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "stmts"))) (clause ((PVar "locals") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "locals") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "_locals") (POr (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "app0"))))
(DTypeSig false "armUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CArm") (TyCon "Bool"))))))
(DFunDef false "armUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "arm")) (ELetGroup ((lgb "uses" (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "env")) (EVar "e")))) (lgb "go" (clause ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EDictApp "any") (EApp (EVar "uses") (EVar "env"))) (EVar "body"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")) (EVar "body")))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "p"))) (EVar "env"))) (EVar "rest")) (EVar "body")))))) (EMatch (EVar "arm") (arm (PCon "CArm" PWild (PVar "guards") (PVar "body")) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EApp (EVar "Some") (EVar "body")))) (arm (PCon "CArmAlt" PWild (PVar "guards") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EVar "None"))))))
(DTypeSig false "blockUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "blockUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "locals") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "xs0"))))
(DTypeSig false "appUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "appUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoLet false false (PVar "argsClos") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "args"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "envHas") (EVar "f")) (EVar "locals")) (EVar "True") (EIf (EApp (EApp (EVar "fnMemberIndexW") (EVar "fnNames")) (EVar "f")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "argsClos")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "ctorArs"))) (EApp (EVar "isReservedCtor") (EVar "f"))) (EVar "argsClos") (EVar "True"))))) (arm PWild () (EVar "True"))))))
(DTypeSig false "programUsesAdt" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "programUsesAdt" ((PVar "groups") (PVar "ctorArs")) (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "ctorArs")) (ELit (LInt 0))) (EApp (EVar "anyBindHasDecision") (EVar "groups"))))
(DTypeSig false "anyBindHasDecision" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool")))
(DFunDef false "anyBindHasDecision" ((PList)) (EVar "False"))
(DFunDef false "anyBindHasDecision" ((PCons (PCon "CBind" PWild (PVar "clauses") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "anyClauseHasDecision") (EVar "clauses")) (EVar "True") (EApp (EVar "anyBindHasDecision") (EVar "rest"))))
(DTypeSig false "anyClauseHasDecision" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "anyClauseHasDecision" ((PList)) (EVar "False"))
(DFunDef false "anyClauseHasDecision" ((PCons (PCon "CClause" PWild (PVar "body")) (PVar "rest"))) (EIf (EApp (EVar "exprHasDecision") (EVar "body")) (EVar "True") (EApp (EVar "anyClauseHasDecision") (EVar "rest"))))
(DTypeSig false "exprHasDecision" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasDecision" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CMatch" PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "c")) (EApp (EVar "exprHasDecision") (EVar "t"))) (EApp (EVar "exprHasDecision") (EVar "f"))))
(DFunDef false "exprHasDecision" ((PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CStatic" (PVar "a"))) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasDecision")) (EVar "args"))))
(DFunDef false "exprHasDecision" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasDecision")) (EVar "stmts")))
(DFunDef false "exprHasDecision" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasDecision" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasDecision" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" (PWild) (EVar "False"))
(DTypeSig false "fnMemberIndexW" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "fnMemberIndexW" ((PVar "names") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))
(DTypeSig true "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "n")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "n")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "ctor")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DData Public "WasmTypeContext" () ((variant "WasmTypeContext" (ConNamed (field "rows" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "tops" (TyApp (TyCon "OrdMap") (TyCon "BinderRow"))) (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "externFacts" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "ctorArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))) ())
(DTypeSig true "wasmTypeContext" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "CProgram") (TyCon "WasmTypeContext"))))
(DFunDef false "wasmTypeContext" ((PVar "ctorFields") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild PWild PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "row")))) (EFieldAccess (EVar "facts") "factBinders")))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "WasmTypeContext" ((fa "rows" (EVar "rows")) (fa "tops" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "filterMap") (ELam ((PCon "CBind" (PVar "n") PWild PWild (PVar "bid"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EVar "n") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "rows"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b")))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "bindName") (EVar "b")) (ELit (LString "main"))) (EApp (EVar "isValBind") (EVar "b"))))) (EVar "groups")))) (EVar "omEmpty"))) (fa "externFacts" (EFieldAccess (EVar "facts") "factExterns")) (fa "ctorFloatFields" (EVar "ctorFields")) (fa "ctorArities" (EVar "ctorArs")))))))
(DTypeSig false "runtimeKeyD" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "runtimeKeyD" ((PVar "ctx") (PVar "symbol")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol"))))
(DTypeAlias true "Env" () (TyApp (TyCon "OrdMap") (TyCon "EnvRef")))
(DData Public "EnvRef" () ((variant "NotLocal" (ConPos)) (variant "LocalUnstamped" (ConPos)) (variant "LocalBinder" (ConPos (TyCon "String"))) (variant "LocalSynthetic" (ConPos (TyCon "Int"))) (variant "LocalFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "envEmpty" (TyCon "Env"))
(DFunDef false "envEmpty" () (EVar "omEmpty"))
(DTypeSig true "envBind" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "Env") (TyCon "Env")))))
(DFunDef false "envBind" ((PVar "x") (PVar "bid") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "LocalBinder") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid"))))) (EVar "env")))
(DTypeSig true "envBindFunction" (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyCon "Env")))))))
(DFunDef false "envBindFunction" ((PVar "x") (PVar "bid") (PVar "symbol") (PVar "arity") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "LocalFunction") (EApp (EVar "intToString") (EApp (EVar "binderOrdinal") (EVar "bid")))) (EVar "symbol")) (EVar "arity"))) (EVar "env")))
(DTypeSig true "envBindUnstamped" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindUnstamped" ((PVar "x") (PVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "LocalUnstamped")) (EVar "env")))
(DTypeSig true "envHas" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "Bool"))))
(DFunDef false "envHas" () (EVar "omHasKey"))
(DTypeSig true "envLookup" (TyFun (TyCon "String") (TyFun (TyCon "Env") (TyCon "EnvRef"))))
(DFunDef false "envLookup" ((PVar "x") (PVar "env")) (EApp (EApp (EVar "optionOr") (EVar "NotLocal")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env"))))
(DTypeSig true "paramEnvOver" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramEnvOver" ((PVar "pats") (PVar "base")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "paramBind") (EVar "p")) (EVar "acc")))) (EVar "base")) (EVar "pats")))
(DTypeSig true "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" ((PVar "pats")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "envEmpty")))
(DTypeSig true "paramBind" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "paramBind" ((PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env")))
(DFunDef false "paramBind" (PWild (PVar "env")) (EVar "env"))
(DTypeSig true "envRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envRestrict" () (EVar "omRestrict"))
(DTypeSig true "envExtendUnstamped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envExtendUnstamped" ((PVar "names") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "acc")) (EVar "acc") (EApp (EApp (EVar "envBindUnstamped") (EVar "x")) (EVar "acc"))))) (EVar "env")) (EVar "names")))
(DTypeSig true "envBindPat" (TyFun (TyCon "Pat") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindPat" ((PVar "pat") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EVar "envBind") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "snd") (EVar "b"))) (EVar "acc")))) (EVar "env")) (EApp (EVar "CW.patBinderIds") (EVar "pat"))))
(DTypeSig false "stampRowOf" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow")))))
(DFunDef false "stampRowOf" ((PVar "prog") (PVar "ord")) (EApp (EApp (EVar "omLookup") (EVar "ord")) (EFieldAccess (EVar "prog") "rows")))
(DTypeSig true "varRow" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BinderRow"))))))
(DFunDef false "varRow" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "envLookup") (EVar "x")) (EVar "env")) (arm (POr (PCon "LocalBinder" (PVar "ord")) (PCon "LocalFunction" (PVar "ord") PWild PWild)) () (EApp (EApp (EVar "stampRowOf") (EVar "prog")) (EVar "ord"))) (arm (PCon "LocalUnstamped") () (EVar "None")) (arm (PCon "LocalSynthetic" PWild) () (EVar "None")) (arm (PCon "NotLocal") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "prog") "tops")))))
(DTypeSig true "varStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brType")) (arm (PCon "None") () (EVar "RTValue"))))
(DTypeSig true "returnStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog") (PVar "env") (PVar "fn")) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "fn")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EFieldAccess (EVar "row") "brReturns"))) (arm (PCon "None") () (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "envHas") (EVar "fn")) (EVar "env")) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "fnNames"))) (EApp (EApp (EVar "omHasKey") (EVar "fn")) (EFieldAccess (EVar "prog") "valNames"))) (EVar "RTValue") (EApp (EVar "externResultStamp") (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "fn")))))))
(DTypeSig false "externResultStamp" (TyFun (TyCon "String") (TyCon "RuntimeType")))
(DFunDef false "externResultStamp" ((PVar "fn")) (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToString")) (ELit (LString "charToStr")) (ELit (LString "stringConcat")) (ELit (LString "stringSlice")) (ELit (LString "stringSliceBytes")) (ELit (LString "stringToUpper")) (ELit (LString "stringToLower")) (ELit (LString "floatToString")) (ELit (LString "stringFromChars")) (ELit (LString "stringFromUtf8Bytes")))) (EVar "RTString") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomBool")) (ELit (LString "charIsAlpha")) (ELit (LString "charIsSpace")) (ELit (LString "charIsUpper")) (ELit (LString "charIsLower")) (ELit (LString "charIsPunct")))) (EVar "RTBool") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "randomChar")) (ELit (LString "charToUpper")) (ELit (LString "charToLower")))) (EVar "RTChar") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "intToFloat")) (ELit (LString "randomFloat")))) (EVar "RTFloat") (EIf (EApp (EApp (EVar "contains") (EVar "fn")) (EListLit (ELit (LString "putStr")) (ELit (LString "putStrLn")) (ELit (LString "ePutStr")) (ELit (LString "ePutStrLn")) (ELit (LString "flushStdout")))) (EVar "RTUnit") (EVar "RTValue")))))))
(DTypeSig true "cexprStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "litRuntimeType") (EVar "l")))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "True")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" (PWild PWild (PCon "CVar" (PLit (LString "False")) PWild)) (EVar "RTBool"))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "pi"))) (EBinOp "==" (EApp (EApp (EVar "runtimeKeyD") (EVar "prog")) (EVar "x")) (ELit (LString "e")))) (EVar "RTFloat") (EApp (EApp (EApp (EVar "varStamp") (EVar "prog")) (EVar "env")) (EVar "x"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") PWild)) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EVar "RTBool") (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EVar "RTCon") (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EVar "arithStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "l")) (EVar "r")) (EApp (EApp (EVar "appendStamp") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r")))))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EApp (EApp (EApp (EApp (EVar "negationStamp") (EVar "prog")) (EVar "env")) (EVar "tag")) (EVar "x")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CIf" PWild (PVar "t") (PVar "f"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "t"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "f"))))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLet" PWild (PVar "pat") PWild (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (EVar "b")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CDecision" PWild (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PCon "CMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "armsStamp") (EVar "prog")) (EVar "env")) (EVar "arms")))
(DFunDef false "cexprStamp" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EVar "mode") (arm (PCon "CallPartial" PWild) () (EVar "RTValue")) (arm (PCon "CallOver" PWild) () (EVar "RTValue")) (arm PWild () (EMatch (EApp (EVar "appHead") (EVar "app")) (arm (PCon "CVar" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm (PCon "CDict" (PVar "fn") PWild) () (EApp (EApp (EApp (EVar "returnStamp") (EVar "prog")) (EVar "env")) (EVar "fn"))) (arm PWild () (EVar "RTValue"))))))
(DFunDef false "cexprStamp" ((PVar "prog") PWild (PCon "CFieldAccess" PWild PWild (PVar "recName") (PVar "ord"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ord")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "recName")) (EFieldAccess (EVar "prog") "ctorFloatFields"))))) (EVar "RTFloat") (EVar "RTValue")))
(DFunDef false "cexprStamp" (PWild PWild (POr (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "RTValue"))
(DTypeSig false "appendStamp" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "appendStamp" ((PCon "RTValue") (PCon "RTValue")) (EVar "RTString"))
(DFunDef false "appendStamp" ((PVar "a") (PCon "RTValue")) (EVar "a"))
(DFunDef false "appendStamp" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "negationStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "RuntimeType"))))))
(DFunDef false "negationStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "x")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EVar "RTInt") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "x")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arithStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))))
(DFunDef false "arithStamp" ((PVar "prog") (PVar "env") (PVar "tag") (PVar "l") (PVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EVar "RTFloat") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U64"))) (EVar "RTU64") (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I64"))) (EVar "RTI64") (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EVar "RTInt") (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "l"))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "r"))))))))
(DTypeSig false "stampOrElse" (TyFun (TyCon "RuntimeType") (TyFun (TyCon "RuntimeType") (TyCon "RuntimeType"))))
(DFunDef false "stampOrElse" ((PCon "RTValue") (PVar "b")) (EVar "b"))
(DFunDef false "stampOrElse" ((PVar "a") PWild) (EVar "a"))
(DTypeSig true "envBindGroup" (TyFun (TyCon "CBind") (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroup" ((PCon "CBind" (PVar "name") PWild PWild (PVar "bid")) (PVar "env")) (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env")))
(DTypeSig true "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" ((PVar "binds") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "g")) (EApp (EApp (EVar "envBindGroup") (EVar "g")) (EVar "acc")))) (EVar "env")) (EVar "binds")))
(DTypeSig false "blockStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "RuntimeType")))))
(DFunDef false "blockStamp" (PWild PWild (PList)) (EVar "RTValue"))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PList (PCon "CSExpr" (PVar "e")))) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons (PCon "CSLet" PWild (PVar "pat") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "rest")))
(DFunDef false "blockStamp" ((PVar "prog") (PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "blockStamp") (EVar "prog")) (EVar "env")) (EVar "rest")))
(DTypeSig false "armsStamp" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "RuntimeType")))))
(DFunDef false "armsStamp" ((PVar "prog") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "RTValue")) (clause ((PCons (PCon "CArm" (PVar "pat") PWild (PVar "body")) (PVar "rest"))) (EApp (EApp (EVar "stampOrElse") (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "CArmAlt" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "isPolyNumBinop" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "isPolyNumBinop" ((PVar "prog") (PVar "env") (PVar "l") (PVar "r")) (EBinOp "||" (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "l")) (EApp (EApp (EApp (EVar "isPolyNumOperand") (EVar "prog")) (EVar "env")) (EVar "r"))))
(DTypeSig false "isPolyNumOperand" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "isPolyNumOperand" ((PVar "prog") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EApp (EVar "varRow") (EVar "prog")) (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "row")) () (EBinOp "==" (EFieldAccess (EVar "row") "brType") (EVar "RTValue"))) (arm (PCon "None") () (EVar "False"))))
(DFunDef false "isPolyNumOperand" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "isArithOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isArithOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/")) (ELit (LString "%")))))
(DTypeSig true "isCmpOp" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCmpOp" ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "==")) (ELit (LString "/=")) (ELit (LString "<")) (ELit (LString ">")) (ELit (LString "<=")) (ELit (LString ">=")))))
(DTypeSig true "appHead" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "appHead" ((PCon "CApp" (PVar "f") PWild PWild)) (EApp (EVar "appHead") (EVar "f")))
(DFunDef false "appHead" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "appHead") (EVar "e")))
(DFunDef false "appHead" ((PVar "e")) (EVar "e"))
(DData Public "WasmDemandInputs" () ((variant "WasmDemandInputs" (ConNamed (field "ctorFloatFields" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "trmcVerdicts" (TyCon "TrmcVerdicts")) (field "dispatchGroups" (TyApp (TyCon "List") (TyCon "DispGroup")))))) ())
(DData Public "PlannedImport" () ((variant "PlannedImport" (ConNamed (field "namespace" (TyCon "String")) (field "field" (TyCon "String")) (field "watSymbol" (TyCon "String")) (field "signature" (TyCon "String")) (field "parameterCount" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "PlannedImport")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) (PRec "PlannedImport" ((rf "namespace" (PVar "$der$b0")) (rf "field" (PVar "$der$b1")) (rf "watSymbol" (PVar "$der$b2")) (rf "signature" (PVar "$der$b3")) (rf "parameterCount" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "PlannedImport")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "PlannedImport" ((rf "namespace" (PVar "$der$a0")) (rf "field" (PVar "$der$a1")) (rf "watSymbol" (PVar "$der$a2")) (rf "signature" (PVar "$der$a3")) (rf "parameterCount" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "PlannedImport {")) (ELit (LString " namespace = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", field = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", watSymbol = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parameterCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "WasmDemandPlan" () ((variant "WasmDemandPlan" (ConNamed (field "sourceDemand" (TyCon "WasmDemand")) (field "sourceHostKeys" (TyApp (TyCon "List") (TyCon "String"))) (field "jsImports" (TyApp (TyCon "List") (TyCon "JsImport"))) (field "useRef" (TyCon "Bool")) (field "useClos" (TyCon "Bool")) (field "stringOps" (TyCon "Bool")) (field "representation" (TyCon "WasmDemand")) (field "representationTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "helpers" (TyApp (TyCon "List") (TyCon "String"))) (field "intHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "censusIntHelpers" (TyApp (TyCon "List") (TyCon "String"))) (field "siteRuntime" (TyCon "Bool")) (field "nonexhaustiveRuntime" (TyCon "Bool")) (field "imports" (TyApp (TyCon "List") (TyCon "PlannedImport"))) (field "catalogFamilies" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "methodSlotTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "closureUse" (TyCon "ClosureUse"))))) ())
(DData Private "HelperAcc" () ((variant "HelperAcc" (ConNamed (field "helpers" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ints" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "site" (TyCon "Bool")) (field "nonexh" (TyCon "Bool")) (field "patternTuples" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "patternList" (TyCon "Bool")) (field "refRead" (TyCon "Bool"))))) ())
(DTypeSig false "emptyHelpers" (TyCon "HelperAcc"))
(DFunDef false "emptyHelpers" () (ERecordCreate "HelperAcc" ((fa "helpers" (EVar "omEmpty")) (fa "ints" (EVar "omEmpty")) (fa "site" (EVar "False")) (fa "nonexh" (EVar "False")) (fa "patternTuples" (EVar "omEmpty")) (fa "patternList" (EVar "False")) (fa "refRead" (EVar "False")))))
(DTypeSig false "need" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "need" ((PVar "acc") (PVar "name")) (ERecordUpdate (EVar "acc") ((fa "helpers" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "helpers"))))))
(DTypeSig false "needMany" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperAcc"))))
(DFunDef false "needMany" () (EApp (EMethodRef "fold") (EVar "need")))
(DTypeSig false "needTrap" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needTrap" ((PVar "acc")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "stderrByteImportLines")))))
(DTypeSig false "needSite" (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc")))
(DFunDef false "needSite" ((PVar "acc")) (ERecordUpdate (EApp (EApp (EVar "needMany") (EApp (EVar "needTrap") (EVar "acc"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "trapIntRuntimeLines")))) ((fa "site" (EVar "True")))))
(DTypeSig false "needInt" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "String") (TyCon "HelperAcc"))))
(DFunDef false "needInt" ((PVar "acc") (PVar "name")) (ERecordUpdate (EApp (EVar "needSite") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intRuntimeLines")))) ((fa "ints" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EFieldAccess (EVar "acc") "ints"))))))
(DTypeSig true "wasmFamilyTag" (TyFun (TyCon "WasmFamily") (TyCon "String")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmStr")) (ELit (LString "str")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmLeaf")) (ELit (LString "leaf")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmArray")) (ELit (LString "array")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmByteBlock")) (ELit (LString "bytes")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmRefCell")) (ELit (LString "ref")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmConstant")) (ELit (LString "constant")))
(DFunDef false "wasmFamilyTag" ((PCon "WasmFallthrough")) (ELit (LString "fallthrough")))
(DTypeSig false "catalogFamilies" (TyFun (TyCon "ExternRequirements") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily")))))
(DFunDef false "catalogFamilies" ((PVar "req")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "family")) (ETuple (EVar "key") (EVar "family")))) (EApp (EVar "wasmFamily") (EVar "key")))) (arm PWild () (EVar "None"))))) (EFieldAccess (EVar "req") "rows")))
(DTypeSig false "selectedFallthroughSymbols" (TyFun (TyCon "ExternRequirements") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "WasmFamily"))) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "selectedFallthroughSymbols" ((PVar "requirements") (PVar "families")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "omFromPairs") (EVar "families")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "selected") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (PVar "key")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EMethodRef "index")) (arm (PCon "Some" (PCon "WasmFallthrough")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EFieldAccess (EVar "row") "declaration") "symbol")) (ELit LUnit)) (EVar "selected"))) (arm PWild () (EVar "selected")))) (arm (PCon "ForeignRequirement" PWild PWild) () (EVar "selected"))))) (EVar "omEmpty")) (EFieldAccess (EVar "requirements") "rows")))))
(DTypeSig true "planWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyCon "WasmDemandPlan"))))))
(DFunDef false "planWasmDemand" ((PVar "constructors") (PVar "inputs") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") PWild (PVar "impls") PWild (PVar "facts"))) (PVar "req")) (EBlock (DoLet false false (PTuple (PVar "source") (PVar "hostKeys") PWild) (EApp (EApp (EApp (EApp (EVar "wasmDemandOf") (EApp (EVar "requirementFacts") (EVar "req"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "requirementHostRows") (EVar "req")))) (EVar "omEmpty"))) (EVar "groups")) (EVar "impls"))) (DoLet false false (PVar "js") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "symbol") (PTuple (PVar "host") (PTuple (PVar "params") (PVar "result"))))) (ERecordCreate "JsImport" ((fa "medakaName" (EVar "symbol")) (fa "jsName" (EVar "host")) (fa "params" (EVar "params")) (fa "result" (EVar "result")))))) (EApp (EVar "requirementHostRows") (EVar "req")))) (DoLet false false (PVar "str") (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "programUsesStr") (EFieldAccess (EVar "facts") "factExterns")) (EVar "groups")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStr"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")))) (DoLet false false (PVar "ctx") (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EVar "inputs") "ctorFloatFields")) (EVar "cp"))) (DoLet false false (PVar "clos") (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "bindUsesClosures") (EFieldAccess (EVar "ctx") "fnNames")) (EVar "ctorArs"))) (EVar "groups"))) (DoLet false false (PVar "refMode") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "clos") (EApp (EApp (EVar "programUsesAdt") (EVar "groups")) (EVar "ctorArs"))) (EApp (EVar "isNonEmptyL") (EVar "impls"))) (EVar "str")) (EFieldAccess (EVar "source") "refBox")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "source") "tupleArities"))) (EApp (EApp (EDictApp "any") (EApp (EVar "hasUse") (EVar "source"))) (EListLit (EVar "UseList") (EVar "UseArray") (EVar "UseRng") (EVar "UseHash") (EVar "UseFloat") (EVar "UseU64") (EVar "UseI64") (EVar "UseStrSearch") (EVar "UseCharClass") (EVar "UseReadJob")))) (EApp (EVar "isNonEmptyL") (EVar "hostKeys"))) (EApp (EVar "isNonEmptyL") (EVar "js"))) (EApp (EApp (EDictApp "any") (EVar "bindCallsMethod")) (EVar "groups")))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "need") (EVar "emptyHelpers")) (ELit (LString "ioRuntimeLines")))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sourceRoots") (EVar "source")) (EVar "str")) (EVar "clos")) (EVar "hostKeys")) (EVar "js")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "walk") (ERecordCreate "HelperWalk" ((fa "types" (EVar "ctx")) (fa "refMode" (EVar "refMode")) (fa "strings" (EVar "str"))))) (DoLet false false (PVar "roots") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "envEmpty"))) (EVar "roots")) (EVar "groups"))) (DoLet false false (PVar "roots") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hImpl") (EVar "walk"))) (EVar "roots")) (EVar "impls"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EVar "implFailureRoots") (EVar "roots")) (EVar "impls")) (EVar "roots"))) (DoLet false false (PVar "roots") (EIf (EVar "refMode") (EApp (EApp (EApp (EApp (EVar "printRoots") (EVar "ctx")) (EFieldAccess (EVar "facts") "factEntryOutcome")) (EVar "groups")) (EVar "roots")) (EVar "roots"))) (DoLet false false (PVar "families") (EApp (EVar "catalogFamilies") (EVar "req"))) (DoLet false false (PVar "selected") (EApp (EApp (EVar "selectedFallthroughSymbols") (EVar "req")) (EVar "families"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "fnValueUses") (EVar "selected")) (EVar "cp"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "closeHelpers") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (EVar "roots"))) (DoLet false false (PVar "census") (EIf (EVar "refMode") (EVar "closed") (EApp (EApp (EVar "closeHelpers") (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseI64"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hImpl") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True")))))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hBind") (ERecordUpdate (EVar "walk") ((fa "refMode" (EVar "True"))))) (EVar "envEmpty"))) (EVar "closed")) (EVar "groups"))) (EVar "impls"))))) (DoLet false false (PVar "renderClos") (EBinOp "||" (EVar "clos") (EApp (EApp (EVar "omHasKey") (ELit (LString "closApplyLines"))) (EFieldAccess (EVar "closed") "helpers")))) (DoLet false false (PVar "representation") (EApp (EApp (EApp (EVar "representationOf") (EVar "source")) (EVar "str")) (EVar "closed"))) (DoLet false false (PVar "imports") (EApp (EApp (EApp (EVar "physicalImports") (EVar "closed")) (EVar "hostKeys")) (EVar "js"))) (DoExpr (ERecordCreate "WasmDemandPlan" ((fa "sourceDemand" (EVar "source")) (fa "sourceHostKeys" (EVar "hostKeys")) (fa "jsImports" (EVar "js")) (fa "useRef" (EVar "refMode")) (fa "useClos" (EVar "renderClos")) (fa "stringOps" (EVar "str")) (fa "representation" (EVar "representation")) (fa "representationTypes" (EApp (EApp (EApp (EApp (EApp (EVar "physicalTypes") (EVar "constructors")) (EVar "cp")) (EVar "refMode")) (EVar "renderClos")) (EVar "representation"))) (fa "helpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "helpers"))) (fa "intHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "closed") "ints"))) (fa "censusHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "helpers"))) (fa "censusIntHelpers" (EApp (EVar "omKeys") (EFieldAccess (EVar "census") "ints"))) (fa "siteRuntime" (EFieldAccess (EVar "closed") "site")) (fa "nonexhaustiveRuntime" (EFieldAccess (EVar "closed") "nonexh")) (fa "imports" (EVar "imports")) (fa "catalogFamilies" (EVar "families")) (fa "fnValues" (EVar "values")) (fa "methodSlotTypes" (EApp (EApp (EMethodRef "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (fa "closureUse" (EVar "everyClosureUse")))))))
(DTypeSig false "hasUse" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "WasmUse") (TyCon "Bool"))))
(DFunDef false "hasUse" ((PVar "demand") (PVar "u")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "u")))) (EFieldAccess (EVar "demand") "uses")))
(DTypeSig false "sourceRoots" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))))
(DFunDef false "sourceRoots" ((PVar "source") (PVar "str") (PVar "clos") (PVar "keys") (PVar "js") (PVar "acc")) (EBlock (DoLet false false (PVar "acc") (EIf (EVar "clos") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EVar "str") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioStrRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PTuple (PVar "u") (PVar "block"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "u")) (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc")) (EListLit (ETuple (EVar "UseStrLeaf") (ELit (LString "strLeafRuntimeLines"))) (ETuple (EVar "UseRng") (ELit (LString "rngRuntimeLines"))) (ETuple (EVar "UseHash") (ELit (LString "hashRuntimeLines"))) (ETuple (EVar "UseFloatHash") (ELit (LString "hashFloatRuntimeLines"))) (ETuple (EVar "UseFloatRng") (ELit (LString "randomFloatRuntimeLines"))) (ETuple (EVar "UseFloat") (ELit (LString "floatRuntimeLines"))) (ETuple (EVar "UseU64") (ELit (LString "u64RuntimeLines"))) (ETuple (EVar "UseI64") (ELit (LString "i64RuntimeLines"))) (ETuple (EVar "UseStrSearch") (ELit (LString "strSearchRuntimeLines"))) (ETuple (EVar "UseStrToInt") (ELit (LString "strToIntRuntimeLines"))) (ETuple (EVar "UseStrReverse") (ELit (LString "strReverseRuntimeLines"))) (ETuple (EVar "UseStrJoin") (ELit (LString "strJoinRuntimeLines"))) (ETuple (EVar "UseStrCodec") (ELit (LString "strCodecRuntimeLines"))) (ETuple (EVar "UseByteBlock") (ELit (LString "byteBlockRuntimeLines"))) (ETuple (EVar "UseCharFromCode") (ELit (LString "charFromCodeRuntimeLines"))) (ETuple (EVar "UseCharClass") (ELit (LString "charClassRuntimeLines"))) (ETuple (EVar "UseEPut") (ELit (LString "stderrRuntimeLines"))) (ETuple (EVar "UseStdinBytes") (ELit (LString "ioReadAllBytesLines"))) (ETuple (EVar "UseReadJob") (ELit (LString "readJobRuntimeLines")))))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseStrLeaf")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseList"))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseHash")) (EVar "str")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "hashStringRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFloat")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "floatRemRuntimeLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PTuple (PVar "key") (PVar "block"))) (EIf (EApp (EApp (EVar "contains") (EVar "key")) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "a")) (EVar "block")) (EVar "a")))) (EVar "acc")) (EVar "hostHelperRoots"))) (DoLet false false (PVar "acc") (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "mdk_file_exists"))) (EVar "keys")) (EApp (EApp (EVar "contains") (ELit (LString "mdk_path_entry_exists"))) (EVar "keys"))) (EApp (EApp (EVar "contains") (ELit (LString "mdk_os_entropy"))) (EVar "keys"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioRefusedPanicLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_os_entropy"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "osEntropyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "mdk_read_file"))) (EVar "keys")) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFileBytes"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "readFileBytesLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_file_commit"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "writeFileBytesLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "mdk_read_file"))) (EVar "keys")) (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_file_commit"))) (EVar "keys"))) (EApp (EApp (EVar "hasUse") (EVar "source")) (EVar "UseFileBytes"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "copyFileLines"))) (EVar "acc"))) (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "imp")) (EFieldAccess (EVar "imp") "params"))) (EVar "js"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "h")) (EBinOp "||" (EBinOp "==" (EVar "h") (ELit (LString "String"))) (EBinOp "==" (EVar "h") (ELit (LString "Array")))))) (EVar "heads")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "ioPushPathMoreLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EVar "heads")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "jsffiArrayLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "imp")) (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "String"))))) (EVar "js")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "jsffiResultStrLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "imp")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Int"))) (EBinOp "==" (EFieldAccess (EVar "imp") "result") (ELit (LString "Char")))) (EApp (EApp (EVar "contains") (ELit (LString "Array"))) (EFieldAccess (EVar "imp") "params"))))) (EVar "js")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "stderrByteImportLines"))) (EVar "acc")))))
(DTypeSig false "hostHelperRoots" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "hostHelperRoots" () (EListLit (ETuple (ELit (LString "mdk_path_push")) (ELit (LString "ioPushPathLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioPushPathMoreLines"))) (ETuple (ELit (LString "mdk_grant_push")) (ELit (LString "ioPushGrantLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioPushGrantMoreLines"))) (ETuple (ELit (LString "mdk_result_len")) (ELit (LString "ioResultLines"))) (ETuple (ELit (LString "mdk_read_file")) (ELit (LString "ioReadFileLines"))) (ETuple (ELit (LString "mdk_fetch_text")) (ELit (LString "ioFetchTextLines"))) (ETuple (ELit (LString "mdk_file_exists")) (ELit (LString "ioFileExistsLines"))) (ETuple (ELit (LString "mdk_path_entry_exists")) (ELit (LString "ioPathEntryExistsLines"))) (ETuple (ELit (LString "mdk_canonicalize_path")) (ELit (LString "ioCanonicalizeLines"))) (ETuple (ELit (LString "mdk_write_file")) (ELit (LString "ioWriteFileLines"))) (ETuple (ELit (LString "mdk_append_file")) (ELit (LString "ioAppendFileLines"))) (ETuple (ELit (LString "mdk_rename")) (ELit (LString "ioRenameLines"))) (ETuple (ELit (LString "mdk_list_dir")) (ELit (LString "ioListDirLines"))) (ETuple (ELit (LString "mdk_stat_file")) (ELit (LString "ioStatFileLines"))) (ETuple (ELit (LString "mdk_make_dir")) (ELit (LString "ioMakeDirLines"))) (ETuple (ELit (LString "mdk_create_private_entry")) (ELit (LString "ioCreatePrivateEntryLines"))) (ETuple (ELit (LString "mdk_remove_file")) (ELit (LString "ioRemoveFileLines"))) (ETuple (ELit (LString "mdk_remove_dir")) (ELit (LString "ioRemoveDirLines"))) (ETuple (ELit (LString "mdk_fsync")) (ELit (LString "ioFsyncLines"))) (ETuple (ELit (LString "mdk_file_mode")) (ELit (LString "ioFileModeLines"))) (ETuple (ELit (LString "mdk_write_file_mode")) (ELit (LString "ioWriteFileModeLines"))) (ETuple (ELit (LString "mdk_is_symlink")) (ELit (LString "ioIsSymlinkLines"))) (ETuple (ELit (LString "mdk_set_file_mode")) (ELit (LString "ioSetFileModeLines"))) (ETuple (ELit (LString "mdk_make_temp_dir")) (ELit (LString "ioMakeTempDirLines"))) (ETuple (ELit (LString "mdk_read_link")) (ELit (LString "ioReadLinkLines"))) (ETuple (ELit (LString "mdk_create_symlink")) (ELit (LString "ioCreateSymlinkLines"))) (ETuple (ELit (LString "mdk_set_modified_time")) (ELit (LString "ioSetModifiedTimeLines"))) (ETuple (ELit (LString "mdk_get_env")) (ELit (LString "ioGetEnvLines"))) (ETuple (ELit (LString "mdk_read_line")) (ELit (LString "ioReadLineLines"))) (ETuple (ELit (LString "mdk_read_all")) (ELit (LString "ioReadAllLines"))) (ETuple (ELit (LString "mdk_read_exactly")) (ELit (LString "ioReadExactlyLines"))) (ETuple (ELit (LString "mdk_executable_path")) (ELit (LString "ioExecutablePathLines"))) (ETuple (ELit (LString "mdk_args_count")) (ELit (LString "ioArgsLines"))) (ETuple (ELit (LString "mdk_str_to_float")) (ELit (LString "floatStrLines"))) (ETuple (ELit (LString "mdk_float_fixed")) (ELit (LString "floatFixedLines"))) (ETuple (ELit (LString "mdk_float_sig")) (ELit (LString "floatSigLines")))))
(DTypeSig true "hasWasmHelper" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasWasmHelper" ((PVar "plan") (PVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "plan") "helpers")))
(DTypeSig true "censusWasmDemand" (TyFun (TyCon "WasmDemandPlan") (TyCon "WasmDemandPlan")))
(DFunDef false "censusWasmDemand" ((PVar "plan")) (ERecordUpdate (EVar "plan") ((fa "helpers" (EFieldAccess (EVar "plan") "censusHelpers")) (fa "intHelpers" (EFieldAccess (EVar "plan") "censusIntHelpers")))))
(DTypeSig true "selectWasmBin" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "Bool") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyCon "String")))))))))
(DFunDef false "selectWasmBin" ((PVar "ctx") (PVar "str") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EIf (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))) (ELit (LString "int-fixed")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "U64")))) (ELit (LString "u64")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "I64")))) (ELit (LString "i64")) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "==" (EVar "tag") (ELit (LString "Int")))) (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EVar "isWordTag") (EVar "tag")))) (ELit (LString "int")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EBinOp "==" (EVar "tag") (ELit (LString "String")))) (ELit (LString "string")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EVar "isCmpOp") (EVar "op"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Float"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "RTFloat"))) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "env")) (EVar "r")) (EVar "RTFloat")))) (ELit (LString "float")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EVar "str")) (ELit (LString "compare")) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r"))) (ELit (LString "compare-number")) (EIf (EBinOp "&&" (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "isPolyNumBinop") (EVar "ctx")) (EVar "env")) (EVar "l")) (EVar "r"))) (EBinOp "++" (ELit (LString "value-")) (EVar "op")) (ELit (LString "int"))))))))))))
(DTypeSig false "isWordTag" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordTag" ((PVar "tag")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "Char"))) (EBinOp "==" (EVar "tag") (ELit (LString "Bool")))) (EApp (EVar "isTaggedFixedHead") (EVar "tag"))))
(DData Private "HelperWalk" () ((variant "HelperWalk" (ConNamed (field "types" (TyCon "WasmTypeContext")) (field "refMode" (TyCon "Bool")) (field "strings" (TyCon "Bool"))))) ())
(DTypeSig false "hBind" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CBind") (TyCon "HelperAcc"))))))
(DFunDef false "hBind" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "loc") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "/=" (EVar "name") (ELit (LString "main")))) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "env"))) (EVar "acc")) (EVar "clauses")))))
(DTypeSig false "hClause" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CClause") (TyCon "HelperAcc"))))))
(DFunDef false "hClause" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EVar "acc")) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "body")))
(DTypeSig false "hImpl" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CImplEntry") (TyCon "HelperAcc")))))
(DFunDef false "hImpl" ((PVar "walk") (PVar "acc") (PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "hClause") (EVar "walk")) (EVar "envEmpty")) (EVar "acc")) (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b"))))))
(DTypeSig false "implFailureRoots" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "HelperAcc"))))
(DFunDef false "implFailureRoots" ((PVar "acc") (PVar "entries")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PCon "CImplEntry" (PVar "method") PWild PWild (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "clause")) (EMatch (EVar "body") (arm (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))) (arm (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild (PVar "pats") (PVar "b")) () (ETuple (EVar "key") (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "b")))))) (DoLet false false (PVar "groupKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "groupKey")) (EBinOp "::" (EVar "clause") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "groupKey")) (EMethodRef "index"))))) (EMethodRef "index")))))) (EVar "omEmpty")) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "key")) (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "groups")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses"))) (EApp (EVar "needTrap") (EVar "a")) (EVar "a")))))) (EVar "acc")) (EApp (EVar "omKeys") (EVar "groups"))))))
(DTypeSig false "lamParamTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "HelperAcc"))))
(DFunDef false "lamParamTrap" ((PVar "acc") (PVar "pats")) (EIf (EApp (EApp (EDictApp "any") (EVar "isTestedParam")) (EVar "pats")) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "isTestedParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isTestedParam" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EDictApp "any") (EVar "isTestedParam")) (EVar "ps")))
(DFunDef false "isTestedParam" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "isTestedParam") (EVar "p")))
(DFunDef false "isTestedParam" ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))
(DTypeSig false "localFunctionRoots" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "localFunctionRoots" ((PVar "refMode") (PVar "acc") (PVar "pats") (PVar "body")) (EIf (EBinOp "&&" (EVar "refMode") (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EApp (EVar "needTrap") (EVar "acc")) (EVar "acc")))
(DTypeSig false "hPat" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyCon "HelperAcc")))))
(DFunDef false "hPat" ((PCon "True") (PVar "acc") (PCon "PLit" (PCon "LString" PWild))) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCon" PWild PWild (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (EVar "acc")) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps")))) (EApp (EVar "listLen") (EVar "ps"))) (EFieldAccess (EVar "acc") "patternTuples")))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EVar "refMode"))) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "ps")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (EVar "a"))) (EVar "b")))
(DFunDef false "hPat" ((PVar "refMode") (PVar "acc") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EVar "p")))
(DFunDef false "hPat" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "POr" PWild) (PCon "PAnn" PWild PWild) (PCon "PLoc" PWild PWild))) (EVar "acc"))
(DTypeSig false "hExpr" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "HelperAcc"))))))
(DFunDef false "hExpr" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "branch") (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectWasmBin") (EFieldAccess (EVar "walk") "types")) (EFieldAccess (EVar "walk") "strings")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (ELit (LString "int")))) (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "branch") (ELit (LString "compare"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueEqRuntimeLines"))) (EIf (EBinOp "==" (EVar "branch") (ELit (LString "compare-number"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "valueCmpNumRuntimeLines"))) (EIf (EBinOp "==" (EVar "branch") (ELit (LString "string"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "strSearchRuntimeLines"))) (EVar "acc"))))) (DoLet false false (PVar "acc") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch")) (EApp (EApp (EVar "need") (EVar "acc")) (EBinOp "++" (EBinOp "++" (ELit (LString "value")) (EApp (EVar "valueOpBlock") (EVar "op"))) (ELit (LString "RuntimeLines")))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "branch") (ELit (LString "int"))) (EApp (EVar "not") (EApp (EVar "isTaggedFixedHead") (EVar "tag")))) (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch"))) (EApp (EApp (EVar "contains") (EVar "op")) (EListLit (ELit (LString "+")) (ELit (LString "-")) (ELit (LString "*")) (ELit (LString "/"))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (EApp (EVar "intOpName") (EVar "op"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBinOp "/=" (EVar "branch") (ELit (LString "float")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "l"))) (EVar "env")) (EVar "r"))))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" (PLit (LString "-")) (PVar "x") (PVar "tag") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "negationStamp") (EFieldAccess (EVar "walk") "types")) (EVar "env")) (EVar "tag")) (EVar "x")) (EVar "RTFloat"))) (EVar "acc") (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "neg"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))))) (clause ((PVar "acc") (PVar "env") (PAs "app" (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "ctorArities")) (EVar "env")) (EVar "app"))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoLet false false (PVar "acc") (EMatch (EVar "f") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "loc")) (EVar "name")) (EVar "args"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EMatch (EVar "f") (arm (PCon "CVar" PWild PWild) () (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "f"))))) (EVar "args"))))) (clause ((PVar "acc") (PVar "env") (PCon "CVar" (PVar "name") PWild)) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "walk") "refMode") (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "walk") "types") "fnNames")) (EApp (EApp (EVar "externNeedsClosure") (EFieldAccess (EVar "walk") "types")) (EVar "name")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EVar "acc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "runtimeRoots") (EFieldAccess (EVar "walk") "types")) (EVar "acc")) (EVar "noDeclLoc")) (EVar "name")) (EListLit))))) (clause ((PVar "acc") PWild (PCon "CMethod" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") PWild (PCon "CDict" PWild PWild)) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "closApplyLines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "acc") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "b"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode"))) (EIf (EFieldAccess (EVar "walk") "refMode") (EApp (EApp (EVar "need") (EApp (EApp (EVar "lamParamTrap") (EVar "acc")) (EVar "pats"))) (ELit (LString "closApplyLines"))) (EVar "acc"))) (EVar "pats"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "envBindPat"))) (EVar "env")) (EVar "pats"))) (EVar "b"))) (clause ((PVar "acc") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PVar "env") (PCon "CLet" (PVar "recFlag") (PVar "pat") (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PVar "acc") (EMatch (ETuple (EVar "recFlag") (EVar "pat") (EVar "a")) (arm (PTuple (PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "a"))) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindGroups") (EVar "binds")) (EVar "env"))) (DoLet false false (PVar "acc") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CBind" PWild (PVar "cs") (PVar "loc") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "hBind") (EVar "walk")) (EVar "inner")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "CBind") (ELit (LString "$local"))) (EVar "cs")) (EVar "loc")) (EVar "bid"))))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "inner")) (EVar "b"))))) (clause ((PVar "acc") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "hStmts") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "stmts"))) (clause ((PVar "acc") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "hTree") (EFieldAccess (EVar "walk") "refMode")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (EVar "tree"))) (clause ((PVar "acc") (PVar "env") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "hArm") (EVar "walk")) (EVar "env"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PVar "env") (PCon "CTuple" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CList" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CArray" (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "xs"))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EListLit (EVar "lo") (EVar "hi")))) (clause ((PVar "acc") (PVar "env") (PCon "CRecord" PWild (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "x"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "x")))) (EVar "acc")) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") (PLit (LString "value")) (PLit (LString "")) PWild)) (EApp (EApp (EApp (EVar "go") (ERecordUpdate (EVar "acc") ((fa "refRead" (EVar "True"))))) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CFieldAccess" (PVar "x") PWild PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CRecordUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CVariantUpdate" PWild (PVar "x") (PVar "fs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "a")) (EVar "env")) (EVar "e")))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "fs"))) (clause ((PVar "acc") (PVar "env") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "x"))) (clause ((PVar "acc") (PVar "env") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "env")) (EVar "e"))) (clause ((PVar "acc") PWild (POr (PCon "CLit" PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "ex0"))))
(DTypeSig false "externNeedsClosure" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "externNeedsClosure" ((PVar "ctx") (PVar "symbol")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "symbol")) (EFieldAccess (EVar "ctx") "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (ETuple (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (EFieldAccess (EVar "fact") "callableShape")) (arm (PTuple (PCon "Some" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "shape") "loweredCoreArity") (ELit (LInt 0))) (EMatch (EApp (EVar "wasmFamily") (EVar "key")) (arm (PCon "Some" (PVar "family")) () (EApp (EVar "isWasmExternFamily") (EVar "family"))) (arm (PCon "None") () (EVar "False"))))) (arm (PTuple (PCon "None") PWild) () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hStmts" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "HelperAcc"))))))
(DFunDef false "hStmts" ((PVar "walk") (PVar "acc0") (PVar "env0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PAs "pat" (PCon "PVar" PWild PWild PWild)) (PAs "lam" (PCon "CLam" (PVar "pats") (PVar "body")))) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "localFunctionRoots") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pats")) (EVar "body"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "lam"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSLet" (PVar "recFlag") (PVar "pat") (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat"))) (EIf (EVar "recFlag") (EVar "inner") (EVar "env"))) (EVar "x"))) (EVar "inner")) (EVar "rest"))))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))) (clause ((PVar "acc") (PVar "env") (PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "env")) (EVar "x"))) (EVar "env")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "hArm" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CArm") (TyCon "HelperAcc"))))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "acc") (PVar "inner")) (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "acc")) (EVar "inner")) (EVar "b")))))
(DFunDef false "hArm" ((PVar "walk") (PVar "env") (PVar "acc") (PCon "CArmAlt" (PVar "pat") (PVar "guards") PWild)) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EVar "hGuards") (EVar "walk")) (EVar "env")) (EVar "acc")) (EVar "pat")) (EVar "guards"))))
(DTypeSig false "hGuards" (TyFun (TyCon "HelperWalk") (TyFun (TyCon "Env") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyCon "HelperAcc") (TyCon "Env"))))))))
(DFunDef false "hGuards" ((PVar "walk") (PVar "env") (PVar "acc") (PVar "pat") (PVar "guards")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "a") (PVar "scope")) (PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBool" (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EVar "a")) (EVar "scope")) (EVar "x")) (EVar "scope"))) (arm (PCon "CGBind" (PVar "p") (PVar "x")) () (ETuple (EApp (EApp (EApp (EApp (EVar "hExpr") (EVar "walk")) (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "a")) (EVar "p"))) (EVar "scope")) (EVar "x")) (EApp (EApp (EVar "envBindPat") (EVar "p")) (EVar "scope"))))))) (ETuple (EApp (EApp (EApp (EVar "hPat") (EFieldAccess (EVar "walk") "refMode")) (EVar "acc")) (EVar "pat")) (EApp (EApp (EVar "envBindPat") (EVar "pat")) (EVar "env")))) (EVar "guards")))
(DTypeSig false "hTree" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTree") (TyCon "HelperAcc")))))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "LetRefuted" (PVar "loc")))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "VariantMiss" (PVar "loc") PWild))) (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PCon "True") (PVar "acc") (PCon "CTFail" (PCon "NoArm" (PVar "loc")))) (EApp (EApp (EVar "locatedNonexh") (EVar "acc")) (EVar "loc")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTGuard" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTDrop" (PVar "t"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "t")))
(DFunDef false "hTree" ((PVar "refMode") (PVar "acc") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "hBranch") (EVar "refMode"))) (EVar "acc")) (EVar "branches"))) (EVar "dft")))
(DFunDef false "hTree" (PWild (PVar "acc") (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild))) (EVar "acc"))
(DTypeSig false "hBranch" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "CTBranch") (TyCon "HelperAcc")))))
(DFunDef false "hBranch" ((PVar "refMode") (PVar "acc") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoLet false false (PVar "acc") (EMatch (EVar "head") (arm (PCon "HLit" (PVar "lit")) () (EApp (EApp (EApp (EVar "hPat") (EVar "refMode")) (EVar "acc")) (EApp (EVar "PLit") (EVar "lit")))) (arm (PCon "HCons") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HNil") () (ERecordUpdate (EVar "acc") ((fa "patternList" (EVar "True"))))) (arm (PCon "HTuple" (PVar "n")) () (ERecordUpdate (EVar "acc") ((fa "patternTuples" (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "n"))) (EVar "n")) (EFieldAccess (EVar "acc") "patternTuples")))))) (arm PWild () (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "hTree") (EVar "refMode")) (EVar "acc")) (EVar "tree")))))
(DTypeSig false "locatedTrap" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedTrap" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (EApp (EVar "needSite") (EVar "acc")) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "locatedNonexh" (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyCon "HelperAcc"))))
(DFunDef false "locatedNonexh" ((PVar "acc") (PVar "loc")) (EIf (EApp (EVar "sitePackable") (EVar "loc")) (ERecordUpdate (EApp (EVar "needSite") (EVar "acc")) ((fa "nonexh" (EVar "True")))) (EApp (EVar "needTrap") (EVar "acc"))))
(DTypeSig false "argCheckedExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "argCheckedExterns" () (EListLit (ELit (LString "arrayMake")) (ELit (LString "arrayMakeWith")) (ELit (LString "byteBlockMake")) (ELit (LString "byteBlockCopyUnsafe")) (ELit (LString "bytesToFloat64"))))
(DTypeSig false "i32ArgExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "i32ArgExterns" () (EListLit (ELit (LString "stringSlice")) (ELit (LString "stringCodepointAtByte")) (ELit (LString "stringFindBytesFrom")) (ELit (LString "floatToFixed")) (ELit (LString "floatToSignificant")) (ELit (LString "byteBlockGetUnsafe")) (ELit (LString "byteBlockSetUnsafe")) (ELit (LString "byteBlockBlit"))))
(DTypeSig false "runtimeRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyCon "HelperAcc") (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "HelperAcc")))))))
(DFunDef false "runtimeRoots" ((PVar "ctx") (PVar "acc") (PVar "loc") (PVar "symbol") (PVar "args")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EVar "ctx") "externFacts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftLeft")) (ELit (LString "intShiftLeft")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "left")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EListLit (ELit (LString "shiftRight")) (ELit (LString "intShiftRight")))))) (EApp (EApp (EVar "needInt") (EVar "acc")) (ELit (LString "right")))) (arm (PCon "Some" (PLit (LString "panic"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "argCheckedExterns")))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "argCheckRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EApp (EVar "contains") (EVar "key")) (EVar "i32ArgExterns")))) (EApp (EApp (EVar "need") (EVar "acc")) (ELit (LString "intI32RuntimeLines")))) (arm (PCon "Some" (PLit (LString "stringSliceBytes"))) () (EApp (EApp (EVar "needMany") (EApp (EVar "needSite") (EVar "acc"))) (EListLit (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))) (arm (PCon "Some" (PLit (LString "indexError"))) () (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAt"))) (EBinOp "==" (EVar "key") (ELit (LString "sliceError")))))) (EApp (EApp (EVar "need") (EApp (EApp (EVar "locatedTrap") (EVar "acc")) (EVar "loc"))) (ELit (LString "trapIntRuntimeLines")))) (arm (PCon "Some" (PVar "key")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EBinOp "==" (EVar "key") (ELit (LString "panicAt")))))) (EBlock (DoLet false false (PVar "acc") (EIf (EBinOp "==" (EVar "key") (ELit (LString "indexErrorAtSite"))) (EApp (EApp (EVar "need") (EApp (EVar "needTrap") (EVar "acc"))) (ELit (LString "trapIntRuntimeLines"))) (EApp (EVar "needTrap") (EVar "acc")))) (DoExpr (EMatch (EVar "args") (arm (PCons (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) PWild) () (EVar "acc")) (arm PWild () (EApp (EVar "needSite") (EVar "acc"))))))) (arm PWild () (EVar "acc"))))
(DTypeSig false "intOpName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "intOpName" ((PLit (LString "+"))) (ELit (LString "add")))
(DFunDef false "intOpName" ((PLit (LString "-"))) (ELit (LString "sub")))
(DFunDef false "intOpName" ((PLit (LString "*"))) (ELit (LString "mul")))
(DFunDef false "intOpName" (PWild) (ELit (LString "div")))
(DTypeSig false "valueOpBlock" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueOpBlock" ((PLit (LString "+"))) (ELit (LString "Add")))
(DFunDef false "valueOpBlock" ((PLit (LString "-"))) (ELit (LString "Sub")))
(DFunDef false "valueOpBlock" ((PLit (LString "*"))) (ELit (LString "Mul")))
(DFunDef false "valueOpBlock" ((PLit (LString "/"))) (ELit (LString "Div")))
(DFunDef false "valueOpBlock" (PWild) (ELit (LString "Mod")))
(DTypeSig false "printRoots" (TyFun (TyCon "WasmTypeContext") (TyFun (TyApp (TyCon "Option") (TyCon "EntryFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))))
(DFunDef false "printRoots" ((PVar "ctx") (PVar "outcome") (PVar "groups") (PVar "acc")) (EBlock (DoLet false false (PVar "body") (EApp (EApp (EMethodRef "filterMap") (EVar "mainBodyD")) (EVar "groups"))) (DoExpr (EMatch (EVar "body") (arm (PCons (PVar "e") PWild) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "varStamp") (EVar "ctx")) (EVar "envEmpty")) (ELit (LString "main")))) (DoLet false false (PVar "stamp") (EMatch (EVar "outcome") (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsUnit"))) (EVar "RTUnit")) (arm (PCon "Some" (PVar "fact")) ((GBool (EFieldAccess (EVar "fact") "entryMainIsFloat"))) (EVar "RTFloat")) (arm PWild () (EIf (EBinOp "==" (EVar "own") (EVar "RTValue")) (EApp (EApp (EApp (EVar "cexprStamp") (EVar "ctx")) (EVar "envEmpty")) (EVar "e")) (EVar "own"))))) (DoExpr (EIf (EBinOp "==" (EVar "stamp") (EVar "RTFloat")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "floatRuntimeLines")) (ELit (LString "ioStrRuntimeLines")))) (EIf (EBinOp "==" (EVar "stamp") (EVar "RTChar")) (EApp (EApp (EVar "needMany") (EVar "acc")) (EListLit (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")))) (EVar "acc")))))) (arm (PList) () (EVar "acc"))))))
(DTypeSig false "mainBodyD" (TyFun (TyCon "CBind") (TyApp (TyCon "Option") (TyCon "CExpr"))))
(DFunDef false "mainBodyD" ((PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "e"))) PWild PWild)) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "mainBodyD" (PWild) (EVar "None"))
(DTypeSig false "representationOf" (TyFun (TyCon "WasmDemand") (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "WasmDemand")))))
(DFunDef false "representationOf" ((PVar "source") (PVar "str") (PVar "acc")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EDictApp "flatMap") (EVar "helperTypes")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EBinOp "||" (EVar "str") (EApp (EApp (EVar "contains") (ELit (LString "str"))) (EVar "types"))) (EApp (EApp (EVar "contains") (ELit (LString "u8arr"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EFieldAccess (EVar "source") "uses")) (EVar "UseStr")) (EFieldAccess (EVar "source") "uses"))) (DoLet false false (PVar "uses") (EIf (EApp (EApp (EVar "contains") (ELit (LString "arr"))) (EVar "types")) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseArray")) (EVar "uses"))) (DoLet false false (PVar "uses") (EIf (EBinOp "||" (EFieldAccess (EVar "acc") "patternList") (EApp (EApp (EVar "contains") (ELit (LString "C_Cons"))) (EVar "types"))) (EApp (EApp (EVar "addUse") (EVar "uses")) (EVar "UseList")) (EVar "uses"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EFieldAccess (EVar "source") "tupleArities"))) (EVar "omEmpty"))) (DoLet false false (PVar "extraTuples") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "k")) (EFieldAccess (EVar "acc") "patternTuples"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "patternTuples")))) (DoExpr (ERecordUpdate (EVar "source") ((fa "uses" (EVar "uses")) (fa "refBox" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "source") "refBox") (EFieldAccess (EVar "acc") "refRead")) (EApp (EApp (EVar "contains") (ELit (LString "refbox"))) (EVar "types")))) (fa "tupleArities" (EBinOp "++" (EFieldAccess (EVar "source") "tupleArities") (EVar "extraTuples"))))))))
(DTypeSig true "reservedTypeRootName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reservedTypeRootName" ((PVar "name")) (EBinOp "++" (ELit (LString "T_")) (EApp (EVar "injectiveIdent") (EVar "name"))))
(DTypeSig false "physicalTypes" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "CProgram") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "WasmDemand") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "physicalTypes" (PWild PWild (PCon "False") PWild PWild) (EListLit (ELit (LString "boxint")) (ELit (LString "float"))))
(DFunDef false "physicalTypes" ((PVar "constructors") (PAs "cp" (PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (PCon "True") (PVar "clos") (PVar "rep")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "dictarr")) (ELit (LString "slotarr")) (ELit (LString "dict")) (ELit (LString "T_Option")) (ELit (LString "C_Some")) (ELit (LString "T_Result")) (ELit (LString "C_Ok")) (ELit (LString "C_Err")) (ELit (LString "T_Ordering"))) (EApp (EApp (EMethodRef "map") (EVar "slotTypeName")) (EApp (EVar "slotTypeArities") (EVar "cp")))) (EIf (EVar "clos") (EVar "closPhysicalTypes") (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseStr")) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseList")) (EListLit (ELit (LString "T_List")) (ELit (LString "C_Cons"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EListLit (EApp (EVar "reservedTypeRootName") (EBinOp "++" (ELit (LString "$Tuple")) (EApp (EVar "intToString") (EVar "n")))) (EBinOp "++" (ELit (LString "C_Tup")) (EApp (EVar "intToString") (EVar "n")))))) (EFieldAccess (EVar "rep") "tupleArities"))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseArray")) (EListLit (ELit (LString "arr"))) (EListLit))) (EIf (EFieldAccess (EVar "rep") "refBox") (EListLit (ELit (LString "refbox"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseU64")) (EListLit (ELit (LString "u64"))) (EListLit))) (EIf (EApp (EApp (EVar "hasUse") (EVar "rep")) (EVar "UseI64")) (EListLit (ELit (LString "i64"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "ctor") (PVar "ty"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "ty")) (EListLit (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Ordering")))) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredRuntimeType") (EVar "constructors")) (EVar "ty")))) (EListLit) (EBinOp "++" (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WUserType") (EVar "ty")))) (EIf (EBinOp ">" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "declaredCtorArity") (EVar "constructors")) (EVar "ctor"))) (ELit (LInt 0))) (EListLit (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WConstructorType") (EVar "ctor")))) (EListLit)))))) (EVar "ctorTypes")))) (EVar "omEmpty"))))
(DTypeSig false "closPhysicalTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "closPhysicalTypes" () (EListLit (ELit (LString "argarr")) (ELit (LString "clos"))))
(DTypeSig true "slotTypeMax" (TyCon "Int"))
(DFunDef false "slotTypeMax" () (ELit (LInt 64)))
(DTypeSig false "slotTypeArities" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "slotTypeArities" ((PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") (PVar "mctx") (PVar "facts"))) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "impls")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "bindCallsMethod")) (EVar "binds")))) (EListLit) (EBlock (DoLet false false (PVar "contexts") (EApp (EApp (EVar "omFromPairs") (EVar "mctx")) (EVar "omEmpty"))) (DoLet false false (PVar "arities") (EApp (EApp (EMethodRef "map") (EApp (EVar "slotArityOfFact") (EVar "contexts"))) (EFieldAccess (EVar "facts") "factMethodResults"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "n")))) (EVar "arities")))) (ERangeList (ELit (LInt 1)) (EVar "slotTypeMax") true))))))
(DTypeSig false "bindCallsMethod" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindCallsMethod" () (EApp (EApp (EVar "CW.foldBindBodies") (ELam ((PVar "seen") (PVar "e")) (EBinOp "||" (EVar "seen") (EApp (EVar "isMethodRef") (EVar "e"))))) (EVar "False")))
(DTypeSig false "isMethodRef" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isMethodRef" ((PCon "CMethod" PWild PWild)) (EVar "True"))
(DFunDef false "isMethodRef" (PWild) (EVar "False"))
(DTypeSig false "slotArityOfFact" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "MethodResultFact") (TyCon "Int"))))
(DFunDef false "slotArityOfFact" ((PVar "contexts") (PVar "row")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EFieldAccess (EVar "row") "iface")) (EFieldAccess (EVar "row") "method"))) (EVar "contexts")))) (EFieldAccess (EVar "row") "valueArity")))
(DTypeSig false "addUse" (TyFun (TyApp (TyCon "List") (TyCon "WasmUse")) (TyFun (TyCon "WasmUse") (TyApp (TyCon "List") (TyCon "WasmUse")))))
(DFunDef false "addUse" ((PVar "uses") (PVar "use")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "use")))) (EVar "uses")) (EVar "uses") (EBinOp "::" (EVar "use") (EVar "uses"))))
(DTypeSig true "helperOrder" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperOrder" () (EListLit (ELit (LString "closApplyLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "strConcatRuntimeLines")) (ELit (LString "appendRuntimeLines")) (ELit (LString "valueEqRuntimeLines")) (ELit (LString "valueAddRuntimeLines")) (ELit (LString "valueSubRuntimeLines")) (ELit (LString "valueMulRuntimeLines")) (ELit (LString "valueDivRuntimeLines")) (ELit (LString "valueModRuntimeLines")) (ELit (LString "valueCmpNumRuntimeLines")) (ELit (LString "u64RuntimeLines")) (ELit (LString "i64RuntimeLines")) (ELit (LString "stderrRuntimeLines")) (ELit (LString "rngRuntimeLines")) (ELit (LString "hashRuntimeLines")) (ELit (LString "hashStringRuntimeLines")) (ELit (LString "floatRemRuntimeLines")) (ELit (LString "floatRuntimeLines")) (ELit (LString "hashFloatRuntimeLines")) (ELit (LString "randomFloatRuntimeLines")) (ELit (LString "strSearchRuntimeLines")) (ELit (LString "strToIntRuntimeLines")) (ELit (LString "strReverseRuntimeLines")) (ELit (LString "strJoinRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "strCodecRuntimeLines")) (ELit (LString "byteBlockRuntimeLines")) (ELit (LString "charFromCodeRuntimeLines")) (ELit (LString "charClassRuntimeLines")) (ELit (LString "readJobRuntimeLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRefusedPanicLines")) (ELit (LString "ioReadFileLines")) (ELit (LString "ioFetchTextLines")) (ELit (LString "ioFileExistsLines")) (ELit (LString "ioPathEntryExistsLines")) (ELit (LString "ioCanonicalizeLines")) (ELit (LString "ioWriteFileLines")) (ELit (LString "ioAppendFileLines")) (ELit (LString "ioRenameLines")) (ELit (LString "ioListDirLines")) (ELit (LString "ioStatFileLines")) (ELit (LString "ioMakeDirLines")) (ELit (LString "ioCreatePrivateEntryLines")) (ELit (LString "ioRemoveFileLines")) (ELit (LString "ioRemoveDirLines")) (ELit (LString "ioFsyncLines")) (ELit (LString "ioFileModeLines")) (ELit (LString "ioWriteFileModeLines")) (ELit (LString "ioIsSymlinkLines")) (ELit (LString "ioSetFileModeLines")) (ELit (LString "ioMakeTempDirLines")) (ELit (LString "ioReadLinkLines")) (ELit (LString "ioCreateSymlinkLines")) (ELit (LString "ioSetModifiedTimeLines")) (ELit (LString "ioGetEnvLines")) (ELit (LString "ioReadLineLines")) (ELit (LString "ioReadAllLines")) (ELit (LString "ioReadAllBytesLines")) (ELit (LString "ioReadExactlyLines")) (ELit (LString "ioExecutablePathLines")) (ELit (LString "jsffiArrayLines")) (ELit (LString "jsffiResultStrLines")) (ELit (LString "ioArgsLines")) (ELit (LString "writeFileBytesLines")) (ELit (LString "osEntropyLines")) (ELit (LString "readFileBytesLines")) (ELit (LString "copyFileLines")) (ELit (LString "floatStrLines")) (ELit (LString "floatFixedLines")) (ELit (LString "floatSigLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines")) (ELit (LString "intRuntimeLines")) (ELit (LString "siteRuntimeLines")) (ELit (LString "strSliceAtRuntimeLines")) (ELit (LString "argCheckRuntimeLines")) (ELit (LString "intI32RuntimeLines"))))
(DData Public "HelperManifest" () ((variant "HelperManifest" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "HelperManifest")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HelperManifest" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "HelperManifest" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "HelperManifest")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HelperManifest" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HelperManifest ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig false "helperFunctions" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest"))))
(DFunDef false "helperFunctions" ((PVar "defines") (PVar "calls")) (EApp (EApp (EApp (EVar "HelperManifest") (EVar "defines")) (EVar "calls")) (EListLit)))
(DTypeSig true "helperManifest" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyCon "HelperManifest"))))
(DFunDef false "helperManifest" ((PVar "plan") (PVar "name")) (EBlock (DoLet false false (PCon "HelperManifest" (PVar "defines") (PVar "calls") PWild) (EIf (EBinOp "==" (EVar "name") (ELit (LString "closApplyLines"))) (EApp (EVar "closApplyManifest") (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse"))) (EApp (EApp (EApp (EApp (EVar "helperManifestWith") (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines")))) (EFieldAccess (EVar "plan") "intHelpers")) (EFieldAccess (EVar "plan") "nonexhaustiveRuntime")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "HelperManifest") (EVar "defines")) (EVar "calls")) (EApp (EApp (EVar "helperNamedUses") (EVar "plan")) (EVar "name"))))))
(DTypeSig false "closApplyManifest" (TyFun (TyCon "ClosureReach") (TyCon "HelperManifest")))
(DFunDef false "closApplyManifest" ((PVar "reach")) (EBlock (DoLet false false (PVar "codes") (EApp (EVar "partialCodes") (EVar "reach"))) (DoLet false false (PVar "applied") (EApp (EVar "ascending") (EFieldAccess (EFieldAccess (EVar "reach") "use") "applied"))) (DoExpr (EApp (EApp (EVar "helperFunctions") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "mdk_pap"))))) (EVar "codes"))) (EIf (EApp (EVar "appliesArray") (EVar "reach")) (EListLit (ETuple (ELit (LString "__mdk_apply")) (ELit (LInt 2)))) (EListLit))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_ap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EVar "applied"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (ELit (LString "mdk_pap")) (EApp (EVar "intToString") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "filterList") (EVar "isDirectArity")) (EApp (EVar "partialCounts") (EVar "reach")))))) (EListLit)))))
(DTypeSig false "helperManifestWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "HelperManifest"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "closApplyLines"))) (EApp (EVar "closApplyManifest") (EApp (EVar "closureReach") (EVar "everyClosureUse"))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_unbox_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_box_wide_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_bool")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioStrRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_u8_word")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_print_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_print_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_words")) (ELit (LString "mdk_write_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strLeafRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_cp_count")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_byte_off")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_append")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_char_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_slice")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_cp_at_byte")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_slice_bytes")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_dbg_esc_byte")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_dbg_quote")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_debug_string_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_debug_char_lit")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bytes_match_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_starts_with")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_ends_with")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strConcatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_concat")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "appendRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_append")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_append")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueEqRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_str_cmp")) (ELit (LString "mdk_str_eq")) (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueAddRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "add"))) (EListLit (ELit (LString "mdk_int_add")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueSubRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "sub"))) (EListLit (ELit (LString "mdk_int_sub")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueMulRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "mul"))) (EListLit (ELit (LString "mdk_int_mul")))))
(DFunDef false "helperManifestWith" ((PVar "i64") PWild PWild (PLit (LString "valueDivRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "div"))) (EBinOp "++" (EListLit (ELit (LString "mdk_int_div")) (ELit (LString "mdk_write_err_word"))) (EIf (EVar "i64") (EListLit (ELit (LString "mdk_i64_div"))) (EListLit)))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueModRuntimeLines"))) (EApp (EApp (EVar "valueArithManifest") (ELit (LString "mod"))) (EListLit (ELit (LString "mdk_float_rem")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_value_eq_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_cmp_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_lt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_le_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_gt_num")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_value_ge_num")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "u64RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_u64_shl")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_shr")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_u64_mulhi")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "i64RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_i64_div")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "stderrRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_eprint_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_strln")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_eprint_bytes")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "rngRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_rng_ensure")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_next_u64")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_int")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_random_bool")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_random_char")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_rng_seed")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_mix64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_hash_bool")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashStringRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_string")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatRemRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_rem")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_to_float")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_int")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_round")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "hashFloatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_hash_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_hash_mix64")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "randomFloatRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_random_float")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_next_u64")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strSearchRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_count_occ")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_find_from")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_str_last_index_of")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_eq")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_cmp")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_str_compare")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_cp_count")) (ELit (LString "mdk_bytes_match_at")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strToIntRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_box_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strReverseRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_reverse")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strJoinRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_join")) (ELit (LInt 2))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "utf8LossyRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_utf8_step")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_utf8_valid_count")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strCodecRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_to_chars")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_nbytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_emit_at")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_chars_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_str_to_utf8_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_utf8_bytes_to_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "byteBlockRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_bb_copy")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_bb_from_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_int_array")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_from_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_to_string")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_write_stdout")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_get")) (ELit (LInt 2))) (ETuple (ELit (LString "mdk_sha_set")) (ELit (LInt 3))) (ETuple (ELit (LString "mdk_sha_k")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_sha_block")) (ELit (LInt 4))) (ETuple (ELit (LString "mdk_sha256")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_print_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "charFromCodeRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_from_code")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "charClassRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_char_is_alpha")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_space")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_lower")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_is_punct")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_upper")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_char_to_lower")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "readJobRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_job_take")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_job_cancel")) (ELit (LInt 1))))) (EListLit)))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushPathLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushPathMoreLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_path_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushGrantLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_reset")) (ELit (LString "mdk_grant_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPushGrantMoreLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_push_grant_more")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_grant_push")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioResultLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_io_result_bytes")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_io_result_to_str")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_result_len")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRefusedPanicLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_refused_panic")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_err_u8arr")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_not_utf8")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_read_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_utf8_valid_count"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFetchTextLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_fetch_text_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fetch_text"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFileExistsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_file_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioPathEntryExistsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_path_entry_exists_io")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_path_entry_exists")) (ELit (LString "mdk_refused_panic")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCanonicalizeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_canonicalize_path_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_canonicalize_path"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioWriteFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioAppendFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_append_file_io")) (ELit (LInt 3))))) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_append_file")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRenameLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_rename_io")) (ELit (LInt 4))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_push_grant_more")) (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_rename"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioListDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_list_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_list_dir")) (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioStatFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_stat_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_stat_file")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_private_entry_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_create_private_entry"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioMakeDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_make_dir"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRemoveFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_file_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_file"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioRemoveDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_remove_dir_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_remove_dir"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFsyncLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_fsync_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_fsync"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_file_mode_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_box_int")) (ELit (LString "mdk_stat_field"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioWriteFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_mode_io")) (ELit (LInt 4))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_mode"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioIsSymlinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_is_symlink_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_is_symlink"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioSetFileModeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_file_mode_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_file_mode")))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioMakeTempDirLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_make_temp_dir_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_make_temp_dir")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadLinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_link_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_link"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioCreateSymlinkLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_create_symlink_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_push_path_more")) (ELit (LString "mdk_create_symlink"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioSetModifiedTimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_set_modified_time_io")) (ELit (LInt 3))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_set_modified_time"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioGetEnvLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_get_env_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_push_path")) (ELit (LString "mdk_get_env")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadLineLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_line_io")) (ELit (LInt 0))) (ETuple (ELit (LString "mdk_read_line_opt_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_line")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadAllLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadAllBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_all_bytes_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_read_all")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioReadExactlyLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_exactly_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_read_exactly")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioExecutablePathLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_executable_path_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_executable_path")) (ELit (LString "mdk_io_result_to_str")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "jsffiArrayLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_push_ints")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_result_i64")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_jsffi_copy_back")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word")) (ELit (LString "mdk_box_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "jsffiResultStrLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_jsffi_result_str")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_io_result_bytes")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "ioArgsLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_arg_to_str")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_args_io")) (ELit (LInt 0))))) (EListLit (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_u8_to_str_lossy")) (ELit (LString "mdk_args_count")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "writeFileBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_file_bytes_io")) (ELit (LInt 3))))) (EBinOp "::" (ELit (LString "mdk_unbox_int")) (EApp (EVar "writtenPathCalls") (ELit (LString "mdk_write_file_commit"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "osEntropyLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_os_entropy_io")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_os_entropy")) (ELit (LString "mdk_refused_panic")) (ELit (LString "mdk_io_result_bytes")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "copyFileLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_copy_file_io")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_read_file_bytes_io")) (ELit (LString "mdk_write_file_bytes_io")) (ELit (LString "mdk_u8_to_str_lossy")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "readFileBytesLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_read_file_bytes_io")) (ELit (LInt 2))))) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_read_file")) (ELit (LString "mdk_io_result_bytes"))))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatStrLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_string_to_float")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_path_push")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatFixedLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_fixed")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "floatSigLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_float_to_significant")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "stderrWordLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_word")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "trapIntRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_write_err_digits")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_write_err_int")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_write_err_byte")))))
(DFunDef false "helperManifestWith" (PWild (PVar "ints") PWild (PLit (LString "intRuntimeLines"))) (EApp (EVar "intHelperManifest") (EVar "ints")))
(DFunDef false "helperManifestWith" (PWild PWild (PVar "nonexhaustive") (PLit (LString "siteRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EBinOp "::" (ETuple (ELit (LString "mdk_write_err_loc")) (ELit (LInt 1))) (EIf (EVar "nonexhaustive") (EListLit (ETuple (ELit (LString "mdk_trap_nonexh")) (ELit (LInt 1)))) (EListLit)))) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "strSliceAtRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_str_slice_bytes_at")) (ELit (LInt 4))))) (EListLit (ELit (LString "mdk_str_slice_bytes")) (ELit (LString "mdk_write_err_loc")) (ELit (LString "mdk_write_err_word")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "argCheckRuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_array_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_bb_size")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_float64_offset")) (ELit (LInt 2))))) (EListLit (ELit (LString "mdk_unbox_int")) (ELit (LString "mdk_write_err_word")) (ELit (LString "mdk_write_err_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PLit (LString "intI32RuntimeLines"))) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (ELit (LString "mdk_int_i32")) (ELit (LInt 1))))) (EListLit (ELit (LString "mdk_unbox_int")))))
(DFunDef false "helperManifestWith" (PWild PWild PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-manifest: ")) (EVar "name"))))
(DTypeSig true "helperFunctionNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "helperFunctionNames" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EMatch (EApp (EApp (EApp (EApp (EVar "helperManifestWith") (EVar "True")) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg")) (ELit (LString "left")) (ELit (LString "right")))) (EVar "True")) (EVar "name")) (arm (PCon "HelperManifest" (PVar "defs") PWild PWild) () (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "defs")))))) (EVar "helperOrder")))
(DTypeSig false "valueArithManifest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest"))))
(DFunDef false "valueArithManifest" ((PVar "op") (PVar "more")) (EApp (EApp (EVar "helperFunctions") (EListLit (ETuple (EBinOp "++" (ELit (LString "mdk_value_")) (EVar "op")) (ELit (LInt 2))))) (EBinOp "++" (EListLit (ELit (LString "mdk_box_int")) (ELit (LString "mdk_unbox_int"))) (EVar "more"))))
(DTypeSig false "grantedPathCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "grantedPathCalls" ((PVar "rest")) (EBinOp "++" (EListLit (ELit (LString "mdk_push_grant")) (ELit (LString "mdk_push_path")) (ELit (LString "mdk_io_result_to_str"))) (EVar "rest")))
(DTypeSig false "writtenPathCalls" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "writtenPathCalls" ((PVar "commit")) (EApp (EVar "grantedPathCalls") (EListLit (ELit (LString "mdk_write_file_reset")) (ELit (LString "mdk_write_file_push")) (EVar "commit"))))
(DTypeSig false "intHelperManifest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "HelperManifest")))
(DFunDef false "intHelperManifest" ((PVar "used")) (EBlock (DoLet false false (PVar "arith") (EApp (EApp (EVar "filterList") (ELam ((PVar "op")) (EApp (EApp (EVar "contains") (EVar "op")) (EVar "used")))) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "neg"))))) (DoLet false false (PVar "shifts") (EApp (EApp (EVar "filterList") (ELam ((PVar "dir")) (EApp (EApp (EVar "contains") (EVar "dir")) (EVar "used")))) (EListLit (ELit (LString "left")) (ELit (LString "right"))))) (DoLet false false (PVar "core") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ETuple (ELit (LString "mdk_int_operand")) (ELit (LInt 1))) (ETuple (ELit (LString "mdk_int_overflow")) (ELit (LInt 4)))))) (DoLet false false (PVar "traps") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "arith")) (EApp (EVar "isEmptyL") (EVar "shifts"))) (EListLit) (EListLit (ELit (LString "mdk_write_err_byte")) (ELit (LString "mdk_write_err_int")) (ELit (LString "mdk_write_err_word"))))) (DoExpr (EApp (EApp (EVar "helperFunctions") (EBinOp "++" (EBinOp "++" (EVar "core") (EApp (EApp (EMethodRef "map") (EVar "intOpFunc")) (EVar "arith"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "dir")) (ETuple (EBinOp "++" (ELit (LString "mdk_shift_")) (EVar "dir")) (ELit (LInt 2))))) (EVar "shifts")))) (EBinOp "++" (EVar "traps") (EIf (EApp (EVar "isEmptyL") (EVar "arith")) (EListLit) (EListLit (ELit (LString "mdk_write_err_loc")))))))))
(DTypeSig false "intOpFunc" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "intOpFunc" ((PLit (LString "neg"))) (ETuple (ELit (LString "mdk_int_neg")) (ELit (LInt 2))))
(DFunDef false "intOpFunc" ((PVar "op")) (ETuple (EBinOp "++" (ELit (LString "mdk_int_")) (EVar "op")) (ELit (LInt 3))))
(DTypeSig false "resultStrUses" (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))
(DFunDef false "resultStrUses" () (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DTypeSig false "helperNamedUses" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "closApplyLines"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "closPhysicalTypes") (EApp (EVar "closureTypes") (EApp (EVar "closureReach") (EFieldAccess (EVar "plan") "closureUse"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "count"))) (ETuple (EApp (EVar "WasmType") (EVar "name")) (EDictApp "count")))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "declared")))) (EListLit (ETuple (ELit (LString "argarr")) (ELit (LInt 78))) (ETuple (ELit (LString "clos")) (ELit (LInt 8))) (ETuple (ELit (LString "clos1")) (ELit (LInt 8))) (ETuple (ELit (LString "clos2")) (ELit (LInt 10))) (ETuple (ELit (LString "clos3")) (ELit (LInt 12))) (ETuple (ELit (LString "clos4")) (ELit (LInt 14))) (ETuple (ELit (LString "closn")) (ELit (LInt 3))) (ETuple (ELit (LString "codety")) (ELit (LInt 2))) (ETuple (ELit (LString "slot2")) (ELit (LInt 3))) (ETuple (ELit (LString "slot3")) (ELit (LInt 4))) (ETuple (ELit (LString "slot4")) (ELit (LInt 5))) (ETuple (ELit (LString "slot5")) (ELit (LInt 6)))))))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 7)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strLeafRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 52))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 81)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strConcatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 5)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 15))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashStringRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 4))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 27))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 18)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strReverseRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strJoinRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 9))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 11))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 8)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 15)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 13))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 21)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 59)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "readJobRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "refbox"))) (ELit (LInt 6))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushPathLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushPathMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushGrantLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPushGrantMoreLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 5))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioResultLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 7))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 14)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFetchTextLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCanonicalizeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Tup4"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioMakeDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRemoveFileLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioRemoveDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFsyncLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioIsSymlinkLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioSetFileModeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioMakeTempDirLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadLinkLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EVar "resultStrUses"))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Cons"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "copyFileLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "T_Result"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Err"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Ok"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatStrLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "C_Some"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1))) (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatFixedLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatSigLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "rngRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_seeded"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmGlobal") (ELit (LString "mdk_rng_state"))) (ELit (LInt 4)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueEqRuntimeLines"))) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "boxint"))) (ELit (LInt 2))) (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 31)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 10)))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 8))))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueCmpNumRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 30)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 10)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueAddRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueSubRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueMulRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" ((PVar "plan") (PLit (LString "valueModRuntimeLines"))) (EBinOp "++" (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 6)))) (EApp (EApp (EVar "wideNamedUses") (EVar "plan")) (ELit (LInt 6)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "u64RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "i64RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "hashRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "floatRemRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "charClassRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadAllLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 2)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "stderrWordLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "intRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3))) (ETuple (EApp (EVar "WasmType") (ELit (LString "u8arr"))) (ELit (LInt 3)))))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit))
(DFunDef false "helperNamedUses" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: unknown-wasm-helper-uses: ")) (EVar "name"))))
(DTypeSig false "wideNamedUses" (TyFun (TyCon "WasmDemandPlan") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int"))))))
(DFunDef false "wideNamedUses" ((PVar "plan") (PVar "count")) (EBinOp "++" (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "i64RuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (EDictApp "count"))) (EListLit)) (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "plan")) (ELit (LString "u64RuntimeLines"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (EDictApp "count"))) (EListLit))))
(DTypeSig true "jsWrapperUses" (TyFun (TyCon "JsImport") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsWrapperUses" ((PVar "imp")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "jsParamUses")) (EFieldAccess (EVar "imp") "params")) (EApp (EVar "jsResultUses") (EFieldAccess (EVar "imp") "result"))))
(DTypeSig false "jsParamUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsParamUses" ((PLit (LString "Array"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "arr"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "String"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "str"))) (ELit (LInt 3)))))
(DFunDef false "jsParamUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 2)))))
(DFunDef false "jsParamUses" (PWild) (EListLit))
(DTypeSig false "jsResultUses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "WasmSymbol") (TyCon "Int")))))
(DFunDef false "jsResultUses" ((PLit (LString "Float"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "float"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "U64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "u64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" ((PLit (LString "I64"))) (EListLit (ETuple (EApp (EVar "WasmType") (ELit (LString "i64"))) (ELit (LInt 1)))))
(DFunDef false "jsResultUses" (PWild) (EListLit))
(DTypeSig false "helperDependencies" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "appendRuntimeLines"))) (EListLit (ELit (LString "strLeafRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "byteBlockRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "ioStrRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "floatRuntimeLines"))) (EListLit (ELit (LString "floatFmtImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "hashFloatRuntimeLines"))) (EListLit (ELit (LString "hashRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "intRuntimeLines"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioExecutablePathLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadAllLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRefusedPanicLines"))) (EListLit (ELit (LString "ioResultLines")) (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushGrantMoreLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioPushPathMoreLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioResultLines"))) (EListLit (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioRuntimeLines"))) (EListLit (ELit (LString "ioByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "ioByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "jsffiResultStrLines"))) (EListLit (ELit (LString "ioResultLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "ioRefusedPanicLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "randomFloatRuntimeLines"))) (EListLit (ELit (LString "rngRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "copyFileLines"))) (EListLit (ELit (LString "readFileBytesLines")) (ELit (LString "utf8LossyRuntimeLines")) (ELit (LString "writeFileBytesLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "siteRuntimeLines"))) (EListLit (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "stderrRuntimeLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "stderrWordLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strCodecRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "utf8LossyRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strSearchRuntimeLines"))) (EListLit (ELit (LString "strLeafRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ELit (LString "siteRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "strLeafRuntimeLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "argCheckRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines")) (ELit (LString "trapIntRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "intI32RuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "strToIntRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "trapIntRuntimeLines"))) (EListLit (ELit (LString "stderrByteImportLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueAddRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueCmpNumRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" ((PVar "wide") (PLit (LString "valueDivRuntimeLines"))) (EBinOp "++" (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines"))) (EIf (EVar "wide") (EListLit (ELit (LString "i64RuntimeLines"))) (EListLit))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueEqRuntimeLines"))) (EListLit (ELit (LString "ioRuntimeLines")) (ELit (LString "strSearchRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueModRuntimeLines"))) (EListLit (ELit (LString "floatRemRuntimeLines")) (ELit (LString "ioRuntimeLines")) (ELit (LString "stderrWordLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueMulRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "valueSubRuntimeLines"))) (EListLit (ELit (LString "intRuntimeLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild (PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "ioPushGrantLines")) (ELit (LString "ioPushPathLines")) (ELit (LString "ioResultLines")) (ELit (LString "ioRuntimeLines"))))
(DFunDef false "helperDependencies" (PWild PWild) (EListLit))
(DTypeSig false "helperHostKeys" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatFmtImportLines"))) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatFixedLines"))) (EListLit (ELit (LString "mdk_float_fixed")) (ELit (LString "mdk_float_fixed_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatSigLines"))) (EListLit (ELit (LString "mdk_float_sig")) (ELit (LString "mdk_float_sig_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "floatStrLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_path_reset")) (ELit (LString "mdk_str_to_float")) (ELit (LString "mdk_str_to_float_ok"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "mdk_append_file")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "mdk_arg_byte")) (ELit (LString "mdk_arg_len")) (ELit (LString "mdk_args_count"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioByteImportLines"))) (EListLit (ELit (LString "mdk_write_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "mdk_canonicalize_path"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioExecutablePathLines"))) (EListLit (ELit (LString "mdk_executable_path"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "mdk_fetch_text"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "mdk_file_exists"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "mdk_path_entry_exists"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "mdk_file_mode")) (ELit (LString "mdk_stat_field"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "mdk_fsync"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "mdk_get_env"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "mdk_is_symlink"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "mdk_set_file_mode"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "mdk_make_temp_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "mdk_read_link"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "mdk_create_symlink"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "mdk_set_modified_time"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "mdk_list_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "mdk_create_private_entry"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "mdk_make_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushGrantLines"))) (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_grant_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushGrantMoreLines"))) (EListLit (ELit (LString "mdk_grant_push"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushPathLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_path_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioPushPathMoreLines"))) (EListLit (ELit (LString "mdk_path_push"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadAllLines"))) (EListLit (ELit (LString "mdk_read_all"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "mdk_read_all"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "mdk_read_exactly"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "mdk_read_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "mdk_read_line"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "mdk_remove_dir"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "mdk_remove_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "mdk_grant_push")) (ELit (LString "mdk_rename"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioResultLines"))) (EListLit (ELit (LString "mdk_result_word")) (ELit (LString "mdk_result_len"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "mdk_stat_field")) (ELit (LString "mdk_stat_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "mdk_write_words"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "mdk_write_file")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "mdk_write_file_mode")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" ((PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "mdk_path_push")) (ELit (LString "mdk_result_word"))))
(DFunDef false "helperHostKeys" ((PLit (LString "rngRuntimeLines"))) (EListLit (ELit (LString "mdk_rng_seed"))))
(DFunDef false "helperHostKeys" ((PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "mdk_os_entropy"))))
(DFunDef false "helperHostKeys" ((PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "mdk_read_file"))))
(DFunDef false "helperHostKeys" ((PLit (LString "stderrByteImportLines"))) (EListLit (ELit (LString "mdk_write_err_byte"))))
(DFunDef false "helperHostKeys" ((PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "mdk_write_file_commit")) (ELit (LString "mdk_write_file_push")) (ELit (LString "mdk_write_file_reset"))))
(DFunDef false "helperHostKeys" (PWild) (EListLit))
(DTypeSig false "helperTypes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "helperTypes" ((PLit (LString "appendRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "byteBlockRuntimeLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "charFromCodeRuntimeLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "readJobRuntimeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Some")) (ELit (LString "refbox")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "closApplyLines"))) (EVar "closPhysicalTypes"))
(DFunDef false "helperTypes" ((PLit (LString "floatRuntimeLines"))) (EListLit (ELit (LString "float")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatFixedLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatSigLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "floatStrLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "float")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "hashFloatRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "hashStringRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioAppendFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioArgsLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCanonicalizeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFetchTextLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFileExistsLines"))) (EListLit (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPathEntryExistsLines"))) (EListLit (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioFsyncLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioGetEnvLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioIsSymlinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioSetFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioMakeTempDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadLinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCreateSymlinkLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioSetModifiedTimeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioListDirLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioCreatePrivateEntryLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioMakeDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushGrantLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushGrantMoreLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushPathLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioPushPathMoreLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadExactlyLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadLineLines"))) (EListLit (ELit (LString "C_Some"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRefusedPanicLines"))) (EListLit (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRemoveDirLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRemoveFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRenameLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioResultLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioRuntimeLines"))) (EListLit (ELit (LString "boxint"))))
(DFunDef false "helperTypes" ((PLit (LString "ioStatFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "C_Tup4")) (ELit (LString "float")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "ioStrRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioWriteFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioWriteFileModeLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "jsffiArrayLines"))) (EListLit (ELit (LString "arr"))))
(DFunDef false "helperTypes" ((PLit (LString "jsffiResultStrLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "osEntropyLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "ioReadAllBytesLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "randomFloatRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "copyFileLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "T_Result")) (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "readFileBytesLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "stderrRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strCodecRuntimeLines"))) (EListLit (ELit (LString "arr")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strConcatRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strJoinRuntimeLines"))) (EListLit (ELit (LString "C_Cons")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strLeafRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strReverseRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strSearchRuntimeLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strSliceAtRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "strToIntRuntimeLines"))) (EListLit (ELit (LString "C_Some")) (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "utf8LossyRuntimeLines"))) (EListLit (ELit (LString "str")) (ELit (LString "u8arr"))))
(DFunDef false "helperTypes" ((PLit (LString "valueAddRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueCmpNumRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueDivRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueEqRuntimeLines"))) (EListLit (ELit (LString "boxint")) (ELit (LString "float")) (ELit (LString "str"))))
(DFunDef false "helperTypes" ((PLit (LString "valueModRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueMulRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "valueSubRuntimeLines"))) (EListLit (ELit (LString "float"))))
(DFunDef false "helperTypes" ((PLit (LString "writeFileBytesLines"))) (EListLit (ELit (LString "C_Err")) (ELit (LString "C_Ok")) (ELit (LString "arr")) (ELit (LString "str"))))
(DFunDef false "helperTypes" (PWild) (EListLit))
(DTypeSig false "closeHelpers" (TyFun (TyCon "Bool") (TyFun (TyCon "HelperAcc") (TyCon "HelperAcc"))))
(DFunDef false "closeHelpers" ((PVar "wide") (PVar "acc")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "h")) (EApp (EApp (EVar "needMany") (EVar "a")) (EApp (EApp (EVar "helperDependencies") (EVar "wide")) (EVar "h"))))) (EVar "acc")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omKeys") (EFieldAccess (EVar "next") "helpers")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))) (EVar "next") (EApp (EApp (EVar "closeHelpers") (EVar "wide")) (EVar "next"))))))
(DTypeSig false "physicalImports" (TyFun (TyCon "HelperAcc") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "JsImport")) (TyApp (TyCon "List") (TyCon "PlannedImport"))))))
(DFunDef false "physicalImports" ((PVar "acc") (PVar "sourceKeys") (PVar "js")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "sourceKeys") (EApp (EApp (EDictApp "flatMap") (EVar "helperHostKeys")) (EApp (EVar "omKeys") (EFieldAccess (EVar "acc") "helpers"))))) (EVar "omEmpty")))) (DoLet false false (PVar "first") (EBinOp "++" (EListLit (ELit (LString "mdk_write_byte"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_float_fmt"))) (EVar "keys")) (EListLit (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte"))) (EListLit)))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "k")) (EListLit (ELit (LString "mdk_write_byte")) (ELit (LString "mdk_float_fmt")) (ELit (LString "mdk_float_fmt_byte")) (ELit (LString "mdk_write_err_byte"))))))) (EVar "keys"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "plannedEnv")) (EBinOp "++" (EVar "first") (EVar "rest"))) (EApp (EApp (EMethodRef "map") (EVar "plannedJs")) (EVar "js"))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "mdk_write_err_byte"))) (EVar "keys")) (EListLit (EApp (EVar "plannedEnv") (ELit (LString "mdk_write_err_byte")))) (EListLit))))))
(DTypeSig false "plannedEnv" (TyFun (TyCon "String") (TyCon "PlannedImport")))
(DFunDef false "plannedEnv" ((PVar "key")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "result")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "None"))) (EApp (EVar "hostImportAbiOf") (EVar "key")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "env"))) (fa "field" (EVar "key")) (fa "watSymbol" (EVar "key")) (fa "signature" (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result"))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "plannedJs" (TyFun (TyCon "JsImport") (TyCon "PlannedImport")))
(DFunDef false "plannedJs" ((PVar "imp")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "jsWireParam")) (EFieldAccess (EVar "imp") "params")))) (DoExpr (ERecordCreate "PlannedImport" ((fa "namespace" (ELit (LString "jsffi"))) (fa "field" (EApp (EVar "jsImportField") (EVar "imp"))) (fa "watSymbol" (EApp (EVar "WN.wasmName") (EApp (EVar "WN.WJSImport") (EFieldAccess (EVar "imp") "medakaName")))) (fa "signature" (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "params")) (EApp (EVar "jsWireResult") (EFieldAccess (EVar "imp") "result")))) (fa "parameterCount" (EApp (EVar "listLen") (EVar "params"))))))))
(DTypeSig false "wireSignature" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "wireSignature" ((PVar "params") (PVar "result")) (EBinOp "++" (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ")"))))) (EVar "params"))) (EMatch (EVar "result") (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ")")))) (arm (PCon "None") () (ELit (LString ""))))))
(DTypeSig true "jsImportField" (TyFun (TyCon "JsImport") (TyCon "String")))
(DFunDef false "jsImportField" ((PVar "imp")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "jsName"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EFieldAccess (EVar "imp") "params")))) (ELit (LString "->"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "imp") "result"))) (ELit (LString ""))))
(DTypeSig true "hostImportSigOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "hostImportSigOf" ((PVar "key")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "params") (PVar "result"))) (EApp (EApp (EVar "wireSignature") (EVar "params")) (EVar "result")))) (EApp (EVar "hostImportAbiOf") (EVar "key"))))
(DTypeSig false "hostImportAbiOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_words"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32")) (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_err_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fmt_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exit"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_wall_time_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_monotonic_sec"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sleep_ms"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fetch_text"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cbrt"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_exp"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_log10"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_asin"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_acos"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_sinh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_cosh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_tanh"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_pow"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_atan2"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_hypot"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_path_entry_exists"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_get_env"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_line"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_all"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_exactly"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_os_entropy"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rng_seed"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_executable_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_args_count"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_len"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_arg_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_len"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_result_word"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_commit"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_fixed_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_float_sig_byte"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_str_to_float_ok"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_reset"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_grant_push"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EVar "None"))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_canonicalize_path"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_append_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_private_entry"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_remove_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_fsync"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_write_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_is_symlink"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_file_mode"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_make_temp_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_read_link"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_create_symlink"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_set_modified_time"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "f64"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_rename"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_list_dir"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_file"))) (EApp (EVar "Some") (ETuple (EListLit) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_stat_field"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "f64"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_enter"))) (EApp (EVar "Some") (ETuple (EListLit (ELit (LString "i32")) (ELit (LString "i32"))) (EApp (EVar "Some") (ELit (LString "i32"))))))
(DFunDef false "hostImportAbiOf" ((PLit (LString "mdk_file_bound_exit"))) (EApp (EVar "Some") (ETuple (EListLit) (EVar "None"))))
(DFunDef false "hostImportAbiOf" (PWild) (EVar "None"))
(DTypeSig true "jsWireParam" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireParam" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireParam" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireResult" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireResult" ((PLit (LString "Unit"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PLit (LString "String"))) (ELit (LString "")))
(DFunDef false "jsWireResult" ((PVar "head")) (EBinOp "++" (EBinOp "++" (ELit (LString " (result ")) (EApp (EVar "$core.display") (EApp (EVar "jsWireTy") (EVar "head")))) (ELit (LString ")"))))
(DTypeSig true "jsWireTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "jsWireTy" ((PLit (LString "Int"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "U64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "I64"))) (ELit (LString "i64")))
(DFunDef false "jsWireTy" ((PLit (LString "Float"))) (ELit (LString "f64")))
(DFunDef false "jsWireTy" (PWild) (ELit (LString "i32")))
(DTypeSig true "validateWasmDemand" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "WasmDemandInputs") (TyFun (TyCon "CProgram") (TyFun (TyCon "ExternRequirements") (TyFun (TyCon "WasmDemandPlan") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "validateWasmDemand" ((PVar "constructors") (PVar "inputs") (PVar "cp") (PVar "requirements") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EApp (EApp (EApp (EVar "planWasmDemand") (EVar "constructors")) (EVar "inputs")) (EVar "cp")) (EVar "requirements"))) (DoLet false false (PVar "actualTypes") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "actual") "representationTypes")) (EVar "omEmpty"))) (DoLet false false (PVar "expectedKeys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "expected") "imports"))) (DoLet false false (PVar "actualKeys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "namespace"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "field"))) (ELit (LString ""))))) (EFieldAccess (EVar "actual") "imports"))) (DoLet false false (PVar "expectedSet") (EApp (EApp (EVar "omFromNames") (EVar "expectedKeys")) (EVar "omEmpty"))) (DoLet false false (PVar "actualSet") (EApp (EApp (EVar "omFromNames") (EVar "actualKeys")) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp "/=" (EApp (EVar "omKeys") (EFieldAccess (EVar "expected") "fnValues")) (EApp (EVar "omKeys") (EFieldAccess (EVar "actual") "fnValues"))) (EListLit (ELit (LString "wasm-function-value-demand-mismatch"))) (EListLit)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "useRef") (EFieldAccess (EVar "actual") "useRef")) (EBinOp "/=" (EFieldAccess (EVar "expected") "useClos") (EFieldAccess (EVar "actual") "useClos"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "stringOps") (EFieldAccess (EVar "actual") "stringOps"))) (EListLit (ELit (LString "wasm-mode-mismatch"))) (EListLit))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "sourceDemand") (EFieldAccess (EVar "actual") "sourceDemand")) (EBinOp "/=" (EFieldAccess (EVar "expected") "representation") (EFieldAccess (EVar "actual") "representation"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "intHelpers") (EFieldAccess (EVar "actual") "intHelpers"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "siteRuntime") (EFieldAccess (EVar "actual") "siteRuntime"))) (EBinOp "/=" (EFieldAccess (EVar "expected") "nonexhaustiveRuntime") (EFieldAccess (EVar "actual") "nonexhaustiveRuntime"))) (EListLit (ELit (LString "missing-wasm-helper-prerequisite: physical branches"))) (EListLit))) (EIf (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "expected") "censusHelpers") (EFieldAccess (EVar "actual") "censusHelpers")) (EBinOp "/=" (EFieldAccess (EVar "expected") "censusIntHelpers") (EFieldAccess (EVar "actual") "censusIntHelpers"))) (EListLit (ELit (LString "wasm-census-demand-mismatch"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "actualTypes")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-type-prerequisite: ")) (EVar "name")))))) (EFieldAccess (EVar "expected") "representationTypes"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "representationTypes") (EFieldAccess (EVar "actual") "representationTypes")) (EListLit) (EListLit (ELit (LString "wasm-representation-types-mismatch"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "h")) (EIf (EApp (EApp (EVar "contains") (EVar "h")) (EFieldAccess (EVar "actual") "helpers")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-helper-prerequisite: ")) (EVar "h")))))) (EFieldAccess (EVar "expected") "helpers"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "helpers") (EFieldAccess (EVar "actual") "helpers")) (EListLit) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "h")) (EApp (EApp (EVar "contains") (EVar "h")) (EFieldAccess (EVar "actual") "helpers")))) (EFieldAccess (EVar "expected") "helpers")) (EListLit (ELit (LString "unexpected-wasm-helper"))) (EListLit)))) (EIf (EBinOp "/=" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "expected") "catalogFamilies")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "family"))) (ETuple (EVar "key") (EApp (EVar "wasmFamilyTag") (EVar "family"))))) (EFieldAccess (EVar "actual") "catalogFamilies"))) (EListLit (ELit (LString "wasm-catalog-disposition-mismatch"))) (EListLit))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "actualSet")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "missing-wasm-host-key: ")) (EVar "key")))))) (EVar "expectedKeys"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "expectedSet")) (EListLit) (EListLit (EBinOp "++" (ELit (LString "unexpected-wasm-host-key: ")) (EVar "key")))))) (EVar "actualKeys"))) (EIf (EBinOp "==" (EFieldAccess (EVar "expected") "imports") (EFieldAccess (EVar "actual") "imports")) (EListLit) (EListLit (ELit (LString "wasm-import-order"))))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "expected") "sourceHostKeys") (EFieldAccess (EVar "actual") "sourceHostKeys")) (EBinOp "==" (EFieldAccess (EVar "expected") "jsImports") (EFieldAccess (EVar "actual") "jsImports"))) (EListLit) (EListLit (ELit (LString "wasm-source-demand-mismatch"))))))))
(DTypeSig false "ctorToFloatIdxs" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorToFloatIdxs" ((PTuple (PVar "ctor") (PVar "typeNames"))) (ETuple (EVar "ctor") (EApp (EApp (EVar "floatFieldIndices") (EVar "typeNames")) (ELit (LInt 0)))))
(DTypeSig false "floatFieldIndices" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "floatFieldIndices" ((PList) PWild) (EListLit))
(DFunDef false "floatFieldIndices" ((PCons (PLit (LString "Float")) (PVar "rest")) (PVar "i")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DFunDef false "floatFieldIndices" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "floatFieldIndices") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))
(DTypeSig true "ctorFloatFieldIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ctorFloatFieldIndex" ((PVar "fields")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (EVar "ctorToFloatIdxs")) (EVar "fields")))) (EVar "omEmpty")))
(DTypeSig true "exprHasFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "exprHasFallthrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasFallthrough")) (EVar "args"))))
(DFunDef false "exprHasFallthrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "c")) (EApp (EVar "exprHasFallthrough") (EVar "t"))) (EApp (EVar "exprHasFallthrough") (EVar "f"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "e1")) (EApp (EVar "exprHasFallthrough") (EVar "e2"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "exprHasFallthrough") (EVar "body")))
(DFunDef false "exprHasFallthrough" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "exprHasFallthrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasFallthrough")) (EVar "stmts")))
(DFunDef false "exprHasFallthrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "scrut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))))
(DFunDef false "exprHasFallthrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasFallthrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
