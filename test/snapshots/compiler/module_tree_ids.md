# META
source_lines=115
stages=DESUGAR,MARK
# SOURCE
-- A saved module contributes to two ordinal-indexed tables. Desugaring owns
-- the reader's binder ordinals. Evidence occupies a disjoint block reserved
-- before the reader mints its graph.
import frontend.ast.{BinderId(..), EvId(..), EvEntry(..)}
import types.module_interface.{
  ModuleInterface(..), ModuleKey(..), ModuleTrees(..)
}
import types.prelude_elab.{BinderRun(..), binderSpan, binderRunIs, mapTreeIds}
import types.evidence_coverage.{EvShape(..), evShapeOf, foldNamedEvidenceSites}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import types.runtime_types.{BinderRow(..)}

inBlock : Int -> Int -> Int -> Bool
inBlock first size i = i >= first && i - first < size

-- Checked before allocating the bitmap. A process's absolute ordinals can be
-- much larger than any one module's block.
maxBlock : Int
maxBlock = 4194304

export
treeIdProblem : ModuleInterface -> ModuleTrees -> Option String
treeIdProblem mi t
  | mi.miRow.modId /= mi.miKey.mkModule =
    Some "tree module differs from its key"
  | t.mtEvFirst < 0 || t.mtEvCount < 0 || t.mtEvCount > maxBlock =
    Some "evidence block is out of range"
  | otherwise =
    let mid = mi.miKey.mkModule
    let inside = inBlock t.mtEvFirst t.mtEvCount
    let seen = arrayMake t.mtEvCount None
    let claim =
      (EvEntry (EvId m i) value) =>
        if m /= mid || not (inside i) then
          False
        else
          let j = i - t.mtEvFirst
          let used = isSome (arrayGetUnsafe j seen)
          arraySetUnsafe j (Some (evShapeOf value)) seen
          not used
    if not (all claim mi.miEvTable && all claim t.mtEvidence) then
      Some "evidence rows overlap or lie outside their module's block"
    else if not
      (all (row => inside (fst row)) t.mtGrantOccs
        && all inside t.mtGrantOnly) then
      Some "grant occurrence lies outside the evidence block"
    else if not (markedSitesFit mid t seen) then
      Some "marked site has no matching evidence in its module's block"
    else match binderSpan t.mtMarked
      Some run if binderRunIs run t.mtMarked
        && all
          (row => match row.brId
            BinderId owner i =>
              (owner == mid || owner == "")
                && inBlock run.brFirst run.brCount i)
          mi.miBinders => None
      _ => Some "binder ordinals differ from the module's declarations"

-- The grant pass removes a grant-only dictionary head, and local dictionary
-- passing restores a plain variable when its binder abstracted nothing.
-- Neither occurrence has a published dictionary row before those passes.
markedSitesFit : String -> ModuleTrees -> Array (Option EvShape) -> Bool
markedSitesFit mid t rows =
  let only = arrayMake t.mtEvCount False
  each (i => arraySetUnsafe (i - t.mtEvFirst) True only) t.mtGrantOnly
  let plain =
    omFromNames (map fst (filter (p => isNone (snd p)) t.mtLocalAbs)) omEmpty
  let covered =
    id shape name ok => match id
      EvId owner i if i >= 0 =>
        let j = i - t.mtEvFirst
        ok
          && owner == mid
          && inBlock t.mtEvFirst t.mtEvCount i
          && (match arrayGetUnsafe j rows
            Some actual => actual == shape
            None =>
              shape == ShapeMany
                && (arrayGetUnsafe j only || omHasKey name plain))
      _ => ok
  foldNamedEvidenceSites covered t.mtMarked True

-- Move every use of an ordinal along with its definition. Type variables and
-- authorities use the file header's high-water mark; their ids differ from
-- the occurrence keys that index the grant tables.
export
relocateTreeInterface : String ->
  BinderRun ->
  BinderRun ->
  Int ->
  ModuleInterface ->
  ModuleTrees ->
  ModuleInterface
relocateTreeInterface owner source target evidenceFirst mi trees =
  let move = i => evidenceFirst + (i - trees.mtEvFirst)
  let ev = (evId@(EvId mid i)) => if i < 0 then evId else EvId mid (move i)
  let binder =
    (bid@(BinderId _ i)) =>
      if i < 0 then
        bid
      else
        BinderId owner (target.brFirst + (i - source.brFirst))
  let entry = (EvEntry id value) => EvEntry (ev id) value
  let t = { trees |
    mtMarked = mapTreeIds binder ev trees.mtMarked,
    mtEvidence = map entry trees.mtEvidence,
    mtEvFirst = evidenceFirst,
    mtGrantOccs = map ((i, row) => (move i, row)) trees.mtGrantOccs,
    mtGrantOnly = map move trees.mtGrantOnly,
  }
  { mi |
    miTrees = Some t,
    miEvTable = map entry mi.miEvTable,
    miBinders = map (row => { row | brId = binder row.brId }) mi.miBinders,
  }
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "EvId" true) (mem "EvEntry" true))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "ModuleTrees" true))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "BinderRun" true) (mem "binderSpan" false) (mem "binderRunIs" false) (mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "evidence_coverage") ((mem "EvShape" true) (mem "evShapeOf" false) (mem "foldNamedEvidenceSites" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true))))
(DTypeSig false "inBlock" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inBlock" ((PVar "first") (PVar "size") (PVar "i")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (EVar "first")) (EBinOp "<" (EBinOp "-" (EVar "i") (EVar "first")) (EVar "size"))))
(DTypeSig false "maxBlock" (TyCon "Int"))
(DFunDef false "maxBlock" () (ELit (LInt 4194304)))
(DTypeSig true "treeIdProblem" (TyFun (TyCon "ModuleInterface") (TyFun (TyCon "ModuleTrees") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "treeIdProblem" ((PVar "mi") (PVar "t")) (EIf (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "mi") "miRow") "modId") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EApp (EVar "Some") (ELit (LString "tree module differs from its key"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "t") "mtEvFirst") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "t") "mtEvCount") (ELit (LInt 0)))) (EBinOp ">" (EFieldAccess (EVar "t") "mtEvCount") (EVar "maxBlock"))) (EApp (EVar "Some") (ELit (LString "evidence block is out of range"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (DoLet false false (PVar "inside") (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "t") "mtEvFirst")) (EFieldAccess (EVar "t") "mtEvCount"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "arrayMake") (EFieldAccess (EVar "t") "mtEvCount")) (EVar "None"))) (DoLet false false (PVar "claim") (ELam ((PCon "EvEntry" (PCon "EvId" (PVar "m") (PVar "i")) (PVar "value"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "m") (EVar "mid")) (EApp (EVar "not") (EApp (EVar "inside") (EVar "i")))) (EVar "False") (EBlock (DoLet false false (PVar "j") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (DoLet false false (PVar "used") (EApp (EVar "isSome") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EVar "Some") (EApp (EVar "evShapeOf") (EVar "value")))) (EVar "seen"))) (DoExpr (EApp (EVar "not") (EVar "used"))))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "claim")) (EFieldAccess (EVar "mi") "miEvTable")) (EApp (EApp (EVar "all") (EVar "claim")) (EFieldAccess (EVar "t") "mtEvidence")))) (EApp (EVar "Some") (ELit (LString "evidence rows overlap or lie outside their module's block"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "row")) (EApp (EVar "inside") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "mtGrantOccs")) (EApp (EApp (EVar "all") (EVar "inside")) (EFieldAccess (EVar "t") "mtGrantOnly")))) (EApp (EVar "Some") (ELit (LString "grant occurrence lies outside the evidence block"))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "markedSitesFit") (EVar "mid")) (EVar "t")) (EVar "seen"))) (EApp (EVar "Some") (ELit (LString "marked site has no matching evidence in its module's block"))) (EMatch (EApp (EVar "binderSpan") (EFieldAccess (EVar "t") "mtMarked")) (arm (PCon "Some" (PVar "run")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "binderRunIs") (EVar "run")) (EFieldAccess (EVar "t") "mtMarked")) (EApp (EApp (EVar "all") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" (PVar "owner") (PVar "i")) () (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "owner") (EVar "mid")) (EBinOp "==" (EVar "owner") (ELit (LString "")))) (EApp (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "run") "brFirst")) (EFieldAccess (EVar "run") "brCount")) (EVar "i"))))))) (EFieldAccess (EVar "mi") "miBinders"))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (ELit (LString "binder ordinals differ from the module's declarations")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markedSitesFit" (TyFun (TyCon "String") (TyFun (TyCon "ModuleTrees") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvShape"))) (TyCon "Bool")))))
(DFunDef false "markedSitesFit" ((PVar "mid") (PVar "t") (PVar "rows")) (EBlock (DoLet false false (PVar "only") (EApp (EApp (EVar "arrayMake") (EFieldAccess (EVar "t") "mtEvCount")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (EVar "True")) (EVar "only")))) (EFieldAccess (EVar "t") "mtGrantOnly"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))))) (EFieldAccess (EVar "t") "mtLocalAbs")))) (EVar "omEmpty"))) (DoLet false false (PVar "covered") (ELam ((PVar "id") (PVar "shape") (PVar "name") (PVar "ok")) (EMatch (EVar "id") (arm (PCon "EvId" (PVar "owner") (PVar "i")) ((GBool (EBinOp ">=" (EVar "i") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "j") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "ok") (EBinOp "==" (EVar "owner") (EVar "mid"))) (EApp (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "t") "mtEvFirst")) (EFieldAccess (EVar "t") "mtEvCount")) (EVar "i"))) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "rows")) (arm (PCon "Some" (PVar "actual")) () (EBinOp "==" (EVar "actual") (EVar "shape"))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "==" (EVar "shape") (EVar "ShapeMany")) (EBinOp "||" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "only")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "plain")))))))))) (arm PWild () (EVar "ok"))))) (DoExpr (EApp (EApp (EApp (EVar "foldNamedEvidenceSites") (EVar "covered")) (EFieldAccess (EVar "t") "mtMarked")) (EVar "True")))))
(DTypeSig true "relocateTreeInterface" (TyFun (TyCon "String") (TyFun (TyCon "BinderRun") (TyFun (TyCon "BinderRun") (TyFun (TyCon "Int") (TyFun (TyCon "ModuleInterface") (TyFun (TyCon "ModuleTrees") (TyCon "ModuleInterface"))))))))
(DFunDef false "relocateTreeInterface" ((PVar "owner") (PVar "source") (PVar "target") (PVar "evidenceFirst") (PVar "mi") (PVar "trees")) (EBlock (DoLet false false (PVar "move") (ELam ((PVar "i")) (EBinOp "+" (EVar "evidenceFirst") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "trees") "mtEvFirst"))))) (DoLet false false (PVar "ev") (ELam ((PAs "evId" (PCon "EvId" (PVar "mid") (PVar "i")))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "evId") (EApp (EApp (EVar "EvId") (EVar "mid")) (EApp (EVar "move") (EVar "i")))))) (DoLet false false (PVar "binder") (ELam ((PAs "bid" (PCon "BinderId" PWild (PVar "i")))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "bid") (EApp (EApp (EVar "BinderId") (EVar "owner")) (EBinOp "+" (EFieldAccess (EVar "target") "brFirst") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "source") "brFirst"))))))) (DoLet false false (PVar "entry") (ELam ((PCon "EvEntry" (PVar "id") (PVar "value"))) (EApp (EApp (EVar "EvEntry") (EApp (EVar "ev") (EVar "id"))) (EVar "value")))) (DoLet false false (PVar "t") (ERecordUpdate (EVar "trees") ((fa "mtMarked" (EApp (EApp (EApp (EVar "mapTreeIds") (EVar "binder")) (EVar "ev")) (EFieldAccess (EVar "trees") "mtMarked"))) (fa "mtEvidence" (EApp (EApp (EVar "map") (EVar "entry")) (EFieldAccess (EVar "trees") "mtEvidence"))) (fa "mtEvFirst" (EVar "evidenceFirst")) (fa "mtGrantOccs" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "row"))) (ETuple (EApp (EVar "move") (EVar "i")) (EVar "row")))) (EFieldAccess (EVar "trees") "mtGrantOccs"))) (fa "mtGrantOnly" (EApp (EApp (EVar "map") (EVar "move")) (EFieldAccess (EVar "trees") "mtGrantOnly")))))) (DoExpr (ERecordUpdate (EVar "mi") ((fa "miTrees" (EApp (EVar "Some") (EVar "t"))) (fa "miEvTable" (EApp (EApp (EVar "map") (EVar "entry")) (EFieldAccess (EVar "mi") "miEvTable"))) (fa "miBinders" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ERecordUpdate (EVar "row") ((fa "brId" (EApp (EVar "binder") (EFieldAccess (EVar "row") "brId"))))))) (EFieldAccess (EVar "mi") "miBinders"))))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "EvId" true) (mem "EvEntry" true))))
(DUse false (UseGroup ("types" "module_interface") ((mem "ModuleInterface" true) (mem "ModuleKey" true) (mem "ModuleTrees" true))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "BinderRun" true) (mem "binderSpan" false) (mem "binderRunIs" false) (mem "mapTreeIds" false))))
(DUse false (UseGroup ("types" "evidence_coverage") ((mem "EvShape" true) (mem "evShapeOf" false) (mem "foldNamedEvidenceSites" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true))))
(DTypeSig false "inBlock" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inBlock" ((PVar "first") (PVar "size") (PVar "i")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (EVar "first")) (EBinOp "<" (EBinOp "-" (EVar "i") (EVar "first")) (EVar "size"))))
(DTypeSig false "maxBlock" (TyCon "Int"))
(DFunDef false "maxBlock" () (ELit (LInt 4194304)))
(DTypeSig true "treeIdProblem" (TyFun (TyCon "ModuleInterface") (TyFun (TyCon "ModuleTrees") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "treeIdProblem" ((PVar "mi") (PVar "t")) (EIf (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "mi") "miRow") "modId") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (EApp (EVar "Some") (ELit (LString "tree module differs from its key"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "t") "mtEvFirst") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "t") "mtEvCount") (ELit (LInt 0)))) (EBinOp ">" (EFieldAccess (EVar "t") "mtEvCount") (EVar "maxBlock"))) (EApp (EVar "Some") (ELit (LString "evidence block is out of range"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EFieldAccess (EVar "mi") "miKey") "mkModule")) (DoLet false false (PVar "inside") (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "t") "mtEvFirst")) (EFieldAccess (EVar "t") "mtEvCount"))) (DoLet false false (PVar "seen") (EApp (EApp (EVar "arrayMake") (EFieldAccess (EVar "t") "mtEvCount")) (EVar "None"))) (DoLet false false (PVar "claim") (ELam ((PCon "EvEntry" (PCon "EvId" (PVar "m") (PVar "i")) (PVar "value"))) (EIf (EBinOp "||" (EBinOp "/=" (EVar "m") (EVar "mid")) (EApp (EVar "not") (EApp (EVar "inside") (EVar "i")))) (EVar "False") (EBlock (DoLet false false (PVar "j") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (DoLet false false (PVar "used") (EApp (EVar "isSome") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EVar "Some") (EApp (EVar "evShapeOf") (EVar "value")))) (EVar "seen"))) (DoExpr (EApp (EVar "not") (EVar "used"))))))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "claim")) (EFieldAccess (EVar "mi") "miEvTable")) (EApp (EApp (EDictApp "all") (EVar "claim")) (EFieldAccess (EVar "t") "mtEvidence")))) (EApp (EVar "Some") (ELit (LString "evidence rows overlap or lie outside their module's block"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "row")) (EApp (EVar "inside") (EApp (EVar "fst") (EVar "row"))))) (EFieldAccess (EVar "t") "mtGrantOccs")) (EApp (EApp (EDictApp "all") (EVar "inside")) (EFieldAccess (EVar "t") "mtGrantOnly")))) (EApp (EVar "Some") (ELit (LString "grant occurrence lies outside the evidence block"))) (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "markedSitesFit") (EVar "mid")) (EVar "t")) (EVar "seen"))) (EApp (EVar "Some") (ELit (LString "marked site has no matching evidence in its module's block"))) (EMatch (EApp (EVar "binderSpan") (EFieldAccess (EVar "t") "mtMarked")) (arm (PCon "Some" (PVar "run")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "binderRunIs") (EVar "run")) (EFieldAccess (EVar "t") "mtMarked")) (EApp (EApp (EDictApp "all") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "brId") (arm (PCon "BinderId" (PVar "owner") (PVar "i")) () (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "owner") (EVar "mid")) (EBinOp "==" (EVar "owner") (ELit (LString "")))) (EApp (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "run") "brFirst")) (EFieldAccess (EVar "run") "brCount")) (EVar "i"))))))) (EFieldAccess (EVar "mi") "miBinders"))))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (ELit (LString "binder ordinals differ from the module's declarations")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "markedSitesFit" (TyFun (TyCon "String") (TyFun (TyCon "ModuleTrees") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "EvShape"))) (TyCon "Bool")))))
(DFunDef false "markedSitesFit" ((PVar "mid") (PVar "t") (PVar "rows")) (EBlock (DoLet false false (PVar "only") (EApp (EApp (EVar "arrayMake") (EFieldAccess (EVar "t") "mtEvCount")) (EVar "False"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (EVar "True")) (EVar "only")))) (EFieldAccess (EVar "t") "mtGrantOnly"))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))))) (EFieldAccess (EVar "t") "mtLocalAbs")))) (EVar "omEmpty"))) (DoLet false false (PVar "covered") (ELam ((PVar "id") (PVar "shape") (PVar "name") (PVar "ok")) (EMatch (EVar "id") (arm (PCon "EvId" (PVar "owner") (PVar "i")) ((GBool (EBinOp ">=" (EVar "i") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "j") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "t") "mtEvFirst"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "ok") (EBinOp "==" (EVar "owner") (EVar "mid"))) (EApp (EApp (EApp (EVar "inBlock") (EFieldAccess (EVar "t") "mtEvFirst")) (EFieldAccess (EVar "t") "mtEvCount")) (EVar "i"))) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "rows")) (arm (PCon "Some" (PVar "actual")) () (EBinOp "==" (EVar "actual") (EVar "shape"))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "==" (EVar "shape") (EVar "ShapeMany")) (EBinOp "||" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "only")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "plain")))))))))) (arm PWild () (EVar "ok"))))) (DoExpr (EApp (EApp (EApp (EVar "foldNamedEvidenceSites") (EVar "covered")) (EFieldAccess (EVar "t") "mtMarked")) (EVar "True")))))
(DTypeSig true "relocateTreeInterface" (TyFun (TyCon "String") (TyFun (TyCon "BinderRun") (TyFun (TyCon "BinderRun") (TyFun (TyCon "Int") (TyFun (TyCon "ModuleInterface") (TyFun (TyCon "ModuleTrees") (TyCon "ModuleInterface"))))))))
(DFunDef false "relocateTreeInterface" ((PVar "owner") (PVar "source") (PVar "target") (PVar "evidenceFirst") (PVar "mi") (PVar "trees")) (EBlock (DoLet false false (PVar "move") (ELam ((PVar "i")) (EBinOp "+" (EVar "evidenceFirst") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "trees") "mtEvFirst"))))) (DoLet false false (PVar "ev") (ELam ((PAs "evId" (PCon "EvId" (PVar "mid") (PVar "i")))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "evId") (EApp (EApp (EVar "EvId") (EVar "mid")) (EApp (EVar "move") (EVar "i")))))) (DoLet false false (PVar "binder") (ELam ((PAs "bid" (PCon "BinderId" PWild (PVar "i")))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "bid") (EApp (EApp (EVar "BinderId") (EVar "owner")) (EBinOp "+" (EFieldAccess (EVar "target") "brFirst") (EBinOp "-" (EVar "i") (EFieldAccess (EVar "source") "brFirst"))))))) (DoLet false false (PVar "entry") (ELam ((PCon "EvEntry" (PVar "id") (PVar "value"))) (EApp (EApp (EVar "EvEntry") (EApp (EVar "ev") (EVar "id"))) (EVar "value")))) (DoLet false false (PVar "t") (ERecordUpdate (EVar "trees") ((fa "mtMarked" (EApp (EApp (EApp (EVar "mapTreeIds") (EVar "binder")) (EVar "ev")) (EFieldAccess (EVar "trees") "mtMarked"))) (fa "mtEvidence" (EApp (EApp (EMethodRef "map") (EVar "entry")) (EFieldAccess (EVar "trees") "mtEvidence"))) (fa "mtEvFirst" (EVar "evidenceFirst")) (fa "mtGrantOccs" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "row"))) (ETuple (EApp (EVar "move") (EVar "i")) (EVar "row")))) (EFieldAccess (EVar "trees") "mtGrantOccs"))) (fa "mtGrantOnly" (EApp (EApp (EMethodRef "map") (EVar "move")) (EFieldAccess (EVar "trees") "mtGrantOnly")))))) (DoExpr (ERecordUpdate (EVar "mi") ((fa "miTrees" (EApp (EVar "Some") (EVar "t"))) (fa "miEvTable" (EApp (EApp (EMethodRef "map") (EVar "entry")) (EFieldAccess (EVar "mi") "miEvTable"))) (fa "miBinders" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ERecordUpdate (EVar "row") ((fa "brId" (EApp (EVar "binder") (EFieldAccess (EVar "row") "brId"))))))) (EFieldAccess (EVar "mi") "miBinders"))))))))
