# META
source_lines=125
stages=DESUGAR,MARK
# SOURCE
-- Matching a value against a pattern, and the names the match binds.

import eval.constructors.{namedCtorFields}
import eval.value.{Value(..)}
import frontend.ast.{Lit(..), Pat(..), RecPatField(..), patBindings}
import list.{findMap}
import support.util.{lookupAssoc}

export
matchPat : Pat -> Value e -> Option (List (String, Value e))
matchPat (PVar x _ _) v = Some [(x, v)]
matchPat PWild _ = Some []
matchPat (PLit (LInt n)) (VInt m) = if n == m then Some [] else None
matchPat (PLit (LFloat f)) (VFloat g) = if f == g then Some [] else None
matchPat (PLit (LString s)) (VString t) = if s == t then Some [] else None
matchPat (PLit (LChar c)) (VChar d) = if c == d then Some [] else None
matchPat (PLit (LByte n)) (VInt m) = if n == m then Some [] else None
matchPat (PLit (LBool b)) (VBool c) = if b == c then Some [] else None
matchPat (PLit LUnit) VUnit = Some []
matchPat (PCon "True" _ []) (VBool True) = Some []
matchPat (PCon "False" _ []) (VBool False) = Some []
matchPat (PCon name _ pats) (VCon name2 vals)
  | name == name2 = matchPats pats vals
  | otherwise = None
matchPat (PCons h t) (VList (x :: xs)) = matchCons h t x xs
matchPat (PCons _ _) (VList []) = None
matchPat (PTuple pats) (VTuple vals) = matchPats pats vals
-- Match both spines together: an empty-list test must not scan the value.
matchPat (PList pats) (VList vals) = matchPats pats vals
matchPat (PAs x _ _ p) v = matchAs x p v
-- A record pattern selects by constructor first: another constructor of the type may
-- declare the same labels.
matchPat (PRec ctor _ fields _) (VRecord ctor2 recFields)
  | ctor == ctor2 = matchRecFields fields recFields
  | otherwise = None
matchPat (PRec ctor _ fields _) (VCon ctor2 vals)
  | ctor == ctor2 = do
    recFields <- namedCtorFields ctor vals
    matchRecFields fields recFields
  | otherwise = None
matchPat (PRng (LInt lo) (LInt hi) incl) (VInt v)
  | inIntRange v lo hi incl = Some []
matchPat (PRng (LChar lo) (LChar hi) incl) (VChar c)
  | inCharRange c lo hi incl = Some []
matchPat (PRng (LByte lo) (LByte hi) incl) (VInt v)
  | inIntRange v lo hi incl = Some []
-- The first alternative that matches.  Its bindings stand in the order the or-pattern
-- binds them, its first alternative's, which the slots `annotate` numbers follow.
matchPat (POr alts) v =
  map (orderBinds (patBindings (POr alts))) (findMap (a => matchPat a v) alts)
matchPat (PAnn p _ | PLoc _ p) v = matchPat p v
matchPat _ _ = None

orderBinds : List String -> List (String, Value e) -> List (String, Value e)
orderBinds names binds =
  flatMap
    (x => match lookupAssoc x binds
      Some v => [(x, v)]
      None => [])
    names

inIntRange : Int -> Int -> Int -> Bool -> Bool
inIntRange v lo hi incl = v >= lo && (if incl then v <= hi else v < hi)

inCharRange : String -> String -> String -> Bool -> Bool
inCharRange c lo hi incl = stringCompare c lo /= Lt && charUpper c hi incl

charUpper : String -> String -> Bool -> Bool
charUpper c hi True = stringCompare c hi /= Gt
charUpper c hi False = stringCompare c hi == Lt

matchRecFields : List RecPatField ->
  List (String, Value e) ->
  Option (List (String, Value e))
matchRecFields [] _ = Some []
-- Bound: runs once per field of every record pattern, mutually recursive with
-- `matchRecField` through `map`; the `do` form allocated a closure per field and
-- measurably slowed record patterns in `medaka run`.
-- lint-disable-next-line rule-passthrough-arm
matchRecFields ((RecPatField f _ _ mp) :: rest) fs = match lookupAssoc f fs
  None => None
  Some v => matchRecField f mp v rest fs

matchRecField : String ->
  Option Pat ->
  Value e ->
  List RecPatField ->
  List (String, Value e) ->
  Option (List (String, Value e))
matchRecField fname None v rest recFields =
  map ((fname, v) :: _) (matchRecFields rest recFields)
-- Bound: runs once per labelled field of every record pattern, a recursion through
-- `map` that is not a tail call; the `do` form allocated a closure per field and
-- measurably slowed record patterns in `medaka run`.
-- lint-disable-next-line rule-passthrough-arm
matchRecField _ (Some q) v rest recFields = match matchPat q v
  None => None
  Some b => map (b ++ _) (matchRecFields rest recFields)

matchCons : Pat ->
  Pat ->
  Value e ->
  List (Value e) ->
  Option (List (String, Value e))
-- Bound: runs once per cons cell of every list pattern, a recursion through `map` that is
-- not a tail call; the `do` form allocated a closure per cell and measurably slowed
-- list recursion in `medaka run`.
-- lint-disable-next-line rule-passthrough-arm
matchCons h t x xs = match matchPat h x
  None => None
  Some b1 => map (b1 ++ _) (matchPat t (VList xs))

matchAs : String -> Pat -> Value e -> Option (List (String, Value e))
matchAs x p v = map ((x, v) :: _) (matchPat p v)

matchPats : List Pat -> List (Value e) -> Option (List (String, Value e))
matchPats [] [] = Some []
-- Bound: the pattern matcher's list-and-tuple spine, a recursion through `map` that is
-- not a tail call; the `do` form allocated a closure per sub-pattern and measurably
-- slowed tuple and list patterns in `medaka run`.
-- lint-disable-next-line rule-passthrough-arm
matchPats (p :: ps) (v :: vs) = match matchPat p v
  None => None
  Some b => map (b ++ _) (matchPats ps vs)
matchPats _ _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "constructors") ((mem "namedCtorFields" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "patBindings" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DTypeSig true "matchPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchPat" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "v")) (EApp (EVar "Some") (EListLit (ETuple (EVar "x") (EVar "v")))))
(DFunDef false "matchPat" ((PCon "PWild") PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LInt" (PVar "n"))) (PCon "VInt" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LFloat" (PVar "f"))) (PCon "VFloat" (PVar "g"))) (EIf (EBinOp "==" (EVar "f") (EVar "g")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LString" (PVar "s"))) (PCon "VString" (PVar "t"))) (EIf (EBinOp "==" (EVar "s") (EVar "t")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LChar" (PVar "c"))) (PCon "VChar" (PVar "d"))) (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LByte" (PVar "n"))) (PCon "VInt" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LBool" (PVar "b"))) (PCon "VBool" (PVar "c"))) (EIf (EBinOp "==" (EVar "b") (EVar "c")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LUnit")) (PCon "VUnit")) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PLit (LString "True")) PWild (PList)) (PCon "VBool" (PCon "True"))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PLit (LString "False")) PWild (PList)) (PCon "VBool" (PCon "False"))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PVar "name") PWild (PVar "pats")) (PCon "VCon" (PVar "name2") (PVar "vals"))) (EIf (EBinOp "==" (EVar "name") (EVar "name2")) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PCons" (PVar "h") (PVar "t")) (PCon "VList" (PCons (PVar "x") (PVar "xs")))) (EApp (EApp (EApp (EApp (EVar "matchCons") (EVar "h")) (EVar "t")) (EVar "x")) (EVar "xs")))
(DFunDef false "matchPat" ((PCon "PCons" PWild PWild) (PCon "VList" (PList))) (EVar "None"))
(DFunDef false "matchPat" ((PCon "PTuple" (PVar "pats")) (PCon "VTuple" (PVar "vals"))) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")))
(DFunDef false "matchPat" ((PCon "PList" (PVar "pats")) (PCon "VList" (PVar "vals"))) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")))
(DFunDef false "matchPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "p")) (PVar "v")) (EApp (EApp (EApp (EVar "matchAs") (EVar "x")) (EVar "p")) (EVar "v")))
(DFunDef false "matchPat" ((PCon "PRec" (PVar "ctor") PWild (PVar "fields") PWild) (PCon "VRecord" (PVar "ctor2") (PVar "recFields"))) (EIf (EBinOp "==" (EVar "ctor") (EVar "ctor2")) (EApp (EApp (EVar "matchRecFields") (EVar "fields")) (EVar "recFields")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PRec" (PVar "ctor") PWild (PVar "fields") PWild) (PCon "VCon" (PVar "ctor2") (PVar "vals"))) (EIf (EBinOp "==" (EVar "ctor") (EVar "ctor2")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "namedCtorFields") (EVar "ctor")) (EVar "vals"))) (ELam ((PVar "recFields")) (EApp (EApp (EVar "matchRecFields") (EVar "fields")) (EVar "recFields")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LInt" (PVar "lo")) (PCon "LInt" (PVar "hi")) (PVar "incl")) (PCon "VInt" (PVar "v"))) (EIf (EApp (EApp (EApp (EApp (EVar "inIntRange") (EVar "v")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LChar" (PVar "lo")) (PCon "LChar" (PVar "hi")) (PVar "incl")) (PCon "VChar" (PVar "c"))) (EIf (EApp (EApp (EApp (EApp (EVar "inCharRange") (EVar "c")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LByte" (PVar "lo")) (PCon "LByte" (PVar "hi")) (PVar "incl")) (PCon "VInt" (PVar "v"))) (EIf (EApp (EApp (EApp (EApp (EVar "inIntRange") (EVar "v")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "POr" (PVar "alts")) (PVar "v")) (EApp (EApp (EVar "map") (EApp (EVar "orderBinds") (EApp (EVar "patBindings") (EApp (EVar "POr") (EVar "alts"))))) (EApp (EApp (EVar "findMap") (ELam ((PVar "a")) (EApp (EApp (EVar "matchPat") (EVar "a")) (EVar "v")))) (EVar "alts"))))
(DFunDef false "matchPat" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "v")) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v")))
(DFunDef false "matchPat" (PWild PWild) (EVar "None"))
(DTypeSig false "orderBinds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "orderBinds" ((PVar "names") (PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EListLit (ETuple (EVar "x") (EVar "v")))) (arm (PCon "None") () (EListLit))))) (EVar "names")))
(DTypeSig false "inIntRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "inIntRange" ((PVar "v") (PVar "lo") (PVar "hi") (PVar "incl")) (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EIf (EVar "incl") (EBinOp "<=" (EVar "v") (EVar "hi")) (EBinOp "<" (EVar "v") (EVar "hi")))))
(DTypeSig false "inCharRange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "inCharRange" ((PVar "c") (PVar "lo") (PVar "hi") (PVar "incl")) (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "lo")) (EVar "Lt")) (EApp (EApp (EApp (EVar "charUpper") (EVar "c")) (EVar "hi")) (EVar "incl"))))
(DTypeSig false "charUpper" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "charUpper" ((PVar "c") (PVar "hi") (PCon "True")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "hi")) (EVar "Gt")))
(DFunDef false "charUpper" ((PVar "c") (PVar "hi") (PCon "False")) (EBinOp "==" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "hi")) (EVar "Lt")))
(DTypeSig false "matchRecFields" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchRecFields" ((PList) PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchRecFields" ((PCons (PCon "RecPatField" (PVar "f") PWild PWild (PVar "mp")) (PVar "rest")) (PVar "fs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "fs")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "matchRecField") (EVar "f")) (EVar "mp")) (EVar "v")) (EVar "rest")) (EVar "fs")))))
(DTypeSig false "matchRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Pat")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "matchRecField" ((PVar "fname") (PCon "None") (PVar "v") (PVar "rest") (PVar "recFields")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "fname") (EVar "v")) (EVar "$sec$s")))) (EApp (EApp (EVar "matchRecFields") (EVar "rest")) (EVar "recFields"))))
(DFunDef false "matchRecField" (PWild (PCon "Some" (PVar "q")) (PVar "v") (PVar "rest") (PVar "recFields")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "q")) (EVar "v")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b") (EVar "$sec$s")))) (EApp (EApp (EVar "matchRecFields") (EVar "rest")) (EVar "recFields"))))))
(DTypeSig false "matchCons" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "matchCons" ((PVar "h") (PVar "t") (PVar "x") (PVar "xs")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "h")) (EVar "x")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b1")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b1") (EVar "$sec$s")))) (EApp (EApp (EVar "matchPat") (EVar "t")) (EApp (EVar "VList") (EVar "xs")))))))
(DTypeSig false "matchAs" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "matchAs" ((PVar "x") (PVar "p") (PVar "v")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "x") (EVar "v")) (EVar "$sec$s")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v"))))
(DTypeSig false "matchPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchPats" ((PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPats" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "v") (PVar "vs"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b") (EVar "$sec$s")))) (EApp (EApp (EVar "matchPats") (EVar "ps")) (EVar "vs"))))))
(DFunDef false "matchPats" (PWild PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "constructors") ((mem "namedCtorFields" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "patBindings" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DTypeSig true "matchPat" (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchPat" ((PCon "PVar" (PVar "x") PWild PWild) (PVar "v")) (EApp (EVar "Some") (EListLit (ETuple (EVar "x") (EVar "v")))))
(DFunDef false "matchPat" ((PCon "PWild") PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LInt" (PVar "n"))) (PCon "VInt" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LFloat" (PVar "f"))) (PCon "VFloat" (PVar "g"))) (EIf (EBinOp "==" (EVar "f") (EVar "g")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LString" (PVar "s"))) (PCon "VString" (PVar "t"))) (EIf (EBinOp "==" (EVar "s") (EVar "t")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LChar" (PVar "c"))) (PCon "VChar" (PVar "d"))) (EIf (EBinOp "==" (EVar "c") (EVar "d")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LByte" (PVar "n"))) (PCon "VInt" (PVar "m"))) (EIf (EBinOp "==" (EVar "n") (EVar "m")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LBool" (PVar "b"))) (PCon "VBool" (PVar "c"))) (EIf (EBinOp "==" (EVar "b") (EVar "c")) (EApp (EVar "Some") (EListLit)) (EVar "None")))
(DFunDef false "matchPat" ((PCon "PLit" (PCon "LUnit")) (PCon "VUnit")) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PLit (LString "True")) PWild (PList)) (PCon "VBool" (PCon "True"))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PLit (LString "False")) PWild (PList)) (PCon "VBool" (PCon "False"))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPat" ((PCon "PCon" (PVar "name") PWild (PVar "pats")) (PCon "VCon" (PVar "name2") (PVar "vals"))) (EIf (EBinOp "==" (EVar "name") (EVar "name2")) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PCons" (PVar "h") (PVar "t")) (PCon "VList" (PCons (PVar "x") (PVar "xs")))) (EApp (EApp (EApp (EApp (EVar "matchCons") (EVar "h")) (EVar "t")) (EVar "x")) (EVar "xs")))
(DFunDef false "matchPat" ((PCon "PCons" PWild PWild) (PCon "VList" (PList))) (EVar "None"))
(DFunDef false "matchPat" ((PCon "PTuple" (PVar "pats")) (PCon "VTuple" (PVar "vals"))) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")))
(DFunDef false "matchPat" ((PCon "PList" (PVar "pats")) (PCon "VList" (PVar "vals"))) (EApp (EApp (EVar "matchPats") (EVar "pats")) (EVar "vals")))
(DFunDef false "matchPat" ((PCon "PAs" (PVar "x") PWild PWild (PVar "p")) (PVar "v")) (EApp (EApp (EApp (EVar "matchAs") (EVar "x")) (EVar "p")) (EVar "v")))
(DFunDef false "matchPat" ((PCon "PRec" (PVar "ctor") PWild (PVar "fields") PWild) (PCon "VRecord" (PVar "ctor2") (PVar "recFields"))) (EIf (EBinOp "==" (EVar "ctor") (EVar "ctor2")) (EApp (EApp (EVar "matchRecFields") (EVar "fields")) (EVar "recFields")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PRec" (PVar "ctor") PWild (PVar "fields") PWild) (PCon "VCon" (PVar "ctor2") (PVar "vals"))) (EIf (EBinOp "==" (EVar "ctor") (EVar "ctor2")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "namedCtorFields") (EVar "ctor")) (EVar "vals"))) (ELam ((PVar "recFields")) (EApp (EApp (EVar "matchRecFields") (EVar "fields")) (EVar "recFields")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LInt" (PVar "lo")) (PCon "LInt" (PVar "hi")) (PVar "incl")) (PCon "VInt" (PVar "v"))) (EIf (EApp (EApp (EApp (EApp (EVar "inIntRange") (EVar "v")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LChar" (PVar "lo")) (PCon "LChar" (PVar "hi")) (PVar "incl")) (PCon "VChar" (PVar "c"))) (EIf (EApp (EApp (EApp (EApp (EVar "inCharRange") (EVar "c")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "PRng" (PCon "LByte" (PVar "lo")) (PCon "LByte" (PVar "hi")) (PVar "incl")) (PCon "VInt" (PVar "v"))) (EIf (EApp (EApp (EApp (EApp (EVar "inIntRange") (EVar "v")) (EVar "lo")) (EVar "hi")) (EVar "incl")) (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "matchPat" ((PCon "POr" (PVar "alts")) (PVar "v")) (EApp (EApp (EMethodRef "map") (EApp (EVar "orderBinds") (EApp (EVar "patBindings") (EApp (EVar "POr") (EVar "alts"))))) (EApp (EApp (EVar "findMap") (ELam ((PVar "a")) (EApp (EApp (EVar "matchPat") (EVar "a")) (EVar "v")))) (EVar "alts"))))
(DFunDef false "matchPat" ((POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p"))) (PVar "v")) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v")))
(DFunDef false "matchPat" (PWild PWild) (EVar "None"))
(DTypeSig false "orderBinds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "orderBinds" ((PVar "names") (PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "x")) (EVar "binds")) (arm (PCon "Some" (PVar "v")) () (EListLit (ETuple (EVar "x") (EVar "v")))) (arm (PCon "None") () (EListLit))))) (EVar "names")))
(DTypeSig false "inIntRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "inIntRange" ((PVar "v") (PVar "lo") (PVar "hi") (PVar "incl")) (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EIf (EVar "incl") (EBinOp "<=" (EVar "v") (EVar "hi")) (EBinOp "<" (EVar "v") (EVar "hi")))))
(DTypeSig false "inCharRange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "inCharRange" ((PVar "c") (PVar "lo") (PVar "hi") (PVar "incl")) (EBinOp "&&" (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "lo")) (EVar "Lt")) (EApp (EApp (EApp (EVar "charUpper") (EVar "c")) (EVar "hi")) (EVar "incl"))))
(DTypeSig false "charUpper" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "charUpper" ((PVar "c") (PVar "hi") (PCon "True")) (EBinOp "/=" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "hi")) (EVar "Gt")))
(DFunDef false "charUpper" ((PVar "c") (PVar "hi") (PCon "False")) (EBinOp "==" (EApp (EApp (EVar "stringCompare") (EVar "c")) (EVar "hi")) (EVar "Lt")))
(DTypeSig false "matchRecFields" (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchRecFields" ((PList) PWild) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchRecFields" ((PCons (PCon "RecPatField" (PVar "f") PWild PWild (PVar "mp")) (PVar "rest")) (PVar "fs")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "fs")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "matchRecField") (EVar "f")) (EVar "mp")) (EVar "v")) (EVar "rest")) (EVar "fs")))))
(DTypeSig false "matchRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Pat")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "matchRecField" ((PVar "fname") (PCon "None") (PVar "v") (PVar "rest") (PVar "recFields")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "fname") (EVar "v")) (EVar "$sec$s")))) (EApp (EApp (EVar "matchRecFields") (EVar "rest")) (EVar "recFields"))))
(DFunDef false "matchRecField" (PWild (PCon "Some" (PVar "q")) (PVar "v") (PVar "rest") (PVar "recFields")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "q")) (EVar "v")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b") (EVar "$sec$s")))) (EApp (EApp (EVar "matchRecFields") (EVar "rest")) (EVar "recFields"))))))
(DTypeSig false "matchCons" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "matchCons" ((PVar "h") (PVar "t") (PVar "x") (PVar "xs")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "h")) (EVar "x")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b1")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b1") (EVar "$sec$s")))) (EApp (EApp (EVar "matchPat") (EVar "t")) (EApp (EVar "VList") (EVar "xs")))))))
(DTypeSig false "matchAs" (TyFun (TyCon "String") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "matchAs" ((PVar "x") (PVar "p") (PVar "v")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "x") (EVar "v")) (EVar "$sec$s")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v"))))
(DTypeSig false "matchPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "matchPats" ((PList) (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "matchPats" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "v") (PVar "vs"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "v")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "b") (EVar "$sec$s")))) (EApp (EApp (EVar "matchPats") (EVar "ps")) (EVar "vs"))))))
(DFunDef false "matchPats" (PWild PWild) (EVar "None"))
