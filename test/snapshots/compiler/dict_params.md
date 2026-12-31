# META
source_lines=132
stages=DESUGAR,MARK
# SOURCE
-- How many dictionaries an impl's method takes before its own arguments, indexed by
-- method and instance word.

import frontend.ast.{
  ifaceMethodName, Pat(..), FunClause(..), IfaceMethod(..), MethodDefault(..),
  ImplMethod(..), Decl(..)
}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omLookup}
import support.util.{reverseL, startsWith}
import types.dispatch_keys.{MethodPositions, buildIfaceDispatch}
import types.disposition.{DispositionTable, inheritorsOf}
import types.route_key.{implRouteKeyWord, ifaceWordOf}

-- For each method and instance word, the number of leading dictionary parameters the
-- impl's method takes.  A dictionary can carry more `requires` than one method's impl
-- takes, when impls of two interfaces share a head, so an application passes this many.
methodReqCountRef : Ref (OrdMap (OrdMap Int))
methodReqCountRef = Ref omEmpty

-- Installs the tables an occurrence's application reads.  They are right only when they
-- come from one list of declarations, so every driver installs them with this call.
-- [dispositions] is the elaboration's table, `None` for an untyped program.
export
installDispatchTables : Option DispositionTable ->
  List Decl ->
  List MethodPositions
installDispatchTables dispositions allDecls =
  let disp = buildIfaceDispatch allDecls
  methodReqCountRef :=
    methodReqCountIndex (buildMethodReqCounts dispositions allDecls)
  inheritedEntryRef :=
    methodReqCountIndex (flatMap (inheritedEntryRows dispositions) allDecls)
  disp

-- Per (method, instance word): the entries that are an inherited default rather
-- than a method the instance supplies.  Such an entry's leading dictionary after
-- its method-level ones is its RECEIVER -- the dictionary that selected it -- where
-- a supplied method takes that dictionary's `requires` (`applyMethodDicts`).
inheritedEntryRef : Ref (OrdMap (OrdMap Int))
inheritedEntryRef = Ref omEmpty

inheritedEntryRows : Option DispositionTable ->
  Decl ->
  List ((String, String), Int)
inheritedEntryRows dt (DAttrib _ d) = inheritedEntryRows dt d
inheritedEntryRows (Some dt) (DInterface { name, ifaceOrigin, methods, ... }) =
  flatMap
    (m =>
      map
        (shape => ((ifaceMethodName m, shape.isWord), 1))
        (inheritorsOf (ifaceWordOf ifaceOrigin name) (ifaceMethodName m) dt))
    methods
inheritedEntryRows _ _ = []

export
isInheritedEntry : String -> String -> Bool
isInheritedEntry mname word = match omLookup mname !inheritedEntryRef
  Some words => omHasKey word words
  None => False

export
buildMethodReqCounts : Option DispositionTable ->
  List Decl ->
  List ((String, String), Int)
buildMethodReqCounts dispositions prog =
  flatMap (implMethodReqCounts dispositions) prog

-- Each defined impl method is addressed by the word a dictionary for its instance
-- carries: the instance's canonical interface/type key.
implMethodReqCounts : Option DispositionTable ->
  Decl ->
  List ((String, String), Int)
implMethodReqCounts dt (DAttrib _ d) = implMethodReqCounts dt d
implMethodReqCounts _ (DImpl { iface, tys, methods, implOrigin, ... }) =
  let key = implRouteKeyWord implOrigin iface tys None
  map (implMethodReqCountEntry key) methods
-- An inherited default's entry takes its receiver after its own method-level
-- dictionaries (`inheritedDefaultEntries`).
implMethodReqCounts (Some dt) (DInterface { name, ifaceOrigin, methods, ... }) =
  flatMap (inheritedDefaultReqCounts dt (ifaceWordOf ifaceOrigin name)) methods
implMethodReqCounts _ _ = []

inheritedDefaultReqCounts : DispositionTable ->
  String ->
  IfaceMethod ->
  List ((String, String), Int)
inheritedDefaultReqCounts dt ifaceWord (IfaceMethod mname _ (Some (MethodDefault ((FunClause pats _) :: _))) _) =
  map
    (shape => ((mname, shape.isWord), leadingImplDictPats pats + 1))
    (inheritorsOf ifaceWord mname dt)
inheritedDefaultReqCounts _ _ _ = []

implMethodReqCountEntry : String -> ImplMethod -> ((String, String), Int)
implMethodReqCountEntry key (ImplMethod mname pats _) =
  ((mname, key), leadingImplDictPats pats)

-- The leading dictionary parameters the elaborated definition has.  The method's
-- signature cannot answer this by name, since unrelated interfaces reuse names.
export
leadingImplDictPats : List Pat -> Int
leadingImplDictPats ((PVar x _ _) :: rest) =
  if startsWith "$dict" x then 1 + leadingImplDictPats rest else 0
leadingImplDictPats _ = 0

-- Preserve the row builder's first-match semantics while indexing its two existing
-- String keys.  The reverse is performed once at installation because omInsert is
-- last-write-wins.
methodReqCountIndex : List ((String, String), Int) -> OrdMap (OrdMap Int)
methodReqCountIndex rows = methodReqCountIndexGo (reverseL rows) omEmpty

methodReqCountIndexGo : List ((String, String), Int) ->
  OrdMap (OrdMap Int) ->
  OrdMap (OrdMap Int)
methodReqCountIndexGo [] index = index
methodReqCountIndexGo (((mname, route), count) :: rest) index =
  let routes = optionOr omEmpty (omLookup mname index)
  methodReqCountIndexGo
    rest
    (omInsert mname (omInsert route count routes) index)

export
subClampZero : Int -> Int -> Int
subClampZero a b = if a - b < 0 then 0 else a - b

-- How many leading dictionary parameters the impl of [method] at an instance word
-- takes.  `Some 0` is an impl that takes none, so a call site's dictionaries are
-- dropped; `None` is a word no impl is filed under, and they pass unchanged.
export
lookupMethodReqCountOpt : String -> String -> Option Int
lookupMethodReqCountOpt mname tag = do
  routes <- omLookup mname !methodReqCountRef
  omLookup tag routes
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ifaceMethodName" false) (mem "Pat" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildIfaceDispatch" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DTypeSig false "methodReqCountRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "methodReqCountRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "installDispatchTables" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodPositions")))))
(DFunDef false "installDispatchTables" ((PVar "dispositions") (PVar "allDecls")) (EBlock (DoLet false false (PVar "disp") (EApp (EVar "buildIfaceDispatch") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "methodReqCountRef")) (EApp (EVar "methodReqCountIndex") (EApp (EApp (EVar "buildMethodReqCounts") (EVar "dispositions")) (EVar "allDecls"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inheritedEntryRef")) (EApp (EVar "methodReqCountIndex") (EApp (EApp (EVar "flatMap") (EApp (EVar "inheritedEntryRows") (EVar "dispositions"))) (EVar "allDecls"))))) (DoExpr (EVar "disp"))))
(DTypeSig false "inheritedEntryRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "inheritedEntryRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "inheritedEntryRows" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "inheritedEntryRows" ((PVar "dt") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "inheritedEntryRows") (EVar "dt")) (EVar "d")))
(DFunDef false "inheritedEntryRows" ((PCon "Some" (PVar "dt")) (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (ETuple (ETuple (EApp (EVar "ifaceMethodName") (EVar "m")) (EFieldAccess (EVar "shape") "isWord")) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EApp (EVar "ifaceMethodName") (EVar "m"))) (EVar "dt"))))) (EVar "methods")))
(DFunDef false "inheritedEntryRows" (PWild PWild) (EListLit))
(DTypeSig true "isInheritedEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isInheritedEntry" ((PVar "mname") (PVar "word")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mname")) (EUnOp "!" (EVar "inheritedEntryRef"))) (arm (PCon "Some" (PVar "words")) () (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "buildMethodReqCounts" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "buildMethodReqCounts" ((PVar "dispositions") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "implMethodReqCounts") (EVar "dispositions"))) (EVar "prog")))
(DTypeSig false "implMethodReqCounts" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "implMethodReqCounts" ((PVar "dt") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "implMethodReqCounts") (EVar "dt")) (EVar "d")))
(DFunDef false "implMethodReqCounts" (PWild (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) true)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "implMethodReqCountEntry") (EVar "key"))) (EVar "methods")))))
(DFunDef false "implMethodReqCounts" ((PCon "Some" (PVar "dt")) (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "inheritedDefaultReqCounts") (EVar "dt")) (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "methods")))
(DFunDef false "implMethodReqCounts" (PWild PWild) (EListLit))
(DTypeSig false "inheritedDefaultReqCounts" (TyFun (TyCon "DispositionTable") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "inheritedDefaultReqCounts" ((PVar "dt") (PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PCons (PCon "FunClause" (PVar "pats") PWild) PWild))) PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (ETuple (ETuple (EVar "mname") (EFieldAccess (EVar "shape") "isWord")) (EBinOp "+" (EApp (EVar "leadingImplDictPats") (EVar "pats")) (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt"))))
(DFunDef false "inheritedDefaultReqCounts" (PWild PWild PWild) (EListLit))
(DTypeSig false "implMethodReqCountEntry" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "implMethodReqCountEntry" ((PVar "key") (PCon "ImplMethod" (PVar "mname") (PVar "pats") PWild)) (ETuple (ETuple (EVar "mname") (EVar "key")) (EApp (EVar "leadingImplDictPats") (EVar "pats"))))
(DTypeSig true "leadingImplDictPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "leadingImplDictPats" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$dict"))) (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingImplDictPats") (EVar "rest"))) (ELit (LInt 0))))
(DFunDef false "leadingImplDictPats" (PWild) (ELit (LInt 0)))
(DTypeSig false "methodReqCountIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "methodReqCountIndex" ((PVar "rows")) (EApp (EApp (EVar "methodReqCountIndexGo") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "methodReqCountIndexGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "methodReqCountIndexGo" ((PList) (PVar "index")) (EVar "index"))
(DFunDef false "methodReqCountIndexGo" ((PCons (PTuple (PTuple (PVar "mname") (PVar "route")) (PVar "count")) (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "routes") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EVar "index")))) (DoExpr (EApp (EApp (EVar "methodReqCountIndexGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EApp (EApp (EApp (EVar "omInsert") (EVar "route")) (EVar "count")) (EVar "routes"))) (EVar "index"))))))
(DTypeSig true "subClampZero" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "subClampZero" ((PVar "a") (PVar "b")) (EIf (EBinOp "<" (EBinOp "-" (EVar "a") (EVar "b")) (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "-" (EVar "a") (EVar "b"))))
(DTypeSig true "lookupMethodReqCountOpt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lookupMethodReqCountOpt" ((PVar "mname") (PVar "tag")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mname")) (EUnOp "!" (EVar "methodReqCountRef")))) (ELam ((PVar "routes")) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EVar "routes")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ifaceMethodName" false) (mem "Pat" true) (mem "FunClause" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "MethodPositions" false) (mem "buildIfaceDispatch" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false))))
(DTypeSig false "methodReqCountRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "methodReqCountRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "installDispatchTables" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodPositions")))))
(DFunDef false "installDispatchTables" ((PVar "dispositions") (PVar "allDecls")) (EBlock (DoLet false false (PVar "disp") (EApp (EVar "buildIfaceDispatch") (EVar "allDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "methodReqCountRef")) (EApp (EVar "methodReqCountIndex") (EApp (EApp (EVar "buildMethodReqCounts") (EVar "dispositions")) (EVar "allDecls"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inheritedEntryRef")) (EApp (EVar "methodReqCountIndex") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "inheritedEntryRows") (EVar "dispositions"))) (EVar "allDecls"))))) (DoExpr (EVar "disp"))))
(DTypeSig false "inheritedEntryRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "inheritedEntryRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig false "inheritedEntryRows" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "inheritedEntryRows" ((PVar "dt") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "inheritedEntryRows") (EVar "dt")) (EVar "d")))
(DFunDef false "inheritedEntryRows" ((PCon "Some" (PVar "dt")) (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (ETuple (ETuple (EApp (EVar "ifaceMethodName") (EVar "m")) (EFieldAccess (EVar "shape") "isWord")) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EApp (EVar "ifaceMethodName") (EVar "m"))) (EVar "dt"))))) (EVar "methods")))
(DFunDef false "inheritedEntryRows" (PWild PWild) (EListLit))
(DTypeSig true "isInheritedEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isInheritedEntry" ((PVar "mname") (PVar "word")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mname")) (EUnOp "!" (EVar "inheritedEntryRef"))) (arm (PCon "Some" (PVar "words")) () (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "buildMethodReqCounts" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "buildMethodReqCounts" ((PVar "dispositions") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "implMethodReqCounts") (EVar "dispositions"))) (EVar "prog")))
(DTypeSig false "implMethodReqCounts" (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "implMethodReqCounts" ((PVar "dt") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "implMethodReqCounts") (EVar "dt")) (EVar "d")))
(DFunDef false "implMethodReqCounts" (PWild (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None) (rf "implOrigin" None)) true)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "implMethodReqCountEntry") (EVar "key"))) (EVar "methods")))))
(DFunDef false "implMethodReqCounts" ((PCon "Some" (PVar "dt")) (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "inheritedDefaultReqCounts") (EVar "dt")) (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "methods")))
(DFunDef false "implMethodReqCounts" (PWild PWild) (EListLit))
(DTypeSig false "inheritedDefaultReqCounts" (TyFun (TyCon "DispositionTable") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "inheritedDefaultReqCounts" ((PVar "dt") (PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PCons (PCon "FunClause" (PVar "pats") PWild) PWild))) PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (ETuple (ETuple (EVar "mname") (EFieldAccess (EVar "shape") "isWord")) (EBinOp "+" (EApp (EVar "leadingImplDictPats") (EVar "pats")) (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt"))))
(DFunDef false "inheritedDefaultReqCounts" (PWild PWild PWild) (EListLit))
(DTypeSig false "implMethodReqCountEntry" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "implMethodReqCountEntry" ((PVar "key") (PCon "ImplMethod" (PVar "mname") (PVar "pats") PWild)) (ETuple (ETuple (EVar "mname") (EVar "key")) (EApp (EVar "leadingImplDictPats") (EVar "pats"))))
(DTypeSig true "leadingImplDictPats" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "leadingImplDictPats" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$dict"))) (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingImplDictPats") (EVar "rest"))) (ELit (LInt 0))))
(DFunDef false "leadingImplDictPats" (PWild) (ELit (LInt 0)))
(DTypeSig false "methodReqCountIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "methodReqCountIndex" ((PVar "rows")) (EApp (EApp (EVar "methodReqCountIndexGo") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "methodReqCountIndexGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "methodReqCountIndexGo" ((PList) (PVar "index")) (EMethodRef "index"))
(DFunDef false "methodReqCountIndexGo" ((PCons (PTuple (PTuple (PVar "mname") (PVar "route")) (PVar "count")) (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "routes") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EMethodRef "index")))) (DoExpr (EApp (EApp (EVar "methodReqCountIndexGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EApp (EApp (EApp (EVar "omInsert") (EVar "route")) (EDictApp "count")) (EVar "routes"))) (EMethodRef "index"))))))
(DTypeSig true "subClampZero" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "subClampZero" ((PVar "a") (PVar "b")) (EIf (EBinOp "<" (EBinOp "-" (EVar "a") (EVar "b")) (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "-" (EVar "a") (EVar "b"))))
(DTypeSig true "lookupMethodReqCountOpt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lookupMethodReqCountOpt" ((PVar "mname") (PVar "tag")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mname")) (EUnOp "!" (EVar "methodReqCountRef")))) (ELam ((PVar "routes")) (EApp (EApp (EVar "omLookup") (EVar "tag")) (EVar "routes")))))
