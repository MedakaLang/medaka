# META
source_lines=207
stages=DESUGAR,MARK
# SOURCE
-- The entries a program's impls and inherited defaults install under each method
-- name, and the positions a method may dispatch at.

import eval.dict_params.{leadingImplDictPats}
import eval.dispatch.{oneOrMulti}
import eval.expr.{eval}
import eval.value.{Value(..), EvalEnv}
import frontend.ast.{
  unplaced, implMethodName, noBinderId, Ty, Pat(..), FunClause(..), Expr,
  IfaceMethod(..), MethodDefault(..), ImplMethod(..), Decl(..), TyConOrigin,
  ifaceIdentity, ifaceIdMatches, defaultReceiverDict, paramCandidates
}
import list.{drop, take}
import support.util.{dedup, noneHeadTag}
import types.dispatch_keys.{MethodPositions(..), headTyconHead, tyvarsInArgs}
import types.disposition.{DispositionTable, inheritorsOf}
import types.expr_loc.{noTrapLoc}
import types.route_key.{implRouteKeyWord, ifaceWordOf}

-- The argument positions a method may be dispatched at.  Dispatch on an argument's tag
-- is admissible only where the interface's parameter occurs in the method's type
-- (docs/spec/DICT-SEMANTICS.md §5), so the answer belongs to one interface, and two
-- interfaces of one spelling may differ in it.
--
-- The row is found by the interface's identity.  A row or a query without an identity
-- is matched by spelling, which is what a driver that stamps no origins relies on.  The
-- spelling search also runs when a query has an identity that no row matches, and would
-- then answer for another interface of that name.  So every row of an interface that
-- has an identity must carry it.
--
-- With no row of either kind the answer is `[0]`.
lookupPositions : String -> String -> String -> List MethodPositions -> List Int
lookupPositions ifaceId iface mname tbl = match positionsById ifaceId mname tbl
  Some p => p
  None => positionsByName iface mname tbl

positionsById : String -> String -> List MethodPositions -> Option (List Int)
positionsById ifaceId mname xs0 = go xs0
  where
    go [] = None
    go (row :: rest)
      | ifaceIdMatches ifaceId row.ifaceId && mname == row.method =
        Some row.positions
      | otherwise = go rest

positionsByName : String -> String -> List MethodPositions -> List Int
positionsByName iface mname table = go table
  where
    go [] = [0]
    go (row :: rest)
      | iface == row.iface && mname == row.method = row.positions
      | otherwise = go rest

-- A no-param impl/default body is a VThunk, evaluated at each occurrence as a
-- function of its dictionary.
implMethodValue : EvalEnv (Value e) -> List Pat -> Expr -> Value e
implMethodValue env [] body = VThunk (_ => eval env body)
implMethodValue env pats body = VClosure env pats body noTrapLoc

-- An entry for each impl method and default of a declaration: the method's name, a
-- specificity score and the tagged value.  [dispositions] is the elaboration's table,
-- `None` for an untyped program.  `lowerDeclImpl` (ir/core_ir_lower.mdk) reads the same
-- declarations for Core IR, and the two must agree.
export
declImplEntries : Option DispositionTable ->
  EvalEnv (Value e) ->
  List MethodPositions ->
  Decl ->
  List (String, (Int, Value e))
declImplEntries dispositions env disp decl0 = go decl0
  where
    go (DAttrib _ d) = go d
    go (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, methods, ... }) =
      map
        (implMethodEntry env disp o ifaceName typeArgs)
        (flatMap orMethod methods)
    -- An interface installs one entry for each default per instance the disposition
    -- table says inherits it, all sharing one value closed over the INTERFACE module's
    -- env (the body's names resolve there), each tagged with the instance's head and
    -- key, so it is dispatched exactly like the instance's own methods and nothing
    -- chooses a default.
    -- The interface word comes straight off `ifaceOrigin` (resolve stamps it in
    -- `elaborateModules`' preamble, the seam `run` and the separate emitter
    -- BUILD process share), the spelling the table's producer keys the slot by.
    go (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
      match dispositions
        Some dt =>
          flatMap (inheritedDefaultEntries env disp dt o ifaceName) methods
        None => []
    -- An interface under untyped eval has no elaboration, so no instance identity to
    -- specialize for; an impl inheriting another module's default has no body for it
    -- here (the same limit the untyped Core-IR probes have).
    go _ = []

-- An impl method clause whose parameters hold or-patterns, once per candidate
-- (`orClauses`).
orMethod : ImplMethod -> List ImplMethod
orMethod (ImplMethod mname pats body) =
  map (ps => ImplMethod mname ps body) (paramCandidates pats)

implMethodEntry : EvalEnv (Value e) ->
  List MethodPositions ->
  TyConOrigin ->
  String ->
  List Ty ->
  ImplMethod ->
  (String, (Int, Value e))
implMethodEntry env disp o ifaceName typeArgs (ImplMethod mname pats body) =
  let tag = optionOr noneHeadTag (headTyconHead typeArgs)
  let key = implRouteKeyWord o ifaceName typeArgs None
  let positions =
    lookupPositions (ifaceIdentity o ifaceName) ifaceName mname disp
  let inner = implMethodValue env pats body
  (mname, (tyvarsInArgs typeArgs, VTypedImpl tag key positions 0 inner))

-- Each inheriting instance's entry for a default: the interface's one shared value,
-- filed under the instance's tag and word.  It takes its method-level dictionaries
-- and then its receiver -- the dictionary that selected the entry
-- (`applyMethodDicts`) -- so a sibling or superclass call inside the body reads the
-- caller's dictionary, never one rebuilt for the instance.
inheritedDefaultEntries : EvalEnv (Value e) ->
  List MethodPositions ->
  DispositionTable ->
  TyConOrigin ->
  String ->
  IfaceMethod ->
  List (String, (Int, Value e))
inheritedDefaultEntries env disp dt o ifaceName (IfaceMethod mname _ (Some (MethodDefault clauses)) _) =
  let positions =
    lookupPositions (ifaceIdentity o ifaceName) ifaceName mname disp
  flatMap
    (c => match c
      FunClause pats body =>
        let shared = sharedDefaultValue env pats body mname
        map
          (shape => (
            mname,
            (
              tyvarsInArgs shape.isTys,
              VTypedImpl
                (optionOr noneHeadTag (headTyconHead shape.isTys))
                shape.isWord
                positions
                0
                shared,
            ),
          ))
          (inheritorsOf (ifaceWordOf o ifaceName) mname dt))
    clauses
inheritedDefaultEntries _ _ _ _ _ _ = []

-- The interface's one value for a default, shared by every inheritor: its
-- method-level dictionaries, then its receiver (`defaultReceiverDict`), then its own
-- value patterns.
sharedDefaultValue : EvalEnv (Value e) -> List Pat -> Expr -> String -> Value e
sharedDefaultValue env pats body mname =
  let nMethod = leadingImplDictPats pats
  let receiver = PVar (defaultReceiverDict mname) unplaced noBinderId
  implMethodValue
    env
    (take nMethod pats ++ [receiver] ++ drop nMethod pats)
    body

-- One dispatcher for each method name, its candidates in order of specificity (fewest
-- type variables first).
export
coalesceImpls : List (String, (Int, Value e)) -> List (String, Value e)
coalesceImpls scored =
  map (n => (n, coalesceOne n scored)) (dedup (map fst scored))

coalesceOne : String -> List (String, (Int, Value e)) -> Value e
coalesceOne name scored =
  oneOrMulti (map snd (sortByScore (selectByName name scored)))

selectByName : String -> List (String, (Int, Value e)) -> List (Int, Value e)
selectByName name scored = map snd (filter (e => fst e == name) scored)

sortByScore : List (Int, Value e) -> List (Int, Value e)
sortByScore xs = sortGo xs []

sortGo : List (Int, Value e) -> List (Int, Value e) -> List (Int, Value e)
sortGo xs acc = fold (sorted x => insertScore x sorted) acc xs

insertScore : (Int, Value e) -> List (Int, Value e) -> List (Int, Value e)
insertScore x [] = [x]
insertScore x (y :: ys)
  | fst y <= fst x = y :: insertScore x ys
  | otherwise = x :: y :: ys

export
implMethodNames : List Decl -> List String
implMethodNames prog = dedup (flatMap implDeclNames prog)

implDeclNames : Decl -> List String
implDeclNames (DAttrib _ d) = implDeclNames d
implDeclNames (DImpl { methods, ... }) = map implMethodName methods
-- A default method's name needs its cell even when no impl supplies it, because
-- every inheriting instance's entry installs under it
-- (`inheritedDefaultEntries`); `evalModulesWith`/`cevalModules` both allocate
-- the shared global cells from this; constant installation rejects a name without an
-- allocated cell, so the two halves cannot be split.
implDeclNames (DInterface { methods, ... }) = flatMap defaultNamesOf methods
implDeclNames _ = []

defaultNamesOf : IfaceMethod -> List String
defaultNamesOf (IfaceMethod n _ (Some _) _) = [n]
defaultNamesOf (IfaceMethod _ _ None _) = []
# DESUGAR
(DUse false (UseGroup ("eval" "dict_params") ((mem "leadingImplDictPats" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "oneOrMulti" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "eval" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "implMethodName" false) (mem "noBinderId" false) (mem "Ty" false) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" false) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "Decl" true) (mem "TyConOrigin" false) (mem "ifaceIdentity" false) (mem "ifaceIdMatches" false) (mem "defaultReceiverDict" false) (mem "paramCandidates" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "noneHeadTag" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" true) (mem "headTyconHead" false) (mem "tyvarsInArgs" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DTypeSig false "lookupPositions" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "lookupPositions" ((PVar "ifaceId") (PVar "iface") (PVar "mname") (PVar "tbl")) (EMatch (EApp (EApp (EApp (EVar "positionsById") (EVar "ifaceId")) (EVar "mname")) (EVar "tbl")) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "positionsByName") (EVar "iface")) (EVar "mname")) (EVar "tbl")))))
(DTypeSig false "positionsById" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "positionsById" ((PVar "ifaceId") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "ifaceIdMatches") (EVar "ifaceId")) (EFieldAccess (EVar "row") "ifaceId")) (EBinOp "==" (EVar "mname") (EFieldAccess (EVar "row") "method"))) (EApp (EVar "Some") (EFieldAccess (EVar "row") "positions")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "positionsByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "positionsByName" ((PVar "iface") (PVar "mname") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ELit (LInt 0)))) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "iface")) (EBinOp "==" (EVar "mname") (EFieldAccess (EVar "row") "method"))) (EFieldAccess (EVar "row") "positions") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table"))))
(DTypeSig false "implMethodValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "implMethodValue" ((PVar "env") (PList) (PVar "body")) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))))
(DFunDef false "implMethodValue" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "noTrapLoc")))
(DTypeSig true "declImplEntries" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "declImplEntries" ((PVar "dispositions") (PVar "env") (PVar "disp") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "implMethodEntry") (EVar "env")) (EVar "disp")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EApp (EApp (EVar "flatMap") (EVar "orMethod")) (EVar "methods")))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dispositions") (arm (PCon "Some" (PVar "dt")) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EVar "inheritedDefaultEntries") (EVar "env")) (EVar "disp")) (EVar "dt")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "orMethod" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "orMethod" ((PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "map") (ELam ((PVar "ps")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "mname")) (EVar "ps")) (EVar "body")))) (EApp (EVar "paramCandidates") (EVar "pats"))))
(DTypeSig false "implMethodEntry" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "implMethodEntry" ((PVar "env") (PVar "disp") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "lookupPositions") (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname")) (EVar "disp"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "implMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "mname") (ETuple (EApp (EVar "tyvarsInArgs") (EVar "typeArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EVar "inner")))))))
(DTypeSig false "inheritedDefaultEntries" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "inheritedDefaultEntries" ((PVar "env") (PVar "disp") (PVar "dt") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "lookupPositions") (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname")) (EVar "disp"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EApp (EApp (EVar "sharedDefaultValue") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "mname"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (ETuple (EVar "mname") (ETuple (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "positions")) (ELit (LInt 0))) (EVar "shared")))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "mname")) (EVar "dt"))))))))) (EVar "clauses")))))
(DFunDef false "inheritedDefaultEntries" (PWild PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "sharedDefaultValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "sharedDefaultValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "mname")) (EBlock (DoLet false false (PVar "nMethod") (EApp (EVar "leadingImplDictPats") (EVar "pats"))) (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (EVar "unplaced")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EVar "implMethodValue") (EVar "env")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethod")) (EVar "pats")) (EListLit (EVar "receiver"))) (EApp (EApp (EVar "drop") (EVar "nMethod")) (EVar "pats")))) (EVar "body")))))
(DTypeSig true "coalesceImpls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "coalesceImpls" ((PVar "scored")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "coalesceOne") (EVar "n")) (EVar "scored"))))) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "scored")))))
(DTypeSig false "coalesceOne" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "coalesceOne" ((PVar "name") (PVar "scored")) (EApp (EVar "oneOrMulti") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "sortByScore") (EApp (EApp (EVar "selectByName") (EVar "name")) (EVar "scored"))))))
(DTypeSig false "selectByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "selectByName" ((PVar "name") (PVar "scored")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "name")))) (EVar "scored"))))
(DTypeSig false "sortByScore" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "sortByScore" ((PVar "xs")) (EApp (EApp (EVar "sortGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "sortGo" ((PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "sorted") (PVar "x")) (EApp (EApp (EVar "insertScore") (EVar "x")) (EVar "sorted")))) (EVar "acc")) (EVar "xs")))
(DTypeSig false "insertScore" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "insertScore" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertScore" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "fst") (EVar "y")) (EApp (EVar "fst") (EVar "x"))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "insertScore") (EVar "x")) (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "implMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodNames" ((PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "implDeclNames")) (EVar "prog"))))
(DTypeSig false "implDeclNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implDeclNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclNames") (EVar "d")))
(DFunDef false "implDeclNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "implDeclNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "defaultNamesOf")) (EVar "methods")))
(DFunDef false "implDeclNames" (PWild) (EListLit))
(DTypeSig false "defaultNamesOf" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "defaultNamesOf" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) PWild)) (EListLit (EVar "n")))
(DFunDef false "defaultNamesOf" ((PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
# MARK
(DUse false (UseGroup ("eval" "dict_params") ((mem "leadingImplDictPats" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "oneOrMulti" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "eval" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "implMethodName" false) (mem "noBinderId" false) (mem "Ty" false) (mem "Pat" true) (mem "FunClause" true) (mem "Expr" false) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "Decl" true) (mem "TyConOrigin" false) (mem "ifaceIdentity" false) (mem "ifaceIdMatches" false) (mem "defaultReceiverDict" false) (mem "paramCandidates" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "noneHeadTag" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" true) (mem "headTyconHead" false) (mem "tyvarsInArgs" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DTypeSig false "lookupPositions" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "lookupPositions" ((PVar "ifaceId") (PVar "iface") (PVar "mname") (PVar "tbl")) (EMatch (EApp (EApp (EApp (EVar "positionsById") (EVar "ifaceId")) (EVar "mname")) (EVar "tbl")) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "positionsByName") (EVar "iface")) (EVar "mname")) (EVar "tbl")))))
(DTypeSig false "positionsById" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "positionsById" ((PVar "ifaceId") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "ifaceIdMatches") (EVar "ifaceId")) (EFieldAccess (EVar "row") "ifaceId")) (EBinOp "==" (EVar "mname") (EFieldAccess (EVar "row") "method"))) (EApp (EVar "Some") (EFieldAccess (EVar "row") "positions")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "positionsByName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "positionsByName" ((PVar "iface") (PVar "mname") (PVar "table")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (ELit (LInt 0)))) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "iface")) (EBinOp "==" (EVar "mname") (EFieldAccess (EVar "row") "method"))) (EFieldAccess (EVar "row") "positions") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table"))))
(DTypeSig false "implMethodValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "implMethodValue" ((PVar "env") (PList) (PVar "body")) (EApp (EVar "VThunk") (ELam (PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")))))
(DFunDef false "implMethodValue" ((PVar "env") (PVar "pats") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "noTrapLoc")))
(DTypeSig true "declImplEntries" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "declImplEntries" ((PVar "dispositions") (PVar "env") (PVar "disp") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "implMethodEntry") (EVar "env")) (EVar "disp")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EApp (EApp (EDictApp "flatMap") (EVar "orMethod")) (EVar "methods")))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dispositions") (arm (PCon "Some" (PVar "dt")) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EVar "inheritedDefaultEntries") (EVar "env")) (EVar "disp")) (EVar "dt")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "orMethod" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "ImplMethod"))))
(DFunDef false "orMethod" ((PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ps")) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "mname")) (EVar "ps")) (EVar "body")))) (EApp (EVar "paramCandidates") (EVar "pats"))))
(DTypeSig false "implMethodEntry" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "implMethodEntry" ((PVar "env") (PVar "disp") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "lookupPositions") (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname")) (EVar "disp"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "implMethodValue") (EVar "env")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "mname") (ETuple (EApp (EVar "tyvarsInArgs") (EVar "typeArgs")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EVar "tag")) (EVar "key")) (EVar "positions")) (ELit (LInt 0))) (EVar "inner")))))))
(DTypeSig false "inheritedDefaultEntries" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "MethodPositions")) (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))))))))
(DFunDef false "inheritedDefaultEntries" ((PVar "env") (PVar "disp") (PVar "dt") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "lookupPositions") (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname")) (EVar "disp"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EApp (EApp (EVar "sharedDefaultValue") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "mname"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (ETuple (EVar "mname") (ETuple (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys")) (EApp (EApp (EApp (EApp (EApp (EVar "VTypedImpl") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "positions")) (ELit (LInt 0))) (EVar "shared")))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "mname")) (EVar "dt"))))))))) (EVar "clauses")))))
(DFunDef false "inheritedDefaultEntries" (PWild PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "sharedDefaultValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "sharedDefaultValue" ((PVar "env") (PVar "pats") (PVar "body") (PVar "mname")) (EBlock (DoLet false false (PVar "nMethod") (EApp (EVar "leadingImplDictPats") (EVar "pats"))) (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (EVar "unplaced")) (EVar "noBinderId"))) (DoExpr (EApp (EApp (EApp (EVar "implMethodValue") (EVar "env")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethod")) (EVar "pats")) (EListLit (EVar "receiver"))) (EApp (EApp (EVar "drop") (EVar "nMethod")) (EVar "pats")))) (EVar "body")))))
(DTypeSig true "coalesceImpls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "coalesceImpls" ((PVar "scored")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "coalesceOne") (EVar "n")) (EVar "scored"))))) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "scored")))))
(DTypeSig false "coalesceOne" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "coalesceOne" ((PVar "name") (PVar "scored")) (EApp (EVar "oneOrMulti") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "sortByScore") (EApp (EApp (EVar "selectByName") (EVar "name")) (EVar "scored"))))))
(DTypeSig false "selectByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "selectByName" ((PVar "name") (PVar "scored")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "name")))) (EVar "scored"))))
(DTypeSig false "sortByScore" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "sortByScore" ((PVar "xs")) (EApp (EApp (EVar "sortGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "sortGo" ((PVar "xs") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "sorted") (PVar "x")) (EApp (EApp (EVar "insertScore") (EVar "x")) (EVar "sorted")))) (EVar "acc")) (EVar "xs")))
(DTypeSig false "insertScore" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "insertScore" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertScore" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "fst") (EVar "y")) (EApp (EVar "fst") (EVar "x"))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "insertScore") (EVar "x")) (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "implMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodNames" ((PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "implDeclNames")) (EVar "prog"))))
(DTypeSig false "implDeclNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implDeclNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclNames") (EVar "d")))
(DFunDef false "implDeclNames" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "implDeclNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "defaultNamesOf")) (EVar "methods")))
(DFunDef false "implDeclNames" (PWild) (EListLit))
(DTypeSig false "defaultNamesOf" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "defaultNamesOf" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" PWild) PWild)) (EListLit (EVar "n")))
(DFunDef false "defaultNamesOf" ((PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
