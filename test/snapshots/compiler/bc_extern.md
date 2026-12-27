# META
source_lines=113
stages=DESUGAR,MARK
# SOURCE
import backend.extern_catalog.{
  ExternRow, Disposition(..), rowName, rowLlvm, catalogRows
}
import backend.bc_isa.{OpcodeRow, opcodeRows, inlineAliases}
import support.memo.{Memo, memoGet, memoNew}
import map as M

public export data VmLowering =
  | VmOpcode Int
  | VmCSymbol String
  | VmUnavailable String
  deriving (Eq, Debug)
public export data VmExternFault =
  | DuplicateExtern String
  | DuplicateInline String
  | UnknownInline String
  | MissingInline String
  | UnknownExtern String
  | DuplicateOpcode Int
  | InvalidOpcode Int
  deriving (Eq, Debug, Display)

indexInline : List OpcodeRow -> Result VmExternFault (M.Map String Int)
indexInline rows = go rows empty
  where
    go [] index = Ok (fold aliasEntry index inlineAliases)
    go (row :: rest) index = match row.inlineExtern
      None => go rest index
      Some name =>
        if M.has name index then
          Err (DuplicateInline name)
        else
          go rest (M.insert name row.ordinal index)

aliasEntry : M.Map String Int -> (String, String) -> M.Map String Int
aliasEntry index (alias, owner) = match M.get owner index
  Some ordinal => M.insert alias ordinal index
  None => index

checkOrdinals : List OpcodeRow -> Result VmExternFault Unit
checkOrdinals rows = go rows empty
  where
    go [] _ = Ok ()
    go (row :: rest) seen =
      if row.ordinal < 0 || row.ordinal > 255 then
        Err (InvalidOpcode row.ordinal)
      else if M.has row.ordinal seen then
        Err (DuplicateOpcode row.ordinal)
      else
        go rest (M.insert row.ordinal () seen)

lowering : M.Map String Int -> ExternRow -> Result VmExternFault VmLowering
lowering opcodes row = match rowLlvm row
  Inline _ => match M.get (rowName row) opcodes
    Some opcode => Ok (VmOpcode opcode)
    None => Err (MissingInline (rowName row))
  CSymbol _ symbol => Ok (VmCSymbol symbol)
  NotProvided _ reason => Ok (VmUnavailable reason)
  EnvImport _ _ => Ok (VmUnavailable "native extern requires a host import")
  Interpreted =>
    Ok (VmUnavailable "native extern has only an interpreter binding")
  TrapStub _ reason => Ok (VmUnavailable reason)
  FrozenConstant _ reason => Ok (VmUnavailable reason)

indexRows : M.Map String Int ->
  List ExternRow ->
  Result VmExternFault (M.Map String VmLowering)
indexRows opcodes rows = go rows empty
  where
    go [] index = Ok index
    go (row :: rest) index =
      let name = rowName row
      if M.has name index then
        Err (DuplicateExtern name)
      else do
        selected <- lowering opcodes row
        go rest (M.insert name selected index)

checkInlineOwners : M.Map String VmLowering ->
  List String ->
  Result VmExternFault Unit
checkInlineOwners _ [] = Ok ()
checkInlineOwners index (name :: rest) = match M.get name index
  Some (VmOpcode _) => checkInlineOwners index rest
  _ => Err (UnknownInline name)

-- The VM shares the native value ABI. Its runtime extern column derives from
-- native catalog rows; the eval column deliberately lacks native facilities.
-- This is an emission plan, not evidence that the VM dispatcher implements it.
export
buildVmExterns : List ExternRow ->
  List OpcodeRow ->
  Result VmExternFault (M.Map String VmLowering)
buildVmExterns rows instructions = do
  opcodes <- indexInline instructions
  checkOrdinals instructions
  index <- indexRows opcodes rows
  checkInlineOwners index (M.keys opcodes)
  Ok index

-- Built on first use: a run of a cached program emits nothing.
vmExternIndex : Memo (Result VmExternFault (M.Map String VmLowering))
vmExternIndex = memoNew (_ => buildVmExterns catalogRows opcodeRows)

-- CSymbol names are descriptive native ABI facts. Bytecode EXTERN_CALL operands
-- retain the catalog name; typed C adapters must supply the actual invocation.
export
vmExtern : String -> Result VmExternFault VmLowering
vmExtern name = do
  index <- memoGet vmExternIndex
  match M.get name index
    Some selected => Ok selected
    None => Err (UnknownExtern name)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "ExternRow" false) (mem "Disposition" true) (mem "rowName" false) (mem "rowLlvm" false) (mem "catalogRows" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "OpcodeRow" false) (mem "opcodeRows" false) (mem "inlineAliases" false))))
(DUse false (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "VmLowering" () ((variant "VmOpcode" (ConPos (TyCon "Int"))) (variant "VmCSymbol" (ConPos (TyCon "String"))) (variant "VmUnavailable" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmLowering")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "VmOpcode" (PVar "$der$a0")) (PCon "VmOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "VmCSymbol" (PVar "$der$a0")) (PCon "VmCSymbol" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "VmUnavailable" (PVar "$der$a0")) (PCon "VmUnavailable" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmLowering")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "VmOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "VmCSymbol" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmCSymbol ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "VmUnavailable" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmUnavailable ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "VmExternFault" () ((variant "DuplicateExtern" (ConPos (TyCon "String"))) (variant "DuplicateInline" (ConPos (TyCon "String"))) (variant "UnknownInline" (ConPos (TyCon "String"))) (variant "MissingInline" (ConPos (TyCon "String"))) (variant "UnknownExtern" (ConPos (TyCon "String"))) (variant "DuplicateOpcode" (ConPos (TyCon "Int"))) (variant "InvalidOpcode" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "VmExternFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateExtern" (PVar "$der$a0")) (PCon "DuplicateExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DuplicateInline" (PVar "$der$a0")) (PCon "DuplicateInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownInline" (PVar "$der$a0")) (PCon "UnknownInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingInline" (PVar "$der$a0")) (PCon "MissingInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownExtern" (PVar "$der$a0")) (PCon "UnknownExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DuplicateOpcode" (PVar "$der$a0")) (PCon "DuplicateOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidOpcode" (PVar "$der$a0")) (PCon "InvalidOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmExternFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DuplicateInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DuplicateOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Display" ((TyCon "VmExternFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateExtern ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "DuplicateInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "UnknownInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "MissingInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "UnknownExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownExtern ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "DuplicateOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))))))))
(DTypeSig false "indexInline" (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "indexInline" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "fold") (EVar "aliasEntry")) (EVar "index")) (EVar "inlineAliases")))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "index")) (EMatch (EFieldAccess (EVar "row") "inlineExtern") (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "index"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "index")) (EApp (EVar "Err") (EApp (EVar "DuplicateInline") (EVar "name"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EFieldAccess (EVar "row") "ordinal")) (EVar "index"))))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EVar "empty"))))
(DTypeSig false "aliasEntry" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "aliasEntry" ((PVar "index") (PTuple (PVar "alias") (PVar "owner"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "index")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "alias")) (EVar "ordinal")) (EVar "index"))) (arm (PCon "None") () (EVar "index"))))
(DTypeSig false "checkOrdinals" (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "Unit"))))
(DFunDef false "checkOrdinals" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "seen")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "row") "ordinal") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "row") "ordinal") (ELit (LInt 255)))) (EApp (EVar "Err") (EApp (EVar "InvalidOpcode") (EFieldAccess (EVar "row") "ordinal"))) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "ordinal")) (EVar "seen")) (EApp (EVar "Err") (EApp (EVar "DuplicateOpcode") (EFieldAccess (EVar "row") "ordinal"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "row") "ordinal")) (ELit LUnit)) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EVar "empty"))))
(DTypeSig false "lowering" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "ExternRow") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "VmLowering")))))
(DFunDef false "lowering" ((PVar "opcodes") (PVar "row")) (EMatch (EApp (EVar "rowLlvm") (EVar "row")) (arm (PCon "Inline" PWild) () (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "rowName") (EVar "row"))) (EVar "opcodes")) (arm (PCon "Some" (PVar "opcode")) () (EApp (EVar "Ok") (EApp (EVar "VmOpcode") (EVar "opcode")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "MissingInline") (EApp (EVar "rowName") (EVar "row"))))))) (arm (PCon "CSymbol" PWild (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EVar "VmCSymbol") (EVar "symbol")))) (arm (PCon "NotProvided" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason")))) (arm (PCon "EnvImport" PWild PWild) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (ELit (LString "native extern requires a host import"))))) (arm (PCon "Interpreted") () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (ELit (LString "native extern has only an interpreter binding"))))) (arm (PCon "TrapStub" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason")))) (arm (PCon "FrozenConstant" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason"))))))
(DTypeSig false "indexRows" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering"))))))
(DFunDef false "indexRows" ((PVar "opcodes") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "index")) (EApp (EVar "Ok") (EVar "index"))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rowName") (EVar "row"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "index")) (EApp (EVar "Err") (EApp (EVar "DuplicateExtern") (EVar "name"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lowering") (EVar "opcodes")) (EVar "row"))) (ELam ((PVar "selected")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "selected")) (EVar "index"))))))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EVar "empty"))))
(DTypeSig false "checkInlineOwners" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "Unit")))))
(DFunDef false "checkInlineOwners" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkInlineOwners" ((PVar "index") (PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "index")) (arm (PCon "Some" (PCon "VmOpcode" PWild)) () (EApp (EApp (EVar "checkInlineOwners") (EVar "index")) (EVar "rest"))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "UnknownInline") (EVar "name"))))))
(DTypeSig true "buildVmExterns" (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering"))))))
(DFunDef false "buildVmExterns" ((PVar "rows") (PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "indexInline") (EVar "instructions"))) (ELam ((PVar "opcodes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkOrdinals") (EVar "instructions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexRows") (EVar "opcodes")) (EVar "rows"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInlineOwners") (EVar "index")) (EApp (EVar "M.keys") (EVar "opcodes")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "index")))))))))))
(DTypeSig false "vmExternIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering")))))
(DFunDef false "vmExternIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "buildVmExterns") (EVar "catalogRows")) (EVar "opcodeRows")))))
(DTypeSig true "vmExtern" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "VmLowering"))))
(DFunDef false "vmExtern" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "memoGet") (EVar "vmExternIndex"))) (ELam ((PVar "index")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "index")) (arm (PCon "Some" (PVar "selected")) () (EApp (EVar "Ok") (EVar "selected"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "UnknownExtern") (EVar "name"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "ExternRow" false) (mem "Disposition" true) (mem "rowName" false) (mem "rowLlvm" false) (mem "catalogRows" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "OpcodeRow" false) (mem "opcodeRows" false) (mem "inlineAliases" false))))
(DUse false (UseGroup ("support" "memo") ((mem "Memo" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseAlias ("map") "M"))
(DData Public "VmLowering" () ((variant "VmOpcode" (ConPos (TyCon "Int"))) (variant "VmCSymbol" (ConPos (TyCon "String"))) (variant "VmUnavailable" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmLowering")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "VmOpcode" (PVar "$der$a0")) (PCon "VmOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "VmCSymbol" (PVar "$der$a0")) (PCon "VmCSymbol" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "VmUnavailable" (PVar "$der$a0")) (PCon "VmUnavailable" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmLowering")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "VmOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "VmCSymbol" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmCSymbol ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "VmUnavailable" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "VmUnavailable ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "VmExternFault" () ((variant "DuplicateExtern" (ConPos (TyCon "String"))) (variant "DuplicateInline" (ConPos (TyCon "String"))) (variant "UnknownInline" (ConPos (TyCon "String"))) (variant "MissingInline" (ConPos (TyCon "String"))) (variant "UnknownExtern" (ConPos (TyCon "String"))) (variant "DuplicateOpcode" (ConPos (TyCon "Int"))) (variant "InvalidOpcode" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "VmExternFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateExtern" (PVar "$der$a0")) (PCon "DuplicateExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DuplicateInline" (PVar "$der$a0")) (PCon "DuplicateInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownInline" (PVar "$der$a0")) (PCon "UnknownInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingInline" (PVar "$der$a0")) (PCon "MissingInline" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnknownExtern" (PVar "$der$a0")) (PCon "UnknownExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DuplicateOpcode" (PVar "$der$a0")) (PCon "DuplicateOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidOpcode" (PVar "$der$a0")) (PCon "InvalidOpcode" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmExternFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DuplicateInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingInline ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnknownExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DuplicateOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Display" ((TyCon "VmExternFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateExtern ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "DuplicateInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "UnknownInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "MissingInline" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingInline ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "UnknownExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnknownExtern ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "DuplicateOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidOpcode" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))))))))
(DTypeSig false "indexInline" (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "indexInline" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EMethodRef "fold") (EVar "aliasEntry")) (EMethodRef "index")) (EVar "inlineAliases")))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "index")) (EMatch (EFieldAccess (EVar "row") "inlineExtern") (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EMethodRef "index"))) (arm (PCon "Some" (PVar "name")) () (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EMethodRef "index")) (EApp (EVar "Err") (EApp (EVar "DuplicateInline") (EVar "name"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EFieldAccess (EVar "row") "ordinal")) (EMethodRef "index"))))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EMethodRef "empty"))))
(DTypeSig false "aliasEntry" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "aliasEntry" ((PVar "index") (PTuple (PVar "alias") (PVar "owner"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EMethodRef "index")) (arm (PCon "Some" (PVar "ordinal")) () (EApp (EApp (EApp (EVar "M.insert") (EVar "alias")) (EVar "ordinal")) (EMethodRef "index"))) (arm (PCon "None") () (EMethodRef "index"))))
(DTypeSig false "checkOrdinals" (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "Unit"))))
(DFunDef false "checkOrdinals" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "seen")) (EIf (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "row") "ordinal") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "row") "ordinal") (ELit (LInt 255)))) (EApp (EVar "Err") (EApp (EVar "InvalidOpcode") (EFieldAccess (EVar "row") "ordinal"))) (EIf (EApp (EApp (EVar "M.has") (EFieldAccess (EVar "row") "ordinal")) (EVar "seen")) (EApp (EVar "Err") (EApp (EVar "DuplicateOpcode") (EFieldAccess (EVar "row") "ordinal"))) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "row") "ordinal")) (ELit LUnit)) (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EMethodRef "empty"))))
(DTypeSig false "lowering" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "ExternRow") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "VmLowering")))))
(DFunDef false "lowering" ((PVar "opcodes") (PVar "row")) (EMatch (EApp (EVar "rowLlvm") (EVar "row")) (arm (PCon "Inline" PWild) () (EMatch (EApp (EApp (EVar "M.get") (EApp (EVar "rowName") (EVar "row"))) (EVar "opcodes")) (arm (PCon "Some" (PVar "opcode")) () (EApp (EVar "Ok") (EApp (EVar "VmOpcode") (EVar "opcode")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "MissingInline") (EApp (EVar "rowName") (EVar "row"))))))) (arm (PCon "CSymbol" PWild (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EVar "VmCSymbol") (EVar "symbol")))) (arm (PCon "NotProvided" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason")))) (arm (PCon "EnvImport" PWild PWild) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (ELit (LString "native extern requires a host import"))))) (arm (PCon "Interpreted") () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (ELit (LString "native extern has only an interpreter binding"))))) (arm (PCon "TrapStub" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason")))) (arm (PCon "FrozenConstant" PWild (PVar "reason")) () (EApp (EVar "Ok") (EApp (EVar "VmUnavailable") (EVar "reason"))))))
(DTypeSig false "indexRows" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering"))))))
(DFunDef false "indexRows" ((PVar "opcodes") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "index")) (EApp (EVar "Ok") (EMethodRef "index"))) (clause ((PCons (PVar "row") (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rowName") (EVar "row"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EMethodRef "index")) (EApp (EVar "Err") (EApp (EVar "DuplicateExtern") (EVar "name"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lowering") (EVar "opcodes")) (EVar "row"))) (ELam ((PVar "selected")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (EVar "selected")) (EMethodRef "index"))))))))))) (EApp (EApp (EVar "go") (EVar "rows")) (EMethodRef "empty"))))
(DTypeSig false "checkInlineOwners" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "Unit")))))
(DFunDef false "checkInlineOwners" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkInlineOwners" ((PVar "index") (PCons (PVar "name") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EMethodRef "index")) (arm (PCon "Some" (PCon "VmOpcode" PWild)) () (EApp (EApp (EVar "checkInlineOwners") (EMethodRef "index")) (EVar "rest"))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "UnknownInline") (EVar "name"))))))
(DTypeSig true "buildVmExterns" (TyFun (TyApp (TyCon "List") (TyCon "ExternRow")) (TyFun (TyApp (TyCon "List") (TyCon "OpcodeRow")) (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering"))))))
(DFunDef false "buildVmExterns" ((PVar "rows") (PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "indexInline") (EVar "instructions"))) (ELam ((PVar "opcodes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkOrdinals") (EVar "instructions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexRows") (EVar "opcodes")) (EVar "rows"))) (ELam ((PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkInlineOwners") (EMethodRef "index")) (EApp (EVar "M.keys") (EVar "opcodes")))) (ELam (PWild) (EApp (EVar "Ok") (EMethodRef "index")))))))))))
(DTypeSig false "vmExternIndex" (TyApp (TyCon "Memo") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "VmLowering")))))
(DFunDef false "vmExternIndex" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "buildVmExterns") (EVar "catalogRows")) (EVar "opcodeRows")))))
(DTypeSig true "vmExtern" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "VmExternFault")) (TyCon "VmLowering"))))
(DFunDef false "vmExtern" ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "memoGet") (EVar "vmExternIndex"))) (ELam ((PVar "index")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EMethodRef "index")) (arm (PCon "Some" (PVar "selected")) () (EApp (EVar "Ok") (EVar "selected"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "UnknownExtern") (EVar "name"))))))))
