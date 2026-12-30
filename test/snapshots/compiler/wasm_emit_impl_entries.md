# META
source_lines=189
stages=DESUGAR,MARK
# SOURCE
-- The impl entries of a program as the Wasm emitter reads them: their parts, the
-- groups they are emitted in, and the buckets a dispatch site looks them up in.

import backend.wasm_symbol_names as WN
import frontend.ast.{Pat(..), Route(..)}
import ir.core_ir.{
  CClause(..), CExpr(..), CImplBody(..), CImplEntry(..), ImplSym(..),
  MethodEvidence(..), entryTag, leadingDictParams, receiverEvidence
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omMapValues}
import support.util.{filterList, lenKey, listLen, maxI, reverseL}
import backend.impl_groups.{ImplClauseGroup(..)}
import backend.emit_plan.{MethodSlot(..), SlotCallee(..)}

-- the word of the interface an entry implements, as a `CMethod` occurrence carries it
implEntryIfaceWordW : CImplEntry -> String
implEntryIfaceWordW (CImplEntry _ _ _ (CImplTagged _ _ iface _ _ _ _)) = iface
implEntryIfaceWordW (CImplEntry _ _ _ (CImplDefault ifaceWord _ _ _ _ _ _)) =
  ifaceWord

implEntryKeyW : CImplEntry -> String
implEntryKeyW (CImplEntry _ _ _ (CImplTagged _ k _ _ _ _ _)) = k
implEntryKeyW (CImplEntry _ _ _ (CImplDefault _ _ k _ _ _ _)) = k

implEntryPatsW : CImplEntry -> List Pat
implEntryPatsW (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ pats _)) = pats
implEntryPatsW (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ pats _)) = pats

-- does [entry] answer to the route word [word]?  A word names exactly one instance.
export
implEntryAnswersW : String -> CImplEntry -> Bool
implEntryAnswersW word entry = implEntryKeyW entry == word

-- the entries of the interface an occurrence resolved to (`""`: none recorded, and
-- nothing is narrowed), so two interfaces' same-spelled methods are never candidates
-- for one another
export
narrowByIfaceW : String -> List CImplEntry -> List CImplEntry
narrowByIfaceW "" entries = entries
narrowByIfaceW iface entries =
  filterList (ent => implEntryIfaceWordW ent == iface) entries

-- A dispatch site reads its bucket of this index, which preserves input order.
-- The separate plan partition supplies the emitted physical groups.
-- method name of an impl entry (field 1 — the interface method it implements).
implEntryMethod : CImplEntry -> String
implEntryMethod (CImplEntry n _ _ _) = n

export
orEmptyEntriesW : Option (List CImplEntry) -> List CImplEntry
orEmptyEntriesW (Some xs) = xs
orEmptyEntriesW None = []

-- the entries by site, in the program's order at each
export
groupImplsBySiteW : List CImplEntry -> OrdMap (List CImplEntry)
groupImplsBySiteW entries =
  omMapValues reverseL (foldImplsBySiteW entries omEmpty)

foldImplsBySiteW : List CImplEntry ->
  OrdMap (List CImplEntry) ->
  OrdMap (List CImplEntry)
foldImplsBySiteW [] m = m
foldImplsBySiteW (e :: rest) m =
  let k = implSiteKeyW (implEntryMethod e) (implEntryKeyW e)
  foldImplsBySiteW rest (omInsert k (e :: orEmptyEntriesW (omLookup k m)) m)

-- What an impl bucket is keyed by: a method and the instance key a site has for
-- it (`implEntryAnswersW`).
export
implSiteKeyW : String -> String -> String
implSiteKeyW method tag = lenKey method ++ tag

-- The leading dictionaries a static call to [ent] passes after its method-level
-- ones (llvm_emit's `staticEntryDictRoutes`): a supplied method's kept `requires`,
-- or an inherited default's RECEIVER, the selected instance's dictionary built from
-- the site's word, `requires` routes and the supers the route carries for this case.
export
staticEntryDictRoutesW : CImplEntry -> MethodEvidence -> List Route
staticEntryDictRoutesW ent ev =
  if isInheritedEntryW ent then
    ev.meContext ++ [receiverEvidence ev]
  else
    takeRoutesW
      (implLeadingDictCountOfEntryW ent)
      (ev.meContext ++ ev.mePrereqs)

-- an inherited default's per-instance entry
isInheritedEntryW : CImplEntry -> Bool
isInheritedEntryW (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ _)) = True
isInheritedEntryW _ = False

implLeadingDictCountOfEntryW : CImplEntry -> Int
implLeadingDictCountOfEntryW ent = leadingDictParams (implEntryPatsW ent)

-- `take n` for a route list (no stdlib `take` in scope here).
takeRoutesW : Int -> List Route -> List Route
takeRoutesW n _
  | n <= 0 = []
takeRoutesW _ [] = []
takeRoutesW n (r :: rest) = r :: takeRoutesW (n - 1) rest

-- the leading dictionaries impl group [g]'s define takes for [slot]: the
-- method-level ones, then an inherited default's receiver or the instance's
-- `requires`
export
leadingDictsW : MethodSlot -> SlotCallee -> ImplG -> Int
leadingDictsW slot callee (ImplG _ _ _ _ clauses _) =
  let leading = match clauses
    (CClause pats _) :: _ => leadingDictParams pats
    [] => 0
  slot.contextDicts
    + (if callee.inherited then 1 else maxI 0 (leading - slot.contextDicts))

-- the number of values impl group [g]'s define takes
export
ownValuesW : MethodSlot -> SlotCallee -> ImplG -> Int
ownValuesW slot callee (g@(ImplG _ _ _ total _ _)) =
  maxI 0 (total - leadingDictsW slot callee g)

-- The function symbol of one exact entry, composed from its stamp
-- (`core_ir_lower.stampImplSymbols`): a supplied method's `mdk_impl_<symTag>_<method>`,
-- or an inherited default's per-instance `mdk_default_<iface>_<method>_<key>`.
export
implEntrySymW : String -> CImplEntry -> String
implEntrySymW method (CImplEntry _ _ _ (CImplTagged _ _ _ (ImplSym tag _ _) _ _ _)) =
  implFnSymOfTag tag method
implEntrySymW method (CImplEntry _ _ _ (CImplDefault _ _ _ (ImplSym _ ifaceTag keyTag) _ _ _)) =
  WN.wasmName (WN.WDefaultMethod ifaceTag method keyTag)

-- build the symbol from an entry's stamped symbol tag
implFnSymOfTag : String -> String -> String
implFnSymOfTag symTag method = WN.wasmName (WN.WImplMethod symTag method)

-- The clauses of one method of one instance: the method, the tag of the instance's head
-- type, the instance's key, the arity, the clauses, and the function's name.
public export data ImplG = ImplG String String String Int (List CClause) String

indexImplGroupEntriesW : List CImplEntry ->
  Int ->
  OrdMap CImplEntry ->
  OrdMap CImplEntry
indexImplGroupEntriesW [] _ acc = acc
indexImplGroupEntriesW (entry :: rest) i acc =
  indexImplGroupEntriesW rest (i + 1) (omInsert (intToString i) entry acc)

export
resolveImplGroupsW : List CImplEntry -> List ImplClauseGroup -> List ImplG
resolveImplGroupsW entries groups =
  let index = indexImplGroupEntriesW entries 0 omEmpty
  map (resolveImplGroupW index) groups

resolveImplGroupW : OrdMap CImplEntry -> ImplClauseGroup -> ImplG
resolveImplGroupW index group =
  let entries =
    map
      (i =>
        optionOrPanic
          "wasm: invalid impl group ordinal"
          (omLookup (intToString i) index))
      group.indices
  match entries
    ent :: _ =>
      let clauses =
        map
          (entry =>
            CClause
              (implEntryPatsW entry)
              (implBodyExprW (implEntryBodyW entry)))
          entries
      ImplG
        group.method
        (entryTag ent)
        group.key
        (implGroupArity clauses)
        clauses
        (implEntrySymW group.method ent)
    [] => panic "wasm: empty impl group"

implBodyExprW : CImplBody -> CExpr
implBodyExprW (CImplTagged _ _ _ _ _ _ e) = e
implBodyExprW (CImplDefault _ _ _ _ _ _ e) = e

implEntryBodyW : CImplEntry -> CImplBody
implEntryBodyW (CImplEntry _ _ _ body) = body

implGroupArity : List CClause -> Int
implGroupArity ((CClause pats _) :: _) = listLen pats
implGroupArity [] = 0
# DESUGAR
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "ImplSym" true) (mem "MethodEvidence" true) (mem "entryTag" false) (mem "leadingDictParams" false) (mem "receiverEvidence" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "lenKey" false) (mem "listLen" false) (mem "maxI" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" true))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" true))))
(DTypeSig false "implEntryIfaceWordW" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryIfaceWordW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "implEntryIfaceWordW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "ifaceWord") PWild PWild PWild PWild PWild PWild))) (EVar "ifaceWord"))
(DTypeSig false "implEntryKeyW" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryKeyW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild (PVar "k") PWild PWild PWild PWild PWild))) (EVar "k"))
(DFunDef false "implEntryKeyW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "k") PWild PWild PWild PWild))) (EVar "k"))
(DTypeSig false "implEntryPatsW" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "implEntryPatsW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DFunDef false "implEntryPatsW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DTypeSig true "implEntryAnswersW" (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))
(DFunDef false "implEntryAnswersW" ((PVar "word") (PVar "entry")) (EBinOp "==" (EApp (EVar "implEntryKeyW") (EVar "entry")) (EVar "word")))
(DTypeSig true "narrowByIfaceW" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowByIfaceW" ((PLit (LString "")) (PVar "entries")) (EVar "entries"))
(DFunDef false "narrowByIfaceW" ((PVar "iface") (PVar "entries")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryIfaceWordW") (EVar "ent")) (EVar "iface")))) (EVar "entries")))
(DTypeSig false "implEntryMethod" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethod" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "orEmptyEntriesW" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyApp (TyCon "List") (TyCon "CImplEntry"))))
(DFunDef false "orEmptyEntriesW" ((PCon "Some" (PVar "xs"))) (EVar "xs"))
(DFunDef false "orEmptyEntriesW" ((PCon "None")) (EListLit))
(DTypeSig true "groupImplsBySiteW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "groupImplsBySiteW" ((PVar "entries")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EVar "foldImplsBySiteW") (EVar "entries")) (EVar "omEmpty"))))
(DTypeSig false "foldImplsBySiteW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "foldImplsBySiteW" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldImplsBySiteW" ((PCons (PVar "e") (PVar "rest")) (PVar "m")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "implSiteKeyW") (EApp (EVar "implEntryMethod") (EVar "e"))) (EApp (EVar "implEntryKeyW") (EVar "e")))) (DoExpr (EApp (EApp (EVar "foldImplsBySiteW") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "e") (EApp (EVar "orEmptyEntriesW") (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EVar "m"))))))
(DTypeSig true "implSiteKeyW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implSiteKeyW" ((PVar "method") (PVar "tag")) (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "tag")))
(DTypeSig true "staticEntryDictRoutesW" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "staticEntryDictRoutesW" ((PVar "ent") (PVar "ev")) (EIf (EApp (EVar "isInheritedEntryW") (EVar "ent")) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EListLit (EApp (EVar "receiverEvidence") (EVar "ev")))) (EApp (EApp (EVar "takeRoutesW") (EApp (EVar "implLeadingDictCountOfEntryW") (EVar "ent"))) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EFieldAccess (EVar "ev") "mePrereqs")))))
(DTypeSig false "isInheritedEntryW" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "isInheritedEntryW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "isInheritedEntryW" (PWild) (EVar "False"))
(DTypeSig false "implLeadingDictCountOfEntryW" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "implLeadingDictCountOfEntryW" ((PVar "ent")) (EApp (EVar "leadingDictParams") (EApp (EVar "implEntryPatsW") (EVar "ent"))))
(DTypeSig false "takeRoutesW" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "takeRoutesW" ((PVar "n") PWild) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "takeRoutesW" (PWild (PList)) (EListLit))
(DFunDef false "takeRoutesW" ((PVar "n") (PCons (PVar "r") (PVar "rest"))) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "takeRoutesW") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "leadingDictsW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyCon "Int")))))
(DFunDef false "leadingDictsW" ((PVar "slot") (PVar "callee") (PCon "ImplG" PWild PWild PWild PWild (PVar "clauses") PWild)) (EBlock (DoLet false false (PVar "leading") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoExpr (EBinOp "+" (EFieldAccess (EVar "slot") "contextDicts") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EBinOp "-" (EVar "leading") (EFieldAccess (EVar "slot") "contextDicts"))))))))
(DTypeSig true "ownValuesW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyCon "Int")))))
(DFunDef false "ownValuesW" ((PVar "slot") (PVar "callee") (PAs "g" (PCon "ImplG" PWild PWild PWild (PVar "total") PWild PWild))) (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (EApp (EApp (EApp (EVar "leadingDictsW") (EVar "slot")) (EVar "callee")) (EVar "g")))))
(DTypeSig true "implEntrySymW" (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "String"))))
(DFunDef false "implEntrySymW" ((PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EApp (EApp (EVar "implFnSymOfTag") (EVar "tag")) (EVar "method")))
(DFunDef false "implEntrySymW" ((PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PCon "ImplSym" PWild (PVar "ifaceTag") (PVar "keyTag")) PWild PWild PWild))) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WDefaultMethod") (EVar "ifaceTag")) (EVar "method")) (EVar "keyTag"))))
(DTypeSig false "implFnSymOfTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implFnSymOfTag" ((PVar "symTag") (PVar "method")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WImplMethod") (EVar "symTag")) (EVar "method"))))
(DData Public "ImplG" () ((variant "ImplG" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "String")))) ())
(DTypeSig false "indexImplGroupEntriesW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "CImplEntry"))))))
(DFunDef false "indexImplGroupEntriesW" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "indexImplGroupEntriesW" ((PCons (PVar "entry") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "indexImplGroupEntriesW") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (EVar "entry")) (EVar "acc"))))
(DTypeSig true "resolveImplGroupsW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "ImplClauseGroup")) (TyApp (TyCon "List") (TyCon "ImplG")))))
(DFunDef false "resolveImplGroupsW" ((PVar "entries") (PVar "groups")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EApp (EVar "indexImplGroupEntriesW") (EVar "entries")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "resolveImplGroupW") (EVar "index"))) (EVar "groups")))))
(DTypeSig false "resolveImplGroupW" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyCon "ImplG"))))
(DFunDef false "resolveImplGroupW" ((PVar "index") (PVar "group")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "wasm: invalid impl group ordinal"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EVar "index"))))) (EFieldAccess (EVar "group") "indices"))) (DoExpr (EMatch (EVar "entries") (arm (PCons (PVar "ent") PWild) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "CClause") (EApp (EVar "implEntryPatsW") (EVar "entry"))) (EApp (EVar "implBodyExprW") (EApp (EVar "implEntryBodyW") (EVar "entry")))))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplG") (EFieldAccess (EVar "group") "method")) (EApp (EVar "entryTag") (EVar "ent"))) (EFieldAccess (EVar "group") "key")) (EApp (EVar "implGroupArity") (EVar "clauses"))) (EVar "clauses")) (EApp (EApp (EVar "implEntrySymW") (EFieldAccess (EVar "group") "method")) (EVar "ent")))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "wasm: empty impl group"))))))))
(DTypeSig false "implBodyExprW" (TyFun (TyCon "CImplBody") (TyCon "CExpr")))
(DFunDef false "implBodyExprW" ((PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "e"))) (EVar "e"))
(DFunDef false "implBodyExprW" ((PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "implEntryBodyW" (TyFun (TyCon "CImplEntry") (TyCon "CImplBody")))
(DFunDef false "implEntryBodyW" ((PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "implGroupArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "implGroupArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "implGroupArity" ((PList)) (ELit (LInt 0)))
# MARK
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CClause" true) (mem "CExpr" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "ImplSym" true) (mem "MethodEvidence" true) (mem "entryTag" false) (mem "leadingDictParams" false) (mem "receiverEvidence" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "lenKey" false) (mem "listLen" false) (mem "maxI" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" true))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" true))))
(DTypeSig false "implEntryIfaceWordW" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryIfaceWordW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "implEntryIfaceWordW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "ifaceWord") PWild PWild PWild PWild PWild PWild))) (EVar "ifaceWord"))
(DTypeSig false "implEntryKeyW" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryKeyW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild (PVar "k") PWild PWild PWild PWild PWild))) (EVar "k"))
(DFunDef false "implEntryKeyW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "k") PWild PWild PWild PWild))) (EVar "k"))
(DTypeSig false "implEntryPatsW" (TyFun (TyCon "CImplEntry") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "implEntryPatsW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DFunDef false "implEntryPatsW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") PWild))) (EVar "pats"))
(DTypeSig true "implEntryAnswersW" (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "Bool"))))
(DFunDef false "implEntryAnswersW" ((PVar "word") (PVar "entry")) (EBinOp "==" (EApp (EVar "implEntryKeyW") (EVar "entry")) (EVar "word")))
(DTypeSig true "narrowByIfaceW" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "narrowByIfaceW" ((PLit (LString "")) (PVar "entries")) (EVar "entries"))
(DFunDef false "narrowByIfaceW" ((PVar "iface") (PVar "entries")) (EApp (EApp (EVar "filterList") (ELam ((PVar "ent")) (EBinOp "==" (EApp (EVar "implEntryIfaceWordW") (EVar "ent")) (EVar "iface")))) (EVar "entries")))
(DTypeSig false "implEntryMethod" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethod" ((PCon "CImplEntry" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "orEmptyEntriesW" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyApp (TyCon "List") (TyCon "CImplEntry"))))
(DFunDef false "orEmptyEntriesW" ((PCon "Some" (PVar "xs"))) (EVar "xs"))
(DFunDef false "orEmptyEntriesW" ((PCon "None")) (EListLit))
(DTypeSig true "groupImplsBySiteW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "groupImplsBySiteW" ((PVar "entries")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EVar "foldImplsBySiteW") (EVar "entries")) (EVar "omEmpty"))))
(DTypeSig false "foldImplsBySiteW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "foldImplsBySiteW" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldImplsBySiteW" ((PCons (PVar "e") (PVar "rest")) (PVar "m")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "implSiteKeyW") (EApp (EVar "implEntryMethod") (EVar "e"))) (EApp (EVar "implEntryKeyW") (EVar "e")))) (DoExpr (EApp (EApp (EVar "foldImplsBySiteW") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "e") (EApp (EVar "orEmptyEntriesW") (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EVar "m"))))))
(DTypeSig true "implSiteKeyW" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implSiteKeyW" ((PVar "method") (PVar "tag")) (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "tag")))
(DTypeSig true "staticEntryDictRoutesW" (TyFun (TyCon "CImplEntry") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "staticEntryDictRoutesW" ((PVar "ent") (PVar "ev")) (EIf (EApp (EVar "isInheritedEntryW") (EVar "ent")) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EListLit (EApp (EVar "receiverEvidence") (EVar "ev")))) (EApp (EApp (EVar "takeRoutesW") (EApp (EVar "implLeadingDictCountOfEntryW") (EVar "ent"))) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EFieldAccess (EVar "ev") "mePrereqs")))))
(DTypeSig false "isInheritedEntryW" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "isInheritedEntryW" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "isInheritedEntryW" (PWild) (EVar "False"))
(DTypeSig false "implLeadingDictCountOfEntryW" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "implLeadingDictCountOfEntryW" ((PVar "ent")) (EApp (EVar "leadingDictParams") (EApp (EVar "implEntryPatsW") (EVar "ent"))))
(DTypeSig false "takeRoutesW" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "takeRoutesW" ((PVar "n") PWild) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "takeRoutesW" (PWild (PList)) (EListLit))
(DFunDef false "takeRoutesW" ((PVar "n") (PCons (PVar "r") (PVar "rest"))) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "takeRoutesW") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "leadingDictsW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyCon "Int")))))
(DFunDef false "leadingDictsW" ((PVar "slot") (PVar "callee") (PCon "ImplG" PWild PWild PWild PWild (PVar "clauses") PWild)) (EBlock (DoLet false false (PVar "leading") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm (PList) () (ELit (LInt 0))))) (DoExpr (EBinOp "+" (EFieldAccess (EVar "slot") "contextDicts") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EBinOp "-" (EVar "leading") (EFieldAccess (EVar "slot") "contextDicts"))))))))
(DTypeSig true "ownValuesW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyCon "Int")))))
(DFunDef false "ownValuesW" ((PVar "slot") (PVar "callee") (PAs "g" (PCon "ImplG" PWild PWild PWild (PVar "total") PWild PWild))) (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EBinOp "-" (EVar "total") (EApp (EApp (EApp (EVar "leadingDictsW") (EVar "slot")) (EVar "callee")) (EVar "g")))))
(DTypeSig true "implEntrySymW" (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "String"))))
(DFunDef false "implEntrySymW" ((PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild (PCon "ImplSym" (PVar "tag") PWild PWild) PWild PWild PWild))) (EApp (EApp (EVar "implFnSymOfTag") (EVar "tag")) (EVar "method")))
(DFunDef false "implEntrySymW" ((PVar "method") (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild (PCon "ImplSym" PWild (PVar "ifaceTag") (PVar "keyTag")) PWild PWild PWild))) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WDefaultMethod") (EVar "ifaceTag")) (EVar "method")) (EVar "keyTag"))))
(DTypeSig false "implFnSymOfTag" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implFnSymOfTag" ((PVar "symTag") (PVar "method")) (EApp (EVar "WN.wasmName") (EApp (EApp (EVar "WN.WImplMethod") (EVar "symTag")) (EVar "method"))))
(DData Public "ImplG" () ((variant "ImplG" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "String")))) ())
(DTypeSig false "indexImplGroupEntriesW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyApp (TyCon "OrdMap") (TyCon "CImplEntry"))))))
(DFunDef false "indexImplGroupEntriesW" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "indexImplGroupEntriesW" ((PCons (PVar "entry") (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "indexImplGroupEntriesW") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (EVar "entry")) (EVar "acc"))))
(DTypeSig true "resolveImplGroupsW" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "ImplClauseGroup")) (TyApp (TyCon "List") (TyCon "ImplG")))))
(DFunDef false "resolveImplGroupsW" ((PVar "entries") (PVar "groups")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EApp (EVar "indexImplGroupEntriesW") (EVar "entries")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "resolveImplGroupW") (EMethodRef "index"))) (EVar "groups")))))
(DTypeSig false "resolveImplGroupW" (TyFun (TyApp (TyCon "OrdMap") (TyCon "CImplEntry")) (TyFun (TyCon "ImplClauseGroup") (TyCon "ImplG"))))
(DFunDef false "resolveImplGroupW" ((PVar "index") (PVar "group")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "wasm: invalid impl group ordinal"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EMethodRef "index"))))) (EFieldAccess (EVar "group") "indices"))) (DoExpr (EMatch (EVar "entries") (arm (PCons (PVar "ent") PWild) () (EBlock (DoLet false false (PVar "clauses") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "CClause") (EApp (EVar "implEntryPatsW") (EVar "entry"))) (EApp (EVar "implBodyExprW") (EApp (EVar "implEntryBodyW") (EVar "entry")))))) (EVar "entries"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplG") (EFieldAccess (EVar "group") "method")) (EApp (EVar "entryTag") (EVar "ent"))) (EFieldAccess (EVar "group") "key")) (EApp (EVar "implGroupArity") (EVar "clauses"))) (EVar "clauses")) (EApp (EApp (EVar "implEntrySymW") (EFieldAccess (EVar "group") "method")) (EVar "ent")))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "wasm: empty impl group"))))))))
(DTypeSig false "implBodyExprW" (TyFun (TyCon "CImplBody") (TyCon "CExpr")))
(DFunDef false "implBodyExprW" ((PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "e"))) (EVar "e"))
(DFunDef false "implBodyExprW" ((PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "e"))) (EVar "e"))
(DTypeSig false "implEntryBodyW" (TyFun (TyCon "CImplEntry") (TyCon "CImplBody")))
(DFunDef false "implEntryBodyW" ((PCon "CImplEntry" PWild PWild PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "implGroupArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "implGroupArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "implGroupArity" ((PList)) (ELit (LInt 0)))
