# META
source_lines=115
stages=DESUGAR,MARK
# SOURCE
-- Records and variants with named fields: building one, reading a field and
-- updating fields.

import eval.abort.{updateEvalLoc, runtimePanic}
import eval.constructors.{ctorFieldOrdersRef, namedCtorFields}
import eval.render.{ppValue}
import eval.value.{Value(..)}
import frontend.ast.{Loc}
import list.{zipWith}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{omLookup}
import support.util.{lookupAssoc}
import types.private_mangle.{displayCtorName}

-- A named-field constructor (registered in ctorFieldOrdersRef) builds the same
-- positional VCon its positional application builds, the field assignments
-- reordered into declaration order, so every reader sees one shape however the
-- value was built.  A constructor the table does not hold builds a VRecord.
export
recordCreateValue : String -> List (String, Value e) -> Value e
recordCreateValue name assigns = match omLookup name !ctorFieldOrdersRef
  Some order => VCon name (recordCreateVals order assigns)
  None => VRecord name assigns

recordCreateVals : List String -> List (String, Value e) -> List (Value e)
recordCreateVals fields assigns = go fields
  where
    go [] = []
    go (f :: fs) = match lookupAssoc f assigns
      Some v => v :: go fs
      None => panic ("missing field: " ++ f)

export
evalRecordUpdate : Value e -> List (String, Value e) -> Value e
evalRecordUpdate (VRecord name existing) updates =
  VRecord name (map (mergeField updates) existing)
evalRecordUpdate (VCon name vals) updates =
  match omLookup name !ctorFieldOrdersRef
    Some order => VCon name (applyVariantUpdates updates order vals)
    None => panic "record update on non-record"
evalRecordUpdate _ _ = panic "record update on non-record"

mergeField : List (String, Value e) -> (String, Value e) -> (String, Value e)
mergeField updates (k, v) = match lookupAssoc k updates
  Some v2 => (k, v2)
  None => (k, v)

-- The update `Con {..}` met a value built by another constructor: E-VARIANT-UPDATE at
-- [site], the start of the update's base, naming the constructor the update requires.
export
variantUpdateMiss : Loc -> String -> a
variantUpdateMiss site con =
  updateEvalLoc site
  runtimePanic
    EVariantUpdateMiss
    "variant update expects a value built by constructor \{displayCtorName con}"

-- The base of an update `Con {..}`, checked before the replacements are evaluated, as the
-- Core decision does.
export
variantReceiver : Loc -> String -> Value e -> Value e
variantReceiver site con (v@(VCon con' _ | VRecord con' _))
  | con /= con' = variantUpdateMiss site con
  | otherwise = v
variantReceiver _ _ v = v

-- The variant [v] with [updates] in place of its fields of those names.
export
evalVariantUpdate : String -> Value e -> List (String, Value e) -> Value e
evalVariantUpdate con (VCon _ vals) updates =
  VCon con (applyVariantUpdates updates (ctorFieldOrderFor con) vals)
-- A constructor `ctorFieldOrdersRef` does not hold builds a `VRecord`
-- (`recordCreateValue`); mirror `evalRecordUpdate`'s merge, keeping the tag.
evalVariantUpdate _ (VRecord con' fields) updates =
  VRecord con' (map (mergeField updates) fields)
evalVariantUpdate con v _ =
  panic "evalVariantUpdate: not a constructor: \{con} got \{ppValue v}"

ctorFieldOrderFor : String -> List String
ctorFieldOrderFor con = match omLookup con !ctorFieldOrdersRef
  Some fs => fs
  None => panic ("evalVariantUpdate: unknown constructor " ++ con)

applyVariantUpdates : List (String, Value e) ->
  List String ->
  List (Value e) ->
  List (Value e)
applyVariantUpdates updates fs vs = zipWith (applyFieldUpdate updates) fs vs

applyFieldUpdate : List (String, Value e) -> String -> Value e -> Value e
applyFieldUpdate updates field old = optionOr old (lookupAssoc field updates)

export
evalValueField : Value e -> Value e
evalValueField (VRef cell) = !cell
evalValueField (VRecord _ fields) =
  optionOrPanic "record has no field 'value'" (lookupAssoc "value" fields)
evalValueField (VCon name vals) = match namedCtorFields name vals
  Some fields =>
    optionOrPanic "record has no field 'value'" (lookupAssoc "value" fields)
  None => panic "field access on non-record/ref"
evalValueField _ = panic "field access on non-record/ref"

export
evalField : Value e -> String -> Value e
evalField (VRecord _ fields) field = fieldOr fields field
evalField (VCon name vals) field = match namedCtorFields name vals
  Some fields => fieldOr fields field
  None => panic "field access on non-record"
evalField _ _ = panic "field access on non-record"

fieldOr : List (String, Value e) -> String -> Value e
fieldOr fields field = match lookupAssoc field fields
  Some v => v
  None => panic ("unknown field: " ++ field)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "updateEvalLoc" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorFieldOrdersRef" false) (mem "namedCtorFields" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DTypeSig true "recordCreateValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "recordCreateValue" ((PVar "name") (PVar "assigns")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EApp (EVar "recordCreateVals") (EVar "order")) (EVar "assigns")))) (arm (PCon "None") () (EApp (EApp (EVar "VRecord") (EVar "name")) (EVar "assigns")))))
(DTypeSig false "recordCreateVals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "recordCreateVals" ((PVar "fields") (PVar "assigns")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "f") (PVar "fs"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "assigns")) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "fs")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "missing field: ")) (EVar "f")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig true "evalRecordUpdate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalRecordUpdate" ((PCon "VRecord" (PVar "name") (PVar "existing")) (PVar "updates")) (EApp (EApp (EVar "VRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mergeField") (EVar "updates"))) (EVar "existing"))))
(DFunDef false "evalRecordUpdate" ((PCon "VCon" (PVar "name") (PVar "vals")) (PVar "updates")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EApp (EApp (EVar "applyVariantUpdates") (EVar "updates")) (EVar "order")) (EVar "vals")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "record update on non-record"))))))
(DFunDef false "evalRecordUpdate" (PWild PWild) (EApp (EVar "panic") (ELit (LString "record update on non-record"))))
(DTypeSig false "mergeField" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "mergeField" ((PVar "updates") (PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "updates")) (arm (PCon "Some" (PVar "v2")) () (ETuple (EVar "k") (EVar "v2"))) (arm (PCon "None") () (ETuple (EVar "k") (EVar "v")))))
(DTypeSig true "variantUpdateMiss" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "variantUpdateMiss" ((PVar "site") (PVar "con")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "EVariantUpdateMiss")) (EBinOp "++" (EBinOp "++" (ELit (LString "variant update expects a value built by constructor ")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "con")))) (ELit (LString "")))))))
(DTypeSig true "variantReceiver" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "variantReceiver" ((PVar "site") (PVar "con") (PAs "v" (POr (PCon "VCon" (PVar "con'") PWild) (PCon "VRecord" (PVar "con'") PWild)))) (EIf (EBinOp "/=" (EVar "con") (EVar "con'")) (EApp (EApp (EVar "variantUpdateMiss") (EVar "site")) (EVar "con")) (EIf (EVar "otherwise") (EVar "v") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "variantReceiver" (PWild PWild (PVar "v")) (EVar "v"))
(DTypeSig true "evalVariantUpdate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalVariantUpdate" ((PVar "con") (PCon "VCon" PWild (PVar "vals")) (PVar "updates")) (EApp (EApp (EVar "VCon") (EVar "con")) (EApp (EApp (EApp (EVar "applyVariantUpdates") (EVar "updates")) (EApp (EVar "ctorFieldOrderFor") (EVar "con"))) (EVar "vals"))))
(DFunDef false "evalVariantUpdate" (PWild (PCon "VRecord" (PVar "con'") (PVar "fields")) (PVar "updates")) (EApp (EApp (EVar "VRecord") (EVar "con'")) (EApp (EApp (EVar "map") (EApp (EVar "mergeField") (EVar "updates"))) (EVar "fields"))))
(DFunDef false "evalVariantUpdate" ((PVar "con") (PVar "v") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "evalVariantUpdate: not a constructor: ")) (EApp (EVar "$core.display") (EVar "con"))) (ELit (LString " got "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "v")))) (ELit (LString "")))))
(DTypeSig false "ctorFieldOrderFor" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ctorFieldOrderFor" ((PVar "con")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "con")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "fs")) () (EVar "fs")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "evalVariantUpdate: unknown constructor ")) (EVar "con"))))))
(DTypeSig false "applyVariantUpdates" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyVariantUpdates" ((PVar "updates") (PVar "fs") (PVar "vs")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "applyFieldUpdate") (EVar "updates"))) (EVar "fs")) (EVar "vs")))
(DTypeSig false "applyFieldUpdate" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyFieldUpdate" ((PVar "updates") (PVar "field") (PVar "old")) (EApp (EApp (EVar "optionOr") (EVar "old")) (EApp (EApp (EVar "lookupAssoc") (EVar "field")) (EVar "updates"))))
(DTypeSig true "evalValueField" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "evalValueField" ((PCon "VRef" (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DFunDef false "evalValueField" ((PCon "VRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "record has no field 'value'"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "value"))) (EVar "fields"))))
(DFunDef false "evalValueField" ((PCon "VCon" (PVar "name") (PVar "vals"))) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vals")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EVar "optionOrPanic") (ELit (LString "record has no field 'value'"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "value"))) (EVar "fields")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "field access on non-record/ref"))))))
(DFunDef false "evalValueField" (PWild) (EApp (EVar "panic") (ELit (LString "field access on non-record/ref"))))
(DTypeSig true "evalField" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalField" ((PCon "VRecord" PWild (PVar "fields")) (PVar "field")) (EApp (EApp (EVar "fieldOr") (EVar "fields")) (EVar "field")))
(DFunDef false "evalField" ((PCon "VCon" (PVar "name") (PVar "vals")) (PVar "field")) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vals")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EVar "fieldOr") (EVar "fields")) (EVar "field"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "field access on non-record"))))))
(DFunDef false "evalField" (PWild PWild) (EApp (EVar "panic") (ELit (LString "field access on non-record"))))
(DTypeSig false "fieldOr" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fieldOr" ((PVar "fields") (PVar "field")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "field")) (EVar "fields")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unknown field: ")) (EVar "field"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "updateEvalLoc" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "constructors") ((mem "ctorFieldOrdersRef" false) (mem "namedCtorFields" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DTypeSig true "recordCreateValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "recordCreateValue" ((PVar "name") (PVar "assigns")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EApp (EVar "recordCreateVals") (EVar "order")) (EVar "assigns")))) (arm (PCon "None") () (EApp (EApp (EVar "VRecord") (EVar "name")) (EVar "assigns")))))
(DTypeSig false "recordCreateVals" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "recordCreateVals" ((PVar "fields") (PVar "assigns")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "f") (PVar "fs"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "assigns")) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "fs")))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "missing field: ")) (EVar "f")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig true "evalRecordUpdate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalRecordUpdate" ((PCon "VRecord" (PVar "name") (PVar "existing")) (PVar "updates")) (EApp (EApp (EVar "VRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mergeField") (EVar "updates"))) (EVar "existing"))))
(DFunDef false "evalRecordUpdate" ((PCon "VCon" (PVar "name") (PVar "vals")) (PVar "updates")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "order")) () (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EApp (EApp (EVar "applyVariantUpdates") (EVar "updates")) (EVar "order")) (EVar "vals")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "record update on non-record"))))))
(DFunDef false "evalRecordUpdate" (PWild PWild) (EApp (EVar "panic") (ELit (LString "record update on non-record"))))
(DTypeSig false "mergeField" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "mergeField" ((PVar "updates") (PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "k")) (EVar "updates")) (arm (PCon "Some" (PVar "v2")) () (ETuple (EVar "k") (EVar "v2"))) (arm (PCon "None") () (ETuple (EVar "k") (EVar "v")))))
(DTypeSig true "variantUpdateMiss" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyVar "a"))))
(DFunDef false "variantUpdateMiss" ((PVar "site") (PVar "con")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "EVariantUpdateMiss")) (EBinOp "++" (EBinOp "++" (ELit (LString "variant update expects a value built by constructor ")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "con")))) (ELit (LString "")))))))
(DTypeSig true "variantReceiver" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "variantReceiver" ((PVar "site") (PVar "con") (PAs "v" (POr (PCon "VCon" (PVar "con'") PWild) (PCon "VRecord" (PVar "con'") PWild)))) (EIf (EBinOp "/=" (EVar "con") (EVar "con'")) (EApp (EApp (EVar "variantUpdateMiss") (EVar "site")) (EVar "con")) (EIf (EVar "otherwise") (EVar "v") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "variantReceiver" (PWild PWild (PVar "v")) (EVar "v"))
(DTypeSig true "evalVariantUpdate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalVariantUpdate" ((PVar "con") (PCon "VCon" PWild (PVar "vals")) (PVar "updates")) (EApp (EApp (EVar "VCon") (EVar "con")) (EApp (EApp (EApp (EVar "applyVariantUpdates") (EVar "updates")) (EApp (EVar "ctorFieldOrderFor") (EVar "con"))) (EVar "vals"))))
(DFunDef false "evalVariantUpdate" (PWild (PCon "VRecord" (PVar "con'") (PVar "fields")) (PVar "updates")) (EApp (EApp (EVar "VRecord") (EVar "con'")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mergeField") (EVar "updates"))) (EVar "fields"))))
(DFunDef false "evalVariantUpdate" ((PVar "con") (PVar "v") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "evalVariantUpdate: not a constructor: ")) (EApp (EVar "$core.display") (EVar "con"))) (ELit (LString " got "))) (EApp (EVar "$core.display") (EApp (EVar "ppValue") (EVar "v")))) (ELit (LString "")))))
(DTypeSig false "ctorFieldOrderFor" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ctorFieldOrderFor" ((PVar "con")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "con")) (EUnOp "!" (EVar "ctorFieldOrdersRef"))) (arm (PCon "Some" (PVar "fs")) () (EVar "fs")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "evalVariantUpdate: unknown constructor ")) (EVar "con"))))))
(DTypeSig false "applyVariantUpdates" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyVariantUpdates" ((PVar "updates") (PVar "fs") (PVar "vs")) (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "applyFieldUpdate") (EVar "updates"))) (EVar "fs")) (EVar "vs")))
(DTypeSig false "applyFieldUpdate" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyFieldUpdate" ((PVar "updates") (PVar "field") (PVar "old")) (EApp (EApp (EVar "optionOr") (EVar "old")) (EApp (EApp (EVar "lookupAssoc") (EVar "field")) (EVar "updates"))))
(DTypeSig true "evalValueField" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "evalValueField" ((PCon "VRef" (PVar "cell"))) (EUnOp "!" (EVar "cell")))
(DFunDef false "evalValueField" ((PCon "VRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "record has no field 'value'"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "value"))) (EVar "fields"))))
(DFunDef false "evalValueField" ((PCon "VCon" (PVar "name") (PVar "vals"))) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vals")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EVar "optionOrPanic") (ELit (LString "record has no field 'value'"))) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "value"))) (EVar "fields")))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "field access on non-record/ref"))))))
(DFunDef false "evalValueField" (PWild) (EApp (EVar "panic") (ELit (LString "field access on non-record/ref"))))
(DTypeSig true "evalField" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalField" ((PCon "VRecord" PWild (PVar "fields")) (PVar "field")) (EApp (EApp (EVar "fieldOr") (EVar "fields")) (EVar "field")))
(DFunDef false "evalField" ((PCon "VCon" (PVar "name") (PVar "vals")) (PVar "field")) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vals")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EVar "fieldOr") (EVar "fields")) (EVar "field"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "field access on non-record"))))))
(DFunDef false "evalField" (PWild PWild) (EApp (EVar "panic") (ELit (LString "field access on non-record"))))
(DTypeSig false "fieldOr" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fieldOr" ((PVar "fields") (PVar "field")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "field")) (EVar "fields")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unknown field: ")) (EVar "field"))))))
