# META
source_lines=90
stages=DESUGAR,MARK
# SOURCE
-- Tarjan's strongly-connected-components algorithm, extracted from
-- types/typecheck.mdk (PR1 of #158).  Self-contained: it references only
-- String/Int/Bool/List, OrdMap and HashMap, plus the `reverseL`/`minI`
-- helpers from support.util. Typechecking uses it to order top-level letrec
-- groups and to identify equality classes in the effect inclusion graph.
--
-- The six `tj*` module-level Refs are private scratch state; `tarjanSCCs`
-- resets all of them at entry, so it is re-entrant across calls (processing
-- is sequential per module, matching the surrounding compiler idiom).  Every
-- cell's type is written out, so no initial value is generalized.  The tables
-- are never enumerated: component order follows `names` and `adj` alone.

import hash_map as HM
import support.ordmap.{OrdMap, omLookup}
import support.util.{reverseL, minI}

tjCounter : Ref Int
tjCounter = Ref 0
tjStack : Ref (List String)
tjStack = Ref []
tjIndex : Ref (HM.HashMap String Int)
tjIndex = Ref (HM.new ())
tjLow : Ref (HM.HashMap String Int)
tjLow = Ref (HM.new ())
tjOn : Ref (HM.HashMap String Bool)
tjOn = Ref (HM.new ())
tjOut : Ref (List (List String))
tjOut = Ref []

tjLowOf : String -> Int
tjLowOf x = optionOr 0 (HM.get x !tjLow)
tjOnStack : String -> Bool
tjOnStack x = optionOr False (HM.get x !tjOn)

export
tarjanSCCs : List String -> OrdMap (List String) -> List (List String)
tarjanSCCs names adj =
  tjCounter := 0
  tjStack := []
  tjIndex := HM.new ()
  tjLow := HM.new ()
  tjOn := HM.new ()
  tjOut := []
  tarjanAll names adj
  reverseL !tjOut

tarjanAll : List String -> OrdMap (List String) -> Unit
tarjanAll [] _ = ()
tarjanAll (v :: rest) adj =
  tjVisit v adj
  tarjanAll rest adj

tjVisit : String -> OrdMap (List String) -> Unit
tjVisit v adj = match HM.get v !tjIndex
  Some _ => ()
  None => strongconnect v adj

strongconnect : String -> OrdMap (List String) -> Unit
strongconnect v adj =
  let idx = !tjCounter
  HM.insertInPlace v idx !tjIndex
  HM.insertInPlace v idx !tjLow
  tjCounter := idx + 1
  tjStack := v :: !tjStack
  HM.insertInPlace v True !tjOn
  scEdges v (optionOr [] (omLookup v adj)) adj
  if tjLowOf v == idx then tjPop v []

scEdges : String -> List String -> OrdMap (List String) -> Unit
scEdges v xs0 adj = go xs0
  where
    go [] = ()
    go (w :: ws) =
      scEdge v w adj
      go ws

scEdge : String -> String -> OrdMap (List String) -> Unit
scEdge v w adj = match HM.get w !tjIndex
  None =>
    strongconnect w adj
    HM.insertInPlace v (minI (tjLowOf v) (tjLowOf w)) !tjLow
  Some iw => if tjOnStack w then HM.insertInPlace v (minI (tjLowOf v) iw) !tjLow

tjPop : String -> List String -> Unit
tjPop v acc = match !tjStack
  [] => tjOut := acc :: !tjOut
  w :: rest =>
    tjStack := rest
    HM.insertInPlace w False !tjOn
    if w == v then tjOut := (w :: acc) :: !tjOut else tjPop v (w :: acc)
# DESUGAR
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "minI" false))))
(DTypeSig false "tjCounter" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "tjCounter" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "tjStack" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tjStack" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "tjIndex" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "tjIndex" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjLow" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "tjLow" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjOn" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tjOn" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tjOut" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "tjLowOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "tjLowOf" ((PVar "x")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "HM.get") (EVar "x")) (EUnOp "!" (EVar "tjLow")))))
(DTypeSig false "tjOnStack" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tjOnStack" ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "HM.get") (EVar "x")) (EUnOp "!" (EVar "tjOn")))))
(DTypeSig true "tarjanSCCs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tarjanSCCs" ((PVar "names") (PVar "adj")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjCounter")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjIndex")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjLow")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjOn")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EListLit))) (DoExpr (EApp (EApp (EVar "tarjanAll") (EVar "names")) (EVar "adj"))) (DoExpr (EApp (EVar "reverseL") (EUnOp "!" (EVar "tjOut"))))))
(DTypeSig false "tarjanAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "tarjanAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "tarjanAll" ((PCons (PVar "v") (PVar "rest")) (PVar "adj")) (EBlock (DoExpr (EApp (EApp (EVar "tjVisit") (EVar "v")) (EVar "adj"))) (DoExpr (EApp (EApp (EVar "tarjanAll") (EVar "rest")) (EVar "adj")))))
(DTypeSig false "tjVisit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "tjVisit" ((PVar "v") (PVar "adj")) (EMatch (EApp (EApp (EVar "HM.get") (EVar "v")) (EUnOp "!" (EVar "tjIndex"))) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EVar "strongconnect") (EVar "v")) (EVar "adj")))))
(DTypeSig false "strongconnect" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "strongconnect" ((PVar "v") (PVar "adj")) (EBlock (DoLet false false (PVar "idx") (EUnOp "!" (EVar "tjCounter"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "idx")) (EUnOp "!" (EVar "tjIndex")))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "idx")) (EUnOp "!" (EVar "tjLow")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjCounter")) (EBinOp "+" (EVar "idx") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "tjStack"))))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "True")) (EUnOp "!" (EVar "tjOn")))) (DoExpr (EApp (EApp (EApp (EVar "scEdges") (EVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "v")) (EVar "adj")))) (EVar "adj"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "tjLowOf") (EVar "v")) (EVar "idx")) (EApp (EApp (EVar "tjPop") (EVar "v")) (EListLit)) (ELit LUnit)))))
(DTypeSig false "scEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "scEdges" ((PVar "v") (PVar "xs0") (PVar "adj")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "w") (PVar "ws"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "scEdge") (EVar "v")) (EVar "w")) (EVar "adj"))) (DoExpr (EApp (EVar "go") (EVar "ws"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "scEdge" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "scEdge" ((PVar "v") (PVar "w") (PVar "adj")) (EMatch (EApp (EApp (EVar "HM.get") (EVar "w")) (EUnOp "!" (EVar "tjIndex"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "strongconnect") (EVar "w")) (EVar "adj"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EApp (EApp (EVar "minI") (EApp (EVar "tjLowOf") (EVar "v"))) (EApp (EVar "tjLowOf") (EVar "w")))) (EUnOp "!" (EVar "tjLow")))))) (arm (PCon "Some" (PVar "iw")) () (EIf (EApp (EVar "tjOnStack") (EVar "w")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EApp (EApp (EVar "minI") (EApp (EVar "tjLowOf") (EVar "v"))) (EVar "iw"))) (EUnOp "!" (EVar "tjLow"))) (ELit LUnit)))))
(DTypeSig false "tjPop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "tjPop" ((PVar "v") (PVar "acc")) (EMatch (EUnOp "!" (EVar "tjStack")) (arm (PList) () (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EBinOp "::" (EVar "acc") (EUnOp "!" (EVar "tjOut"))))) (arm (PCons (PVar "w") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "w")) (EVar "False")) (EUnOp "!" (EVar "tjOn")))) (DoExpr (EIf (EBinOp "==" (EVar "w") (EVar "v")) (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EBinOp "::" (EBinOp "::" (EVar "w") (EVar "acc")) (EUnOp "!" (EVar "tjOut")))) (EApp (EApp (EVar "tjPop") (EVar "v")) (EBinOp "::" (EVar "w") (EVar "acc")))))))))
# MARK
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "minI" false))))
(DTypeSig false "tjCounter" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "tjCounter" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "tjStack" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tjStack" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "tjIndex" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "tjIndex" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjLow" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "tjLow" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjOn" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tjOn" () (EApp (EVar "Ref") (EApp (EVar "HM.new") (ELit LUnit))))
(DTypeSig false "tjOut" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "tjOut" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "tjLowOf" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "tjLowOf" ((PVar "x")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "HM.get") (EVar "x")) (EUnOp "!" (EVar "tjLow")))))
(DTypeSig false "tjOnStack" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "tjOnStack" ((PVar "x")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "HM.get") (EVar "x")) (EUnOp "!" (EVar "tjOn")))))
(DTypeSig true "tarjanSCCs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tarjanSCCs" ((PVar "names") (PVar "adj")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjCounter")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjIndex")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjLow")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjOn")) (EApp (EVar "HM.new") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EListLit))) (DoExpr (EApp (EApp (EVar "tarjanAll") (EVar "names")) (EVar "adj"))) (DoExpr (EApp (EVar "reverseL") (EUnOp "!" (EVar "tjOut"))))))
(DTypeSig false "tarjanAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "tarjanAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "tarjanAll" ((PCons (PVar "v") (PVar "rest")) (PVar "adj")) (EBlock (DoExpr (EApp (EApp (EVar "tjVisit") (EVar "v")) (EVar "adj"))) (DoExpr (EApp (EApp (EVar "tarjanAll") (EVar "rest")) (EVar "adj")))))
(DTypeSig false "tjVisit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "tjVisit" ((PVar "v") (PVar "adj")) (EMatch (EApp (EApp (EVar "HM.get") (EVar "v")) (EUnOp "!" (EVar "tjIndex"))) (arm (PCon "Some" PWild) () (ELit LUnit)) (arm (PCon "None") () (EApp (EApp (EVar "strongconnect") (EVar "v")) (EVar "adj")))))
(DTypeSig false "strongconnect" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "strongconnect" ((PVar "v") (PVar "adj")) (EBlock (DoLet false false (PVar "idx") (EUnOp "!" (EVar "tjCounter"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "idx")) (EUnOp "!" (EVar "tjIndex")))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "idx")) (EUnOp "!" (EVar "tjLow")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjCounter")) (EBinOp "+" (EVar "idx") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "tjStack"))))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EVar "True")) (EUnOp "!" (EVar "tjOn")))) (DoExpr (EApp (EApp (EApp (EVar "scEdges") (EVar "v")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "v")) (EVar "adj")))) (EVar "adj"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "tjLowOf") (EVar "v")) (EVar "idx")) (EApp (EApp (EVar "tjPop") (EVar "v")) (EListLit)) (ELit LUnit)))))
(DTypeSig false "scEdges" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "scEdges" ((PVar "v") (PVar "xs0") (PVar "adj")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "w") (PVar "ws"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "scEdge") (EVar "v")) (EVar "w")) (EVar "adj"))) (DoExpr (EApp (EVar "go") (EVar "ws"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "scEdge" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "scEdge" ((PVar "v") (PVar "w") (PVar "adj")) (EMatch (EApp (EApp (EVar "HM.get") (EVar "w")) (EUnOp "!" (EVar "tjIndex"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "strongconnect") (EVar "w")) (EVar "adj"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EApp (EApp (EVar "minI") (EApp (EVar "tjLowOf") (EVar "v"))) (EApp (EVar "tjLowOf") (EVar "w")))) (EUnOp "!" (EVar "tjLow")))))) (arm (PCon "Some" (PVar "iw")) () (EIf (EApp (EVar "tjOnStack") (EVar "w")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "v")) (EApp (EApp (EVar "minI") (EApp (EVar "tjLowOf") (EVar "v"))) (EVar "iw"))) (EUnOp "!" (EVar "tjLow"))) (ELit LUnit)))))
(DTypeSig false "tjPop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "tjPop" ((PVar "v") (PVar "acc")) (EMatch (EUnOp "!" (EVar "tjStack")) (arm (PList) () (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EBinOp "::" (EVar "acc") (EUnOp "!" (EVar "tjOut"))))) (arm (PCons (PVar "w") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tjStack")) (EVar "rest"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "w")) (EVar "False")) (EUnOp "!" (EVar "tjOn")))) (DoExpr (EIf (EBinOp "==" (EVar "w") (EVar "v")) (EApp (EApp (EVar "$setRef") (EVar "tjOut")) (EBinOp "::" (EBinOp "::" (EVar "w") (EVar "acc")) (EUnOp "!" (EVar "tjOut")))) (EApp (EApp (EVar "tjPop") (EVar "v")) (EBinOp "::" (EVar "w") (EVar "acc")))))))))
