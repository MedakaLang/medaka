# META
source_lines=113
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/trap_sites.mdk - the source site of a `panic` and of an index out of
-- bounds, passed to the callee as an argument.

import support.symbol_encoding.{encodePair}
import frontend.ast.{Lit(..), Loc(..), Expr(..), Addr(..), Decl(..), Route(..)}
import types.route_key.{evMethodRoutesIn, MethodAnswer(..)}
import ir.core_ir.{siteSentinelName, LinkedRows(..)}
import frontend.desugar.{mapProg}
import types.program_facts.{ProgramFacts(..)}
import types.expr_loc.{exprStartLoc}
import types.extern_source.{runtimeExternSymbol}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromPairs, omFromNames
}

-- ── located `panic` and `xs[i]` (native and wasm backends) ─────────────────────────────
-- A saturated `panic m` and an `xs[i]` that reads one of the prelude's own
-- `Index` impls trap inside a body that knows nothing of the caller, so the
-- caller's site travels in as an argument: `panic m` becomes `panicAt <site> m`
-- and `xs[i]` the impl's site-carrying twin, `arrayIndexAt <site> xs i`.  The
-- site is the start of the application, where `medaka run` reports it, as a
-- `siteSentinelName` literal the emitter packs.  Only a site with a file is
-- rewritten, so a build whose driver stamps no files lowers as before.  A twin
-- a linked library defines (a row of [linked]) counts as defined.
export
siteTrapCalls : ProgramFacts -> LinkedRows -> List Decl -> List Decl
siteTrapCalls facts linked prog =
  let linkedNames = linked.linkedTables.ltArities
  let twins =
    indexTwins
      (omFromNames
        (filter (n => omHasKey n linkedNames) indexTwinNames)
        (topFunNames prog omEmpty))
  mapProg (siteTrapExpr facts twins) prog

siteTrapExpr : ProgramFacts -> OrdMap String -> Expr -> Expr
siteTrapExpr _ _twins (e@(EApp h m))
  | isPanicHead h =
    sitedCall (exprStartLoc e) (EVar (runtimeExternSymbol "panicAt")) [m] e
siteTrapExpr facts twins (e@(EApp (EApp h a) i)) =
  match indexTwinOf facts twins h
    Some twin => sitedCall (exprStartLoc e) (EVar twin) [a, i] e
    None => e
siteTrapExpr _ _ e = e

-- `f <site> args…`, or [orig] when [site] names no file. The second clause is
-- `noDeclLoc`'s span after the driver stamped a file onto it: still no site.
sitedCall : Loc -> Expr -> List Expr -> Expr -> Expr
sitedCall (Loc "" _ _ _ _) _ _ orig = orig
sitedCall (Loc _ 1 0 1 0) _ _ orig = orig
sitedCall loc fn args _ = applyAll (EApp fn (siteLiteral loc)) args

applyAll : Expr -> List Expr -> Expr
applyAll f args = fold EApp f args

siteLiteral : Loc -> Expr
siteLiteral (Loc f line col endLine endCol) = applyAll (EVar siteSentinelName) [
  ELit (LString f),
  ELit (LInt line),
  ELit (LInt col),
  ELit (LInt endLine),
  ELit (LInt endCol),
]

-- The extern, never a local of the name: the mangle spells such a local apart
-- (`private_mangle.renameLocalName`), and an annotated tree carries its address.
isPanicHead : Expr -> Bool
isPanicHead (ELoc _ e) = isPanicHead e
isPanicHead (EVar "panic") = True
isPanicHead (ERef "panic" _) = True
isPanicHead (EVarAt "panic" AGlobal) = True
isPanicHead _ = False

-- The prelude's `Index` impls, by route key, and the symbol of the twin each
-- one's body is.  A twin the program does not define (a driver that lowers no
-- prelude) is left out, so its `xs[i]` keeps the plain method call.
indexTwins : OrdMap Unit -> OrdMap String
indexTwins names =
  omFromPairs
    (filter ((_, symbol) => omHasKey symbol names) indexTwinTable)
    omEmpty

indexTwinTable : List (String, String)
indexTwinTable = [
  ("core::Index|(Array a) Int a|", encodePair "core" "arrayIndexAt"),
  ("core::Index|(List a) Int a|", encodePair "core" "listIndexAt"),
  ("core::Index|String Int Char|", encodePair "core" "stringIndexAt"),
]

-- The twins' symbols.  A lowering that hands the twin's `$site` argument to a
-- native callee keeps them out of the inliner, so the sentinel stays a direct
-- argument of the twin.
export
indexTwinNames : List String
indexTwinNames = map snd indexTwinTable

topFunNames : List Decl -> OrdMap Unit -> OrdMap Unit
topFunNames [] acc = acc
topFunNames ((DFunDef _ n _ _ _ _) :: rest) acc =
  topFunNames rest (omInsert n () acc)
topFunNames ((DAttrib _ d) :: rest) acc = topFunNames (d :: rest) acc
topFunNames (_ :: rest) acc = topFunNames rest acc

indexTwinOf : ProgramFacts -> OrdMap String -> Expr -> Option String
indexTwinOf facts twins x0 = go x0
  where
    go (ELoc _ h) = go h
    go (EMethodAt "index" _ ev) =
      let evidence = facts.pfEvidence
      match evMethodRoutesIn evidence ev
        MethodAnswer { maRoute = (RKey _ key _ _) } => omLookup key twins
        _ => None
    go _ = None
# DESUGAR
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Expr" true) (mem "Addr" true) (mem "Decl" true) (mem "Route" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "evMethodRoutesIn" false) (mem "MethodAnswer" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "siteSentinelName" false) (mem "LinkedRows" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omFromNames" false))))
(DTypeSig true "siteTrapCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "siteTrapCalls" ((PVar "facts") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "linkedNames") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false false (PVar "twins") (EApp (EVar "indexTwins") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "linkedNames")))) (EVar "indexTwinNames"))) (EApp (EApp (EVar "topFunNames") (EVar "prog")) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "mapProg") (EApp (EApp (EVar "siteTrapExpr") (EVar "facts")) (EVar "twins"))) (EVar "prog")))))
(DTypeSig false "siteTrapExpr" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "siteTrapExpr" (PWild (PVar "_twins") (PAs "e" (PCon "EApp" (PVar "h") (PVar "m")))) (EIf (EApp (EVar "isPanicHead") (EVar "h")) (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EApp (EVar "runtimeExternSymbol") (ELit (LString "panicAt"))))) (EListLit (EVar "m"))) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteTrapExpr" ((PVar "facts") (PVar "twins") (PAs "e" (PCon "EApp" (PCon "EApp" (PVar "h") (PVar "a")) (PVar "i")))) (EMatch (EApp (EApp (EApp (EVar "indexTwinOf") (EVar "facts")) (EVar "twins")) (EVar "h")) (arm (PCon "Some" (PVar "twin")) () (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EVar "twin"))) (EListLit (EVar "a") (EVar "i"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "siteTrapExpr" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sitedCall" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sitedCall" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PVar "loc") (PVar "fn") (PVar "args") PWild) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "fn")) (EApp (EVar "siteLiteral") (EVar "loc")))) (EVar "args")))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "f") (PVar "args")) (EApp (EApp (EApp (EVar "fold") (EVar "EApp")) (EVar "f")) (EVar "args")))
(DTypeSig false "siteLiteral" (TyFun (TyCon "Loc") (TyCon "Expr")))
(DFunDef false "siteLiteral" ((PCon "Loc" (PVar "f") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EVar "applyAll") (EApp (EVar "EVar") (EVar "siteSentinelName"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "f"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endCol"))))))
(DTypeSig false "isPanicHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPanicHead" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isPanicHead") (EVar "e")))
(DFunDef false "isPanicHead" ((PCon "EVar" (PLit (LString "panic")))) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "ERef" (PLit (LString "panic")) PWild)) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "EVarAt" (PLit (LString "panic")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "isPanicHead" (PWild) (EVar "False"))
(DTypeSig false "indexTwins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "indexTwins" ((PVar "names")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "symbol"))) (EApp (EApp (EVar "omHasKey") (EVar "symbol")) (EVar "names")))) (EVar "indexTwinTable"))) (EVar "omEmpty")))
(DTypeSig false "indexTwinTable" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "indexTwinTable" () (EListLit (ETuple (ELit (LString "core::Index|(Array a) Int a|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "arrayIndexAt")))) (ETuple (ELit (LString "core::Index|(List a) Int a|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "listIndexAt")))) (ETuple (ELit (LString "core::Index|String Int Char|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "stringIndexAt"))))))
(DTypeSig true "indexTwinNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "indexTwinNames" () (EApp (EApp (EVar "map") (EVar "snd")) (EVar "indexTwinTable")))
(DTypeSig false "topFunNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "topFunNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "topFunNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "topFunNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "topFunNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "indexTwinOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "indexTwinOf" ((PVar "facts") (PVar "twins") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "h"))) (EApp (EVar "go") (EVar "h"))) (clause ((PCon "EMethodAt" (PLit (LString "index")) PWild (PVar "ev"))) (EBlock (DoLet false false (PVar "evidence") (EFieldAccess (EVar "facts") "pfEvidence")) (DoExpr (EMatch (EApp (EApp (EVar "evMethodRoutesIn") (EVar "evidence")) (EVar "ev")) (arm (PRec "MethodAnswer" ((rf "maRoute" (PCon "RKey" PWild (PVar "key") PWild PWild))) false) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "twins"))) (arm PWild () (EVar "None")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
# MARK
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Expr" true) (mem "Addr" true) (mem "Decl" true) (mem "Route" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "evMethodRoutesIn" false) (mem "MethodAnswer" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "siteSentinelName" false) (mem "LinkedRows" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omFromNames" false))))
(DTypeSig true "siteTrapCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "siteTrapCalls" ((PVar "facts") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "linkedNames") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false false (PVar "twins") (EApp (EVar "indexTwins") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "linkedNames")))) (EVar "indexTwinNames"))) (EApp (EApp (EVar "topFunNames") (EVar "prog")) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "mapProg") (EApp (EApp (EVar "siteTrapExpr") (EVar "facts")) (EVar "twins"))) (EVar "prog")))))
(DTypeSig false "siteTrapExpr" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "siteTrapExpr" (PWild (PVar "_twins") (PAs "e" (PCon "EApp" (PVar "h") (PVar "m")))) (EIf (EApp (EVar "isPanicHead") (EVar "h")) (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EApp (EVar "runtimeExternSymbol") (ELit (LString "panicAt"))))) (EListLit (EVar "m"))) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteTrapExpr" ((PVar "facts") (PVar "twins") (PAs "e" (PCon "EApp" (PCon "EApp" (PVar "h") (PVar "a")) (PVar "i")))) (EMatch (EApp (EApp (EApp (EVar "indexTwinOf") (EVar "facts")) (EVar "twins")) (EVar "h")) (arm (PCon "Some" (PVar "twin")) () (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EVar "twin"))) (EListLit (EVar "a") (EVar "i"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "siteTrapExpr" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sitedCall" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sitedCall" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PVar "loc") (PVar "fn") (PVar "args") PWild) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "fn")) (EApp (EVar "siteLiteral") (EVar "loc")))) (EVar "args")))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "f") (PVar "args")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "EApp")) (EVar "f")) (EVar "args")))
(DTypeSig false "siteLiteral" (TyFun (TyCon "Loc") (TyCon "Expr")))
(DFunDef false "siteLiteral" ((PCon "Loc" (PVar "f") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EVar "applyAll") (EApp (EVar "EVar") (EVar "siteSentinelName"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "f"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endCol"))))))
(DTypeSig false "isPanicHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPanicHead" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isPanicHead") (EVar "e")))
(DFunDef false "isPanicHead" ((PCon "EVar" (PLit (LString "panic")))) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "ERef" (PLit (LString "panic")) PWild)) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "EVarAt" (PLit (LString "panic")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "isPanicHead" (PWild) (EVar "False"))
(DTypeSig false "indexTwins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "indexTwins" ((PVar "names")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "symbol"))) (EApp (EApp (EVar "omHasKey") (EVar "symbol")) (EVar "names")))) (EVar "indexTwinTable"))) (EVar "omEmpty")))
(DTypeSig false "indexTwinTable" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "indexTwinTable" () (EListLit (ETuple (ELit (LString "core::Index|(Array a) Int a|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "arrayIndexAt")))) (ETuple (ELit (LString "core::Index|(List a) Int a|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "listIndexAt")))) (ETuple (ELit (LString "core::Index|String Int Char|")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "stringIndexAt"))))))
(DTypeSig true "indexTwinNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "indexTwinNames" () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "indexTwinTable")))
(DTypeSig false "topFunNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "topFunNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "topFunNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "topFunNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "topFunNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EVar "acc")))
(DTypeSig false "indexTwinOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "indexTwinOf" ((PVar "facts") (PVar "twins") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "h"))) (EApp (EVar "go") (EVar "h"))) (clause ((PCon "EMethodAt" (PLit (LString "index")) PWild (PVar "ev"))) (EBlock (DoLet false false (PVar "evidence") (EFieldAccess (EVar "facts") "pfEvidence")) (DoExpr (EMatch (EApp (EApp (EVar "evMethodRoutesIn") (EVar "evidence")) (EVar "ev")) (arm (PRec "MethodAnswer" ((rf "maRoute" (PCon "RKey" PWild (PVar "key") PWild PWild))) false) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "twins"))) (arm PWild () (EVar "None")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
