# META
source_lines=65
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{EmitFault(..), EmitState, reference}
import backend.bc_frames.{layoutFunction}
import backend.bc_object.{Reference(..)}
import ir.core_ir.{CBind(..), DeclFacts, originModule}
import map as M
import list.{reverse}

public export data NativeSelection = NativeSelection {
  name : String,
  owner : String,
  arity : Int,
}

export
partitionNativeBindings : String ->
  DeclFacts ->
  List CBind ->
  List String ->
  Result EmitFault (List CBind, List NativeSelection)
partitionNativeBindings moduleName facts binds names = start ()
  where
    start () =
      if isEmpty names then
        Ok (binds, [])
      else do
        selected <- selectNames names empty
        go binds selected selected [] []
    selectNames [] selected = Ok selected
    selectNames (name :: rest) selected =
      if M.has name selected then
        Err (EmitFault name "duplicate native selection")
      else
        selectNames rest (M.set name () selected)
    go [] _ remaining locals natives = match M.keys remaining
      name :: _ =>
        Err (EmitFault name "native selection is not a top-level binding")
      [] => Ok (reverse locals, reverse natives)
    go ((bind@(CBind name clauses _ _)) :: rest) selected remaining locals natives =
      if not (M.has name selected) then
        go rest selected remaining (bind :: locals) natives
      else if not (M.has name remaining) then
        Err (EmitFault name "duplicate native binding")
      else do
        frame <- mapErr
          (faults => EmitFault name (display faults))
          (layoutFunction clauses)
        if frame.argumentCount == 0 || not (isEmpty frame.captures) then
          Err
            (EmitFault
              name
              "native selection requires a closed function with arguments")
        else
          let origin = originModule facts name
          let owner = if origin == "" then moduleName else origin
          let native = NativeSelection name owner frame.argumentCount
          go rest selected (M.delete name remaining) locals (native :: natives)

export
reserveNativeReferences : EmitState -> List NativeSelection -> Unit
reserveNativeReferences _ [] = ()
reserveNativeReferences state (native :: rest) =
  let index =
    reference state (NativeFunction native.owner native.name native.arity)
  state.globals := M.set native.name (index, native.arity) !state.globals
  reserveNativeReferences state rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EVar "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EVar "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EVar "display") (EVar "faults"))))) (EApp (EVar "layoutFunction") (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "frame") "captures")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed function with arguments")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives"))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (ETuple (EVar "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "layoutFunction" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "NativeSelection" () ((variant "NativeSelection" (ConNamed (field "name" (TyCon "String")) (field "owner" (TyCon "String")) (field "arity" (TyCon "Int"))))) ())
(DTypeSig true "partitionNativeBindings" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "NativeSelection")))))))))
(DFunDef false "partitionNativeBindings" ((PVar "moduleName") (PVar "facts") (PVar "binds") (PVar "names")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EApp (EVar "Ok") (ETuple (EVar "binds") (EListLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectNames") (EVar "names")) (EMethodRef "empty"))) (ELam ((PVar "selected")) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "binds")) (EVar "selected")) (EVar "selected")) (EListLit)) (EListLit))))))) (lgb "selectNames" (clause ((PList) (PVar "selected")) (EApp (EVar "Ok") (EVar "selected"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "selected")) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native selection")))) (EApp (EApp (EVar "selectNames") (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "name")) (ELit LUnit)) (EVar "selected")))))) (lgb "go" (clause ((PList) PWild (PVar "remaining") (PVar "locals") (PVar "natives")) (EMatch (EApp (EVar "M.keys") (EVar "remaining")) (arm (PCons (PVar "name") PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection is not a top-level binding"))))) (arm (PList) () (EApp (EVar "Ok") (ETuple (EApp (EVar "reverse") (EVar "locals")) (EApp (EVar "reverse") (EVar "natives"))))))) (clause ((PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")) (PVar "selected") (PVar "remaining") (PVar "locals") (PVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "selected"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EVar "remaining")) (EBinOp "::" (EVar "bind") (EVar "locals"))) (EVar "natives")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "remaining"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "duplicate native binding")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "faults")) (EApp (EApp (EVar "EmitFault") (EVar "name")) (EApp (EMethodRef "display") (EVar "faults"))))) (EApp (EVar "layoutFunction") (EVar "clauses")))) (ELam ((PVar "frame")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "frame") "argumentCount") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "frame") "captures")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "name")) (ELit (LString "native selection requires a closed function with arguments")))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name"))) (DoLet false false (PVar "owner") (EIf (EBinOp "==" (EVar "origin") (ELit (LString ""))) (EVar "moduleName") (EVar "origin"))) (DoLet false false (PVar "native") (EApp (EApp (EApp (EVar "NativeSelection") (EVar "name")) (EVar "owner")) (EFieldAccess (EVar "frame") "argumentCount"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "selected")) (EApp (EApp (EVar "M.delete") (EVar "name")) (EVar "remaining"))) (EVar "locals")) (EBinOp "::" (EVar "native") (EVar "natives"))))))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "reserveNativeReferences" (TyFun (TyCon "EmitState") (TyFun (TyApp (TyCon "List") (TyCon "NativeSelection")) (TyCon "Unit"))))
(DFunDef false "reserveNativeReferences" (PWild (PList)) (ELit LUnit))
(DFunDef false "reserveNativeReferences" ((PVar "state") (PCons (PVar "native") (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EApp (EApp (EVar "NativeFunction") (EFieldAccess (EVar "native") "owner")) (EFieldAccess (EVar "native") "name")) (EFieldAccess (EVar "native") "arity")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EVar "native") "name")) (ETuple (EMethodRef "index") (EFieldAccess (EVar "native") "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))))) (DoExpr (EApp (EApp (EVar "reserveNativeReferences") (EVar "state")) (EVar "rest")))))
