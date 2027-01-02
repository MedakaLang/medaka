# META
source_lines=160
stages=DESUGAR,MARK
# SOURCE
-- Nominal lexical scope storage for one typechecking graph.  Raw ScopeIds are
-- request-local: every lookup and ancestry query therefore receives the store
-- that minted the id.

import support.util.{anyList}
import types.evidence.{EvidenceBinderId(..), ScopeId(..)}
import types.repr.{IfaceRef}

public export data DefaultBodyIdentity = DefaultBodyIdentity {
  dbiIface : IfaceRef,
  dbiMethod : String,
}

public export data ScopeOwner =
  | ModuleOwner
  | BindingOwner String
  | ImplMethodOwner IfaceRef String
  | LocalBindingOwner String
  -- an expression with a written type whose context it may assume
  | AnnotationOwner
  | DefaultBodyOwner DefaultBodyIdentity
  | PropOwner String
  | TestOwner String

-- The named closed/open states preserve the inference gateway's distinct capture
-- and close misuse diagnostics; a plain Option would erase that contract.
-- lint-disable-next-line rule-clone-type
public export data ScopeCursor = ScopeClosed | ScopeOpen ScopeId

public export data ScopeFrame = ScopeFrame {
  sfId : ScopeId,
  sfParent : Option ScopeId,
  sfLevel : Int,
  sfModuleId : String,
  sfOwner : ScopeOwner,
}

-- Mutable storage stays abstract so ids cannot be looked up without their store
-- and copied graphs cannot accidentally share its counter or backing array.
export data ScopeStore = ScopeStore {
  ssFrames : Ref (Array (Option ScopeFrame)),
  ssNext : Ref Int,
}

export
freshScopeStore : Unit -> ScopeStore
freshScopeStore _ = ScopeStore {
  ssFrames = Ref (arrayMake 0 None),
  ssNext = Ref 0,
}

export
scopeOrdinal : ScopeId -> Int
scopeOrdinal (ScopeId i) = i

export
scopeFrame : ScopeStore -> ScopeId -> ScopeFrame
scopeFrame store sid =
  let i = scopeOrdinal sid
  let frames = store.ssFrames.value
  if i < 0 || i >= arrayLength frames then
    panic "scope frame missing"
  else
    optionOrPanic "scope frame missing" (arrayGetUnsafe i frames)

export
freshScope : ScopeStore ->
  Option ScopeId ->
  Int ->
  String ->
  ScopeOwner ->
  ScopeId
freshScope store parent level moduleId owner =
  let i = store.ssNext.value
  let sid = ScopeId i
  let arr0 = store.ssFrames.value
  let arr =
    if i < arrayLength arr0 then
      arr0
    else
      let grown = arrayMake (max 16 (2 * (i + 1))) None
      arrayBlit arr0 0 grown 0 (arrayLength arr0)
      store.ssFrames := grown
      grown
  arraySetUnsafe
    i
    (Some ScopeFrame {
      sfId = sid,
      sfParent = parent,
      sfLevel = level,
      sfModuleId = moduleId,
      sfOwner = owner,
    })
    arr
  store.ssNext := i + 1
  sid

-- The ordinals of the use scope and each of its ancestors, innermost first.  A given
-- is visible from the use site when its binder's scope is on this chain
-- (`visibleOnChain`): a scan testing many givens against one use site walks the parent
-- chain once instead of once per given.
export
visibleChain : ScopeStore -> ScopeId -> List Int
visibleChain store useScope = match (scopeFrame store useScope).sfParent
  Some parent => scopeOrdinal useScope :: visibleChain store parent
  None => [scopeOrdinal useScope]

-- Whether a given bound at `binderScope` is visible from the use scope whose
-- `visibleChain` is `chain`.
export
visibleOnChain : List Int -> ScopeId -> Bool
visibleOnChain chain binderScope =
  ordinalOnChain (scopeOrdinal binderScope) chain

ordinalOnChain : Int -> List Int -> Bool
ordinalOnChain i chain = anyList (== i) chain

-- The top-level binding whose body holds [sid], None in a body no name refers to.
export
enclosingBinding : ScopeStore -> ScopeId -> Option String
enclosingBinding store sid =
  let frame = scopeFrame store sid
  match (frame.sfOwner, frame.sfParent)
    (BindingOwner name, _) => Some name
    (_, Some parent) => enclosingBinding store parent
    (_, None) => None

export
enclosingDefaultBody : ScopeStore -> ScopeId -> Option DefaultBodyIdentity
enclosingDefaultBody store sid =
  let frame = scopeFrame store sid
  match frame.sfOwner
    DefaultBodyOwner owner => Some owner
    _ => match frame.sfParent
      Some parent => enclosingDefaultBody store parent
      None => None

export
binderAt : ScopeId -> Int -> EvidenceBinderId
binderAt sid ordinal = EvidenceBinderId sid ordinal

export
binderScope : EvidenceBinderId -> ScopeId
binderScope (EvidenceBinderId sid _) = sid

export
captureScopeCursor : ScopeCursor -> ScopeId
captureScopeCursor (ScopeOpen sid) = sid
captureScopeCursor ScopeClosed = panic "scope capture outside inference"

export
openScopeCursor : ScopeId -> ScopeCursor
openScopeCursor sid = ScopeOpen sid

export
closeScopeCursor : ScopeStore -> ScopeCursor -> ScopeCursor
closeScopeCursor _ ScopeClosed = panic "scope close outside inference"
closeScopeCursor store (ScopeOpen sid) = match (scopeFrame store sid).sfParent
  Some parent => ScopeOpen parent
  None => ScopeClosed
# DESUGAR
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false))))
(DData Public "DefaultBodyIdentity" () ((variant "DefaultBodyIdentity" (ConNamed (field "dbiIface" (TyCon "IfaceRef")) (field "dbiMethod" (TyCon "String"))))) ())
(DData Public "ScopeOwner" () ((variant "ModuleOwner" (ConPos)) (variant "BindingOwner" (ConPos (TyCon "String"))) (variant "ImplMethodOwner" (ConPos (TyCon "IfaceRef") (TyCon "String"))) (variant "LocalBindingOwner" (ConPos (TyCon "String"))) (variant "AnnotationOwner" (ConPos)) (variant "DefaultBodyOwner" (ConPos (TyCon "DefaultBodyIdentity"))) (variant "PropOwner" (ConPos (TyCon "String"))) (variant "TestOwner" (ConPos (TyCon "String")))) ())
(DData Public "ScopeCursor" () ((variant "ScopeClosed" (ConPos)) (variant "ScopeOpen" (ConPos (TyCon "ScopeId")))) ())
(DData Public "ScopeFrame" () ((variant "ScopeFrame" (ConNamed (field "sfId" (TyCon "ScopeId")) (field "sfParent" (TyApp (TyCon "Option") (TyCon "ScopeId"))) (field "sfLevel" (TyCon "Int")) (field "sfModuleId" (TyCon "String")) (field "sfOwner" (TyCon "ScopeOwner"))))) ())
(DData Abstract "ScopeStore" () ((variant "ScopeStore" (ConNamed (field "ssFrames" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ScopeFrame"))))) (field "ssNext" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "freshScopeStore" (TyFun (TyCon "Unit") (TyCon "ScopeStore")))
(DFunDef false "freshScopeStore" (PWild) (ERecordCreate "ScopeStore" ((fa "ssFrames" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "ssNext" (EApp (EVar "Ref") (ELit (LInt 0)))))))
(DTypeSig true "scopeOrdinal" (TyFun (TyCon "ScopeId") (TyCon "Int")))
(DFunDef false "scopeOrdinal" ((PCon "ScopeId" (PVar "i"))) (EVar "i"))
(DTypeSig true "scopeFrame" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyCon "ScopeFrame"))))
(DFunDef false "scopeFrame" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "scopeOrdinal") (EVar "sid"))) (DoLet false false (PVar "frames") (EFieldAccess (EFieldAccess (EVar "store") "ssFrames") "value")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "frames")))) (EApp (EVar "panic") (ELit (LString "scope frame missing"))) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "scope frame missing"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "frames")))))))
(DTypeSig true "freshScope" (TyFun (TyCon "ScopeStore") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ScopeOwner") (TyCon "ScopeId")))))))
(DFunDef false "freshScope" ((PVar "store") (PVar "parent") (PVar "level") (PVar "moduleId") (PVar "owner")) (EBlock (DoLet false false (PVar "i") (EFieldAccess (EFieldAccess (EVar "store") "ssNext") "value")) (DoLet false false (PVar "sid") (EApp (EVar "ScopeId") (EVar "i"))) (DoLet false false (PVar "arr0") (EFieldAccess (EFieldAccess (EVar "store") "ssFrames") "value")) (DoLet false false (PVar "arr") (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr0"))) (EVar "arr0") (EBlock (DoLet false false (PVar "grown") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EVar "max") (ELit (LInt 16))) (EBinOp "*" (ELit (LInt 2)) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr0")) (ELit (LInt 0))) (EVar "grown")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr0")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "ssFrames")) (EVar "grown"))) (DoExpr (EVar "grown"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "Some") (ERecordCreate "ScopeFrame" ((fa "sfId" (EVar "sid")) (fa "sfParent" (EVar "parent")) (fa "sfLevel" (EVar "level")) (fa "sfModuleId" (EVar "moduleId")) (fa "sfOwner" (EVar "owner")))))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "ssNext")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EVar "sid"))))
(DTypeSig true "visibleChain" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "visibleChain" ((PVar "store") (PVar "useScope")) (EMatch (EFieldAccess (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "useScope")) "sfParent") (arm (PCon "Some" (PVar "parent")) () (EBinOp "::" (EApp (EVar "scopeOrdinal") (EVar "useScope")) (EApp (EApp (EVar "visibleChain") (EVar "store")) (EVar "parent")))) (arm (PCon "None") () (EListLit (EApp (EVar "scopeOrdinal") (EVar "useScope"))))))
(DTypeSig true "visibleOnChain" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))
(DFunDef false "visibleOnChain" ((PVar "chain") (PVar "binderScope")) (EApp (EApp (EVar "ordinalOnChain") (EApp (EVar "scopeOrdinal") (EVar "binderScope"))) (EVar "chain")))
(DTypeSig false "ordinalOnChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "ordinalOnChain" ((PVar "i") (PVar "chain")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "i")))) (EVar "chain")))
(DTypeSig true "enclosingBinding" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enclosingBinding" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "frame") "sfOwner") (EFieldAccess (EVar "frame") "sfParent")) (arm (PTuple (PCon "BindingOwner" (PVar "name")) PWild) () (EApp (EVar "Some") (EVar "name"))) (arm (PTuple PWild (PCon "Some" (PVar "parent"))) () (EApp (EApp (EVar "enclosingBinding") (EVar "store")) (EVar "parent"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))
(DTypeSig true "enclosingDefaultBody" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "DefaultBodyIdentity")))))
(DFunDef false "enclosingDefaultBody" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid"))) (DoExpr (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm PWild () (EMatch (EFieldAccess (EVar "frame") "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EApp (EVar "enclosingDefaultBody") (EVar "store")) (EVar "parent"))) (arm (PCon "None") () (EVar "None"))))))))
(DTypeSig true "binderAt" (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyCon "EvidenceBinderId"))))
(DFunDef false "binderAt" ((PVar "sid") (PVar "ordinal")) (EApp (EApp (EVar "EvidenceBinderId") (EVar "sid")) (EVar "ordinal")))
(DTypeSig true "binderScope" (TyFun (TyCon "EvidenceBinderId") (TyCon "ScopeId")))
(DFunDef false "binderScope" ((PCon "EvidenceBinderId" (PVar "sid") PWild)) (EVar "sid"))
(DTypeSig true "captureScopeCursor" (TyFun (TyCon "ScopeCursor") (TyCon "ScopeId")))
(DFunDef false "captureScopeCursor" ((PCon "ScopeOpen" (PVar "sid"))) (EVar "sid"))
(DFunDef false "captureScopeCursor" ((PCon "ScopeClosed")) (EApp (EVar "panic") (ELit (LString "scope capture outside inference"))))
(DTypeSig true "openScopeCursor" (TyFun (TyCon "ScopeId") (TyCon "ScopeCursor")))
(DFunDef false "openScopeCursor" ((PVar "sid")) (EApp (EVar "ScopeOpen") (EVar "sid")))
(DTypeSig true "closeScopeCursor" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeCursor") (TyCon "ScopeCursor"))))
(DFunDef false "closeScopeCursor" (PWild (PCon "ScopeClosed")) (EApp (EVar "panic") (ELit (LString "scope close outside inference"))))
(DFunDef false "closeScopeCursor" ((PVar "store") (PCon "ScopeOpen" (PVar "sid"))) (EMatch (EFieldAccess (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid")) "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EVar "ScopeOpen") (EVar "parent"))) (arm (PCon "None") () (EVar "ScopeClosed"))))
# MARK
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false))))
(DData Public "DefaultBodyIdentity" () ((variant "DefaultBodyIdentity" (ConNamed (field "dbiIface" (TyCon "IfaceRef")) (field "dbiMethod" (TyCon "String"))))) ())
(DData Public "ScopeOwner" () ((variant "ModuleOwner" (ConPos)) (variant "BindingOwner" (ConPos (TyCon "String"))) (variant "ImplMethodOwner" (ConPos (TyCon "IfaceRef") (TyCon "String"))) (variant "LocalBindingOwner" (ConPos (TyCon "String"))) (variant "AnnotationOwner" (ConPos)) (variant "DefaultBodyOwner" (ConPos (TyCon "DefaultBodyIdentity"))) (variant "PropOwner" (ConPos (TyCon "String"))) (variant "TestOwner" (ConPos (TyCon "String")))) ())
(DData Public "ScopeCursor" () ((variant "ScopeClosed" (ConPos)) (variant "ScopeOpen" (ConPos (TyCon "ScopeId")))) ())
(DData Public "ScopeFrame" () ((variant "ScopeFrame" (ConNamed (field "sfId" (TyCon "ScopeId")) (field "sfParent" (TyApp (TyCon "Option") (TyCon "ScopeId"))) (field "sfLevel" (TyCon "Int")) (field "sfModuleId" (TyCon "String")) (field "sfOwner" (TyCon "ScopeOwner"))))) ())
(DData Abstract "ScopeStore" () ((variant "ScopeStore" (ConNamed (field "ssFrames" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Option") (TyCon "ScopeFrame"))))) (field "ssNext" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "freshScopeStore" (TyFun (TyCon "Unit") (TyCon "ScopeStore")))
(DFunDef false "freshScopeStore" (PWild) (ERecordCreate "ScopeStore" ((fa "ssFrames" (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (EVar "None")))) (fa "ssNext" (EApp (EVar "Ref") (ELit (LInt 0)))))))
(DTypeSig true "scopeOrdinal" (TyFun (TyCon "ScopeId") (TyCon "Int")))
(DFunDef false "scopeOrdinal" ((PCon "ScopeId" (PVar "i"))) (EVar "i"))
(DTypeSig true "scopeFrame" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyCon "ScopeFrame"))))
(DFunDef false "scopeFrame" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "scopeOrdinal") (EVar "sid"))) (DoLet false false (PVar "frames") (EFieldAccess (EFieldAccess (EVar "store") "ssFrames") "value")) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "frames")))) (EApp (EVar "panic") (ELit (LString "scope frame missing"))) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "scope frame missing"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "frames")))))))
(DTypeSig true "freshScope" (TyFun (TyCon "ScopeStore") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "ScopeOwner") (TyCon "ScopeId")))))))
(DFunDef false "freshScope" ((PVar "store") (PVar "parent") (PVar "level") (PVar "moduleId") (PVar "owner")) (EBlock (DoLet false false (PVar "i") (EFieldAccess (EFieldAccess (EVar "store") "ssNext") "value")) (DoLet false false (PVar "sid") (EApp (EVar "ScopeId") (EVar "i"))) (DoLet false false (PVar "arr0") (EFieldAccess (EFieldAccess (EVar "store") "ssFrames") "value")) (DoLet false false (PVar "arr") (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr0"))) (EVar "arr0") (EBlock (DoLet false false (PVar "grown") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EMethodRef "max") (ELit (LInt 16))) (EBinOp "*" (ELit (LInt 2)) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr0")) (ELit (LInt 0))) (EVar "grown")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr0")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "ssFrames")) (EVar "grown"))) (DoExpr (EVar "grown"))))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "Some") (ERecordCreate "ScopeFrame" ((fa "sfId" (EVar "sid")) (fa "sfParent" (EVar "parent")) (fa "sfLevel" (EVar "level")) (fa "sfModuleId" (EVar "moduleId")) (fa "sfOwner" (EVar "owner")))))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "store") "ssNext")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EVar "sid"))))
(DTypeSig true "visibleChain" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "visibleChain" ((PVar "store") (PVar "useScope")) (EMatch (EFieldAccess (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "useScope")) "sfParent") (arm (PCon "Some" (PVar "parent")) () (EBinOp "::" (EApp (EVar "scopeOrdinal") (EVar "useScope")) (EApp (EApp (EVar "visibleChain") (EVar "store")) (EVar "parent")))) (arm (PCon "None") () (EListLit (EApp (EVar "scopeOrdinal") (EVar "useScope"))))))
(DTypeSig true "visibleOnChain" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "ScopeId") (TyCon "Bool"))))
(DFunDef false "visibleOnChain" ((PVar "chain") (PVar "binderScope")) (EApp (EApp (EVar "ordinalOnChain") (EApp (EVar "scopeOrdinal") (EVar "binderScope"))) (EVar "chain")))
(DTypeSig false "ordinalOnChain" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "ordinalOnChain" ((PVar "i") (PVar "chain")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "i")))) (EVar "chain")))
(DTypeSig true "enclosingBinding" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "enclosingBinding" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "frame") "sfOwner") (EFieldAccess (EVar "frame") "sfParent")) (arm (PTuple (PCon "BindingOwner" (PVar "name")) PWild) () (EApp (EVar "Some") (EVar "name"))) (arm (PTuple PWild (PCon "Some" (PVar "parent"))) () (EApp (EApp (EVar "enclosingBinding") (EVar "store")) (EVar "parent"))) (arm (PTuple PWild (PCon "None")) () (EVar "None"))))))
(DTypeSig true "enclosingDefaultBody" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeId") (TyApp (TyCon "Option") (TyCon "DefaultBodyIdentity")))))
(DFunDef false "enclosingDefaultBody" ((PVar "store") (PVar "sid")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid"))) (DoExpr (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EApp (EVar "Some") (EVar "owner"))) (arm PWild () (EMatch (EFieldAccess (EVar "frame") "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EApp (EVar "enclosingDefaultBody") (EVar "store")) (EVar "parent"))) (arm (PCon "None") () (EVar "None"))))))))
(DTypeSig true "binderAt" (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyCon "EvidenceBinderId"))))
(DFunDef false "binderAt" ((PVar "sid") (PVar "ordinal")) (EApp (EApp (EVar "EvidenceBinderId") (EVar "sid")) (EVar "ordinal")))
(DTypeSig true "binderScope" (TyFun (TyCon "EvidenceBinderId") (TyCon "ScopeId")))
(DFunDef false "binderScope" ((PCon "EvidenceBinderId" (PVar "sid") PWild)) (EVar "sid"))
(DTypeSig true "captureScopeCursor" (TyFun (TyCon "ScopeCursor") (TyCon "ScopeId")))
(DFunDef false "captureScopeCursor" ((PCon "ScopeOpen" (PVar "sid"))) (EVar "sid"))
(DFunDef false "captureScopeCursor" ((PCon "ScopeClosed")) (EApp (EVar "panic") (ELit (LString "scope capture outside inference"))))
(DTypeSig true "openScopeCursor" (TyFun (TyCon "ScopeId") (TyCon "ScopeCursor")))
(DFunDef false "openScopeCursor" ((PVar "sid")) (EApp (EVar "ScopeOpen") (EVar "sid")))
(DTypeSig true "closeScopeCursor" (TyFun (TyCon "ScopeStore") (TyFun (TyCon "ScopeCursor") (TyCon "ScopeCursor"))))
(DFunDef false "closeScopeCursor" (PWild (PCon "ScopeClosed")) (EApp (EVar "panic") (ELit (LString "scope close outside inference"))))
(DFunDef false "closeScopeCursor" ((PVar "store") (PCon "ScopeOpen" (PVar "sid"))) (EMatch (EFieldAccess (EApp (EApp (EVar "scopeFrame") (EVar "store")) (EVar "sid")) "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EVar "ScopeOpen") (EVar "parent"))) (arm (PCon "None") () (EVar "ScopeClosed"))))
