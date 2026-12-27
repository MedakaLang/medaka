# META
source_lines=298
stages=DESUGAR,MARK
# SOURCE
import backend.bc_frames.{FunctionFrame, FramedNode, FramedClause, ChildRole}
import backend.bc_object.{
  Constant(..), NumberKind(..), FunctionCode, SourceSite(..), Reference(..)
}
import backend.bc_asm.{AsmItem(..), AsmOperand(..)}
import frontend.ast.{Lit(..), Loc(..), BinderId}
import types.runtime_types.{BinderTypeTable}
import map as M
import list.{reverse}
import support.symbol_encoding.{encodePair}

public export data EmitFault =
  EmitFault String String
  deriving (Eq, Debug, Display)
public export data FunctionUnit = FunctionUnit {
  owner : String,
  name : String,
  index : Int,
  frame : FunctionFrame,
}
public export data DictionaryLayout = DictionaryLayout {
  templateRef : Int,
  supers : Int,
  requirements : Int,
  imported : Bool,
}
public export data MethodLayout = MethodLayout { field : Int, contexts : Int }
public export data StaticMethod = StaticMethod {
  iface : String,
  arity : Int,
  target : Int,
  contexts : Int,
  requirements : Int,
  -- every parameter of the implementing function, its dictionaries included
  parameters : Int,
}
public export data EmitState = EmitState {
  binderTypes : Ref BinderTypeTable,
  units : Ref (List FunctionUnit),
  frameIds : Ref (M.Map (String, Int) Int),
  globals : Ref (M.Map String (Int, Int)),
  globalValues : Ref (M.Map String Int),
  globalBinders : Ref (M.Map String BinderId),
  runtimeConstants : Ref (M.Map String (Int, List Int)),
  -- of a runtime wrapper's reference: the instruction it wraps
  inlineOpcodes : Ref (M.Map Int (Int, List Int)),
  runtimeResults : Ref (M.Map String (Int, String)),
  nextFunction : Ref Int,
  constants : Ref (List Constant),
  constantIds : Ref (M.Map (Int, String, U64) Int),
  nextConstant : Ref Int,
  functions : Ref (M.Map Int FunctionCode),
  sites : Ref (List SourceSite),
  siteIds : Ref (M.Map (String, Int, Int, Int, Int) Int),
  nextSite : Ref Int,
  references : Ref (List Reference),
  nextReference : Ref Int,
  constructors : Ref (M.Map String (Int, Int)),
  dictionaries : Ref (M.Map String DictionaryLayout),
  methods : Ref (M.Map (String, String) MethodLayout),
  staticMethods : Ref (M.Map (String, String) StaticMethod),
  receivers : Ref (M.Map String (String, Int, Int)),
  nativeSites : Ref (M.Map String (Loc -> Int)),
}
public export data FunctionEmit = FunctionEmit {
  unit : FunctionUnit,
  code : Ref (List AsmItem),
  nextLabel : Ref Int,
  nextSlot : Ref Int,
  fallthroughTarget : Option Int,
  stackBase : Int,
  allowTailCalls : Bool,
}

export
newState : Unit -> EmitState
newState () =
  EmitState
    (Ref empty)
    (Ref [])
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref 0)
    (Ref [])
    (Ref empty)
    (Ref 0)
    (Ref empty)
    (Ref [NoSourceSite])
    (Ref empty)
    (Ref 1)
    (Ref [])
    (Ref 0)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)
    (Ref empty)

export
newFunction : FunctionUnit -> FunctionEmit
newFunction unit =
  FunctionEmit unit (Ref []) (Ref 0) (Ref unit.frame.slotCount) None 0 True

export
write : FunctionEmit -> AsmItem -> Unit
write output item = output.code := item :: !output.code

export
instruction : FunctionEmit -> Int -> List Int -> Unit
instruction output opcode operands =
  write output (Emit opcode (map Immediate operands))

export
freshLabel : FunctionEmit -> Int
freshLabel output =
  let label = !output.nextLabel
  output.nextLabel := label + 1
  label

export
frameIndex : EmitState -> String -> Int -> Result EmitFault Int
frameIndex state owner identity = match M.get (owner, identity) !state.frameIds
  Some index => Ok index
  None => Err (EmitFault owner "frame is missing from the function index")

export
reserveFrame : EmitState -> String -> FunctionFrame -> Result EmitFault Int
reserveFrame state owner frame =
  let key = (owner, frame.identity)
  if M.has key !state.frameIds then
    Err (EmitFault owner "duplicate frame identity")
  else
    let index = !state.nextFunction
    let name =
      if frame.identity == 0 then
        owner
      else
        "<lambda:" ++ encodePair owner (intToString frame.identity) ++ ">"
    state.nextFunction := index + 1
    state.frameIds := M.insert key index !state.frameIds
    state.units := FunctionUnit owner name index frame :: !state.units
    do
      reserveClauses state owner frame.clauses
      Ok index

reserveClauses : EmitState ->
  String ->
  List FramedClause ->
  Result EmitFault Unit
reserveClauses state owner = go
  where
    go [] = Ok ()
    go (clause :: rest) = do
      reserveNode state owner clause.body
      go rest

reserveNode : EmitState -> String -> FramedNode -> Result EmitFault Unit
reserveNode state owner node = do
  reserveNested state owner node.functions
  reserveChildren state owner node.children

reserveNested : EmitState ->
  String ->
  List (Int, FunctionFrame) ->
  Result EmitFault Unit
reserveNested state owner = go
  where
    go [] = Ok ()
    go ((_, frame) :: rest) = do
      _ <- reserveFrame state owner frame
      go rest

reserveChildren : EmitState ->
  String ->
  List (ChildRole, FramedNode) ->
  Result EmitFault Unit
reserveChildren state owner = go
  where
    go [] = Ok ()
    go ((_, child) :: rest) = do
      reserveNode state owner child
      go rest

intern : EmitState -> (Int, String, U64) -> Constant -> Int
intern state key constant = match M.get key !state.constantIds
  Some index => index
  None =>
    let index = !state.nextConstant
    state.nextConstant := index + 1
    state.constantIds := M.insert key index !state.constantIds
    state.constants := constant :: !state.constants
    index

wideBits : Int -> Int -> U64
wideBits high low =
  u64BitOr (u64ShiftLeft (u64Truncate high) 32) (u64Truncate low)

number : EmitState -> Int -> NumberKind -> U64 -> Int
number state tag kind bits =
  intern state (tag, "", bits) (NumberConstant kind bits)

export
literal : EmitState -> Lit -> Result EmitFault Int
literal state (LInt value) = Ok (number state 0 IntBits (u64Truncate value))
literal state (LFloat value) =
  let bits =
    fold
      (acc byte => u64BitOr (u64ShiftLeft acc 8) (u64Truncate byte))
      (u64Truncate 0)
      (toList (floatToBytes64 value))
  Ok (number state 1 FloatBits bits)
literal state (LU64 high low) = wideLiteral state 2 U64Bits high low
literal state (LI64 high low) = wideLiteral state 3 I64Bits high low
literal state (LByte value) =
  if value < 0 || value > 255 then
    Err (EmitFault "literal" "byte outside U8 range")
  else
    Ok (number state 4 U8Bits (u64Truncate value))
literal state (LString value) =
  Ok (intern state (5, value, 0) (TextConstant value))
literal state (LChar value) =
  let chars = stringToChars value
  if length chars /= 1 then
    Err (EmitFault "literal" "character must contain one scalar")
  else
    let scalar = charCode chars[0]
    Ok (intern state (6, "", u64Truncate scalar) (CharConstant scalar))
literal state (LBool value) =
  Ok (intern state (7, "", if value then 1 else 0) (BoolConstant value))
literal state LUnit = Ok (intern state (8, "", 0) UnitConstant)

wideLiteral : EmitState ->
  Int ->
  NumberKind ->
  Int ->
  Int ->
  Result EmitFault Int
wideLiteral state tag kind high low =
  if high < 0 || high > 4294967295 || low < 0 || low > 4294967295 then
    Err
      (EmitFault "literal" "wide integer halves must be unsigned 32-bit words")
  else
    Ok (number state tag kind (wideBits high low))

export
orderedUnits : EmitState -> List FunctionUnit
orderedUnits state = reverse !state.units

export
orderedConstants : EmitState -> List Constant
orderedConstants state = reverse !state.constants

export
sourceSite : EmitState -> Loc -> Int
sourceSite state (Loc file line column endLine endColumn) =
  if file == "" || line <= 0 then
    0
  else
    let key = (file, line, column, endLine, endColumn)
    match M.get key !state.siteIds
      Some index => index
      None =>
        let index = !state.nextSite
        state.nextSite := index + 1
        state.siteIds := M.insert key index !state.siteIds
        state.sites :=
          SourceSite file line column endLine endColumn :: !state.sites
        index

export
freshSlot : FunctionEmit -> Int
freshSlot output =
  let slot = !output.nextSlot
  output.nextSlot := slot + 1
  slot

export
reference : EmitState -> Reference -> Int
reference state value =
  let index = !state.nextReference
  state.nextReference := index + 1
  state.references := value :: !state.references
  index

export
constructorConstant : EmitState -> Int -> Int
constructorConstant state index =
  intern state (9, "", u64Truncate index) (ConstructorConstant index)

export
failure : FunctionEmit -> String -> Result EmitFault a
failure output message = Err (EmitFault output.unit.name message)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FunctionFrame" false) (mem "FramedNode" false) (mem "FramedClause" false) (mem "ChildRole" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Constant" true) (mem "NumberKind" true) (mem "FunctionCode" false) (mem "SourceSite" true) (mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "BinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DData Public "EmitFault" () ((variant "EmitFault" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "EmitFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EmitFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "EmitFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EmitFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "EmitFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EmitFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DData Public "FunctionUnit" () ((variant "FunctionUnit" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "index" (TyCon "Int")) (field "frame" (TyCon "FunctionFrame"))))) ())
(DData Public "DictionaryLayout" () ((variant "DictionaryLayout" (ConNamed (field "templateRef" (TyCon "Int")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "imported" (TyCon "Bool"))))) ())
(DData Public "MethodLayout" () ((variant "MethodLayout" (ConNamed (field "field" (TyCon "Int")) (field "contexts" (TyCon "Int"))))) ())
(DData Public "StaticMethod" () ((variant "StaticMethod" (ConNamed (field "iface" (TyCon "String")) (field "arity" (TyCon "Int")) (field "target" (TyCon "Int")) (field "contexts" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "parameters" (TyCon "Int"))))) ())
(DData Public "EmitState" () ((variant "EmitState" (ConNamed (field "binderTypes" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "units" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FunctionUnit")))) (field "frameIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int")))) (field "globals" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "globalValues" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))) (field "globalBinders" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "BinderId")))) (field "runtimeConstants" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "inlineOpcodes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "runtimeResults" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String"))))) (field "nextFunction" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "constants" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Constant")))) (field "constantIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "U64"))) (TyCon "Int")))) (field "nextConstant" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "functions" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "FunctionCode")))) (field "sites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SourceSite")))) (field "siteIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))) (field "nextSite" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "references" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Reference")))) (field "nextReference" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "constructors" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "dictionaries" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "DictionaryLayout")))) (field "methods" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "MethodLayout")))) (field "staticMethods" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "StaticMethod")))) (field "receivers" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))) (field "nativeSites" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Int")))))))) ())
(DData Public "FunctionEmit" () ((variant "FunctionEmit" (ConNamed (field "unit" (TyCon "FunctionUnit")) (field "code" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AsmItem")))) (field "nextLabel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "nextSlot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fallthroughTarget" (TyApp (TyCon "Option") (TyCon "Int"))) (field "stackBase" (TyCon "Int")) (field "allowTailCalls" (TyCon "Bool"))))) ())
(DTypeSig true "newState" (TyFun (TyCon "Unit") (TyCon "EmitState")))
(DFunDef false "newState" ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EmitState") (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EListLit (EVar "NoSourceSite")))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 1)))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (EVar "empty"))))
(DTypeSig true "newFunction" (TyFun (TyCon "FunctionUnit") (TyCon "FunctionEmit")))
(DFunDef false "newFunction" ((PVar "unit")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FunctionEmit") (EVar "unit")) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EFieldAccess (EFieldAccess (EVar "unit") "frame") "slotCount"))) (EVar "None")) (ELit (LInt 0))) (EVar "True")))
(DTypeSig true "write" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "AsmItem") (TyCon "Unit"))))
(DFunDef false "write" ((PVar "output") (PVar "item")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "code")) (EBinOp "::" (EVar "item") (EUnOp "!" (EFieldAccess (EVar "output") "code")))))
(DTypeSig true "instruction" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "instruction" ((PVar "output") (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EVar "map") (EVar "Immediate")) (EVar "operands")))))
(DTypeSig true "freshLabel" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "freshLabel" ((PVar "output")) (EBlock (DoLet false false (PVar "label") (EUnOp "!" (EFieldAccess (EVar "output") "nextLabel"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "nextLabel")) (EBinOp "+" (EVar "label") (ELit (LInt 1))))) (DoExpr (EVar "label"))))
(DTypeSig true "frameIndex" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))
(DFunDef false "frameIndex" ((PVar "state") (PVar "owner") (PVar "identity")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "identity"))) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "Ok") (EVar "index"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "frame is missing from the function index")))))))
(DTypeSig true "reserveFrame" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))
(DFunDef false "reserveFrame" ((PVar "state") (PVar "owner") (PVar "frame")) (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EFieldAccess (EVar "frame") "identity"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "duplicate frame identity")))) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction"))) (DoLet false false (PVar "name") (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "identity") (ELit (LInt 0))) (EVar "owner") (EBinOp "++" (EBinOp "++" (ELit (LString "<lambda:")) (EApp (EApp (EVar "encodePair") (EVar "owner")) (EApp (EVar "intToString") (EFieldAccess (EVar "frame") "identity")))) (ELit (LString ">"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "frameIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "units")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "FunctionUnit") (EVar "owner")) (EVar "name")) (EVar "index")) (EVar "frame")) (EUnOp "!" (EFieldAccess (EVar "state") "units"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveClauses") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "frame") "clauses"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "index"))))))))))
(DTypeSig false "reserveClauses" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FramedClause")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveClauses" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "clause") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNode") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "clause") "body"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "reserveNode" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveNode" ((PVar "state") (PVar "owner") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNested") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "node") "functions"))) (ELam (PWild) (EApp (EApp (EApp (EVar "reserveChildren") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "node") "children")))))
(DTypeSig false "reserveNested" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveNested" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple PWild (PVar "frame")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "owner")) (EVar "frame"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "reserveChildren" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveChildren" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple PWild (PVar "child")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNode") (EVar "state")) (EVar "owner")) (EVar "child"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "intern" (TyFun (TyCon "EmitState") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "U64")) (TyFun (TyCon "Constant") (TyCon "Int")))))
(DFunDef false "intern" ((PVar "state") (PVar "key") (PVar "constant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "constantIds"))) (arm (PCon "Some" (PVar "index")) () (EVar "index")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextConstant"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextConstant")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constantIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "constantIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constants")) (EBinOp "::" (EVar "constant") (EUnOp "!" (EFieldAccess (EVar "state") "constants"))))) (DoExpr (EVar "index"))))))
(DTypeSig false "wideBits" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U64"))))
(DFunDef false "wideBits" ((PVar "high") (PVar "low")) (EApp (EApp (EVar "u64BitOr") (EApp (EApp (EVar "u64ShiftLeft") (EApp (EVar "u64Truncate") (EVar "high"))) (ELit (LInt 32)))) (EApp (EVar "u64Truncate") (EVar "low"))))
(DTypeSig false "number" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyFun (TyCon "NumberKind") (TyFun (TyCon "U64") (TyCon "Int"))))))
(DFunDef false "number" ((PVar "state") (PVar "tag") (PVar "kind") (PVar "bits")) (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (EVar "tag") (ELit (LString "")) (EVar "bits"))) (EApp (EApp (EVar "NumberConstant") (EVar "kind")) (EVar "bits"))))
(DTypeSig true "literal" (TyFun (TyCon "EmitState") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))
(DFunDef false "literal" ((PVar "state") (PCon "LInt" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 0))) (EVar "IntBits")) (EApp (EVar "u64Truncate") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LFloat" (PVar "value"))) (EBlock (DoLet false false (PVar "bits") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "byte")) (EApp (EApp (EVar "u64BitOr") (EApp (EApp (EVar "u64ShiftLeft") (EVar "acc")) (ELit (LInt 8)))) (EApp (EVar "u64Truncate") (EVar "byte"))))) (EApp (EVar "u64Truncate") (ELit (LInt 0)))) (EApp (EVar "toList") (EApp (EVar "floatToBytes64") (EVar "value"))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 1))) (EVar "FloatBits")) (EVar "bits"))))))
(DFunDef false "literal" ((PVar "state") (PCon "LU64" (PVar "high") (PVar "low"))) (EApp (EApp (EApp (EApp (EApp (EVar "wideLiteral") (EVar "state")) (ELit (LInt 2))) (EVar "U64Bits")) (EVar "high")) (EVar "low")))
(DFunDef false "literal" ((PVar "state") (PCon "LI64" (PVar "high") (PVar "low"))) (EApp (EApp (EApp (EApp (EApp (EVar "wideLiteral") (EVar "state")) (ELit (LInt 3))) (EVar "I64Bits")) (EVar "high")) (EVar "low")))
(DFunDef false "literal" ((PVar "state") (PCon "LByte" (PVar "value"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "value") (ELit (LInt 0))) (EBinOp ">" (EVar "value") (ELit (LInt 255)))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "byte outside U8 range")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 4))) (EVar "U8Bits")) (EApp (EVar "u64Truncate") (EVar "value"))))))
(DFunDef false "literal" ((PVar "state") (PCon "LString" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 5)) (EVar "value") (ELit (LInt 0)))) (EApp (EVar "TextConstant") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LChar" (PVar "value"))) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "value"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "chars")) (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "character must contain one scalar")))) (EBlock (DoLet false false (PVar "scalar") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 6)) (ELit (LString "")) (EApp (EVar "u64Truncate") (EVar "scalar")))) (EApp (EVar "CharConstant") (EVar "scalar"))))))))))
(DFunDef false "literal" ((PVar "state") (PCon "LBool" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 7)) (ELit (LString "")) (EIf (EVar "value") (ELit (LInt 1)) (ELit (LInt 0))))) (EApp (EVar "BoolConstant") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 8)) (ELit (LString "")) (ELit (LInt 0)))) (EVar "UnitConstant"))))
(DTypeSig false "wideLiteral" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyFun (TyCon "NumberKind") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))
(DFunDef false "wideLiteral" ((PVar "state") (PVar "tag") (PVar "kind") (PVar "high") (PVar "low")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "high") (ELit (LInt 0))) (EBinOp ">" (EVar "high") (ELit (LInt 4294967295)))) (EBinOp "<" (EVar "low") (ELit (LInt 0)))) (EBinOp ">" (EVar "low") (ELit (LInt 4294967295)))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "wide integer halves must be unsigned 32-bit words")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (EVar "tag")) (EVar "kind")) (EApp (EApp (EVar "wideBits") (EVar "high")) (EVar "low"))))))
(DTypeSig true "orderedUnits" (TyFun (TyCon "EmitState") (TyApp (TyCon "List") (TyCon "FunctionUnit"))))
(DFunDef false "orderedUnits" ((PVar "state")) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "units"))))
(DTypeSig true "orderedConstants" (TyFun (TyCon "EmitState") (TyApp (TyCon "List") (TyCon "Constant"))))
(DFunDef false "orderedConstants" ((PVar "state")) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "constants"))))
(DTypeSig true "sourceSite" (TyFun (TyCon "EmitState") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sourceSite" ((PVar "state") (PCon "Loc" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "<=" (EVar "line") (ELit (LInt 0)))) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "key") (ETuple (EVar "file") (EVar "line") (EVar "column") (EVar "endLine") (EVar "endColumn"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "siteIds"))) (arm (PCon "Some" (PVar "index")) () (EVar "index")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextSite"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextSite")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "siteIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "index")) (EUnOp "!" (EFieldAccess (EVar "state") "siteIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "sites")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "SourceSite") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")) (EUnOp "!" (EFieldAccess (EVar "state") "sites"))))) (DoExpr (EVar "index")))))))))
(DTypeSig true "freshSlot" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "freshSlot" ((PVar "output")) (EBlock (DoLet false false (PVar "slot") (EUnOp "!" (EFieldAccess (EVar "output") "nextSlot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "nextSlot")) (EBinOp "+" (EVar "slot") (ELit (LInt 1))))) (DoExpr (EVar "slot"))))
(DTypeSig true "reference" (TyFun (TyCon "EmitState") (TyFun (TyCon "Reference") (TyCon "Int"))))
(DFunDef false "reference" ((PVar "state") (PVar "value")) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextReference"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextReference")) (EBinOp "+" (EVar "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "references")) (EBinOp "::" (EVar "value") (EUnOp "!" (EFieldAccess (EVar "state") "references"))))) (DoExpr (EVar "index"))))
(DTypeSig true "constructorConstant" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "constructorConstant" ((PVar "state") (PVar "index")) (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 9)) (ELit (LString "")) (EApp (EVar "u64Truncate") (EVar "index")))) (EApp (EVar "ConstructorConstant") (EVar "index"))))
(DTypeSig true "failure" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyVar "a")))))
(DFunDef false "failure" ((PVar "output") (PVar "message")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EFieldAccess (EFieldAccess (EVar "output") "unit") "name")) (EVar "message"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FunctionFrame" false) (mem "FramedNode" false) (mem "FramedClause" false) (mem "ChildRole" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Constant" true) (mem "NumberKind" true) (mem "FunctionCode" false) (mem "SourceSite" true) (mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "BinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DData Public "EmitFault" () ((variant "EmitFault" (ConPos (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "EmitFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EmitFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "EmitFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EmitFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "EmitFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EmitFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EmitFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DData Public "FunctionUnit" () ((variant "FunctionUnit" (ConNamed (field "owner" (TyCon "String")) (field "name" (TyCon "String")) (field "index" (TyCon "Int")) (field "frame" (TyCon "FunctionFrame"))))) ())
(DData Public "DictionaryLayout" () ((variant "DictionaryLayout" (ConNamed (field "templateRef" (TyCon "Int")) (field "supers" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "imported" (TyCon "Bool"))))) ())
(DData Public "MethodLayout" () ((variant "MethodLayout" (ConNamed (field "field" (TyCon "Int")) (field "contexts" (TyCon "Int"))))) ())
(DData Public "StaticMethod" () ((variant "StaticMethod" (ConNamed (field "iface" (TyCon "String")) (field "arity" (TyCon "Int")) (field "target" (TyCon "Int")) (field "contexts" (TyCon "Int")) (field "requirements" (TyCon "Int")) (field "parameters" (TyCon "Int"))))) ())
(DData Public "EmitState" () ((variant "EmitState" (ConNamed (field "binderTypes" (TyApp (TyCon "Ref") (TyCon "BinderTypeTable"))) (field "units" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "FunctionUnit")))) (field "frameIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int")))) (field "globals" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "globalValues" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))) (field "globalBinders" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "BinderId")))) (field "runtimeConstants" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "inlineOpcodes" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))) (field "runtimeResults" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String"))))) (field "nextFunction" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "constants" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Constant")))) (field "constantIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "U64"))) (TyCon "Int")))) (field "nextConstant" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "functions" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "FunctionCode")))) (field "sites" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "SourceSite")))) (field "siteIds" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Int")))) (field "nextSite" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "references" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Reference")))) (field "nextReference" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "constructors" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "dictionaries" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "DictionaryLayout")))) (field "methods" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "MethodLayout")))) (field "staticMethods" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "StaticMethod")))) (field "receivers" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))) (field "nativeSites" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Int")))))))) ())
(DData Public "FunctionEmit" () ((variant "FunctionEmit" (ConNamed (field "unit" (TyCon "FunctionUnit")) (field "code" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "AsmItem")))) (field "nextLabel" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "nextSlot" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "fallthroughTarget" (TyApp (TyCon "Option") (TyCon "Int"))) (field "stackBase" (TyCon "Int")) (field "allowTailCalls" (TyCon "Bool"))))) ())
(DTypeSig true "newState" (TyFun (TyCon "Unit") (TyCon "EmitState")))
(DFunDef false "newState" ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EmitState") (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EListLit (EVar "NoSourceSite")))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 1)))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (EMethodRef "empty"))))
(DTypeSig true "newFunction" (TyFun (TyCon "FunctionUnit") (TyCon "FunctionEmit")))
(DFunDef false "newFunction" ((PVar "unit")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "FunctionEmit") (EVar "unit")) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (EFieldAccess (EFieldAccess (EVar "unit") "frame") "slotCount"))) (EVar "None")) (ELit (LInt 0))) (EVar "True")))
(DTypeSig true "write" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "AsmItem") (TyCon "Unit"))))
(DFunDef false "write" ((PVar "output") (PVar "item")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "code")) (EBinOp "::" (EVar "item") (EUnOp "!" (EFieldAccess (EVar "output") "code")))))
(DTypeSig true "instruction" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "instruction" ((PVar "output") (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EMethodRef "map") (EVar "Immediate")) (EVar "operands")))))
(DTypeSig true "freshLabel" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "freshLabel" ((PVar "output")) (EBlock (DoLet false false (PVar "label") (EUnOp "!" (EFieldAccess (EVar "output") "nextLabel"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "nextLabel")) (EBinOp "+" (EVar "label") (ELit (LInt 1))))) (DoExpr (EVar "label"))))
(DTypeSig true "frameIndex" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))
(DFunDef false "frameIndex" ((PVar "state") (PVar "owner") (PVar "identity")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "owner") (EVar "identity"))) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))) (arm (PCon "Some" (PVar "index")) () (EApp (EVar "Ok") (EMethodRef "index"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "frame is missing from the function index")))))))
(DTypeSig true "reserveFrame" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))
(DFunDef false "reserveFrame" ((PVar "state") (PVar "owner") (PVar "frame")) (EBlock (DoLet false false (PVar "key") (ETuple (EVar "owner") (EFieldAccess (EVar "frame") "identity"))) (DoExpr (EIf (EApp (EApp (EVar "M.has") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "owner")) (ELit (LString "duplicate frame identity")))) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction"))) (DoLet false false (PVar "name") (EIf (EBinOp "==" (EFieldAccess (EVar "frame") "identity") (ELit (LInt 0))) (EVar "owner") (EBinOp "++" (EBinOp "++" (ELit (LString "<lambda:")) (EApp (EApp (EVar "encodePair") (EVar "owner")) (EApp (EVar "intToString") (EFieldAccess (EVar "frame") "identity")))) (ELit (LString ">"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "frameIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "frameIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "units")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "FunctionUnit") (EVar "owner")) (EVar "name")) (EMethodRef "index")) (EVar "frame")) (EUnOp "!" (EFieldAccess (EVar "state") "units"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveClauses") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "frame") "clauses"))) (ELam (PWild) (EApp (EVar "Ok") (EMethodRef "index"))))))))))
(DTypeSig false "reserveClauses" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FramedClause")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveClauses" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "clause") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNode") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "clause") "body"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "reserveNode" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveNode" ((PVar "state") (PVar "owner") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNested") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "node") "functions"))) (ELam (PWild) (EApp (EApp (EApp (EVar "reserveChildren") (EVar "state")) (EVar "owner")) (EFieldAccess (EVar "node") "children")))))
(DTypeSig false "reserveNested" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FunctionFrame"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveNested" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple PWild (PVar "frame")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveFrame") (EVar "state")) (EVar "owner")) (EVar "frame"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "reserveChildren" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ChildRole") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "reserveChildren" ((PVar "state") (PVar "owner")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple PWild (PVar "child")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "reserveNode") (EVar "state")) (EVar "owner")) (EVar "child"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig false "intern" (TyFun (TyCon "EmitState") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "U64")) (TyFun (TyCon "Constant") (TyCon "Int")))))
(DFunDef false "intern" ((PVar "state") (PVar "key") (PVar "constant")) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "constantIds"))) (arm (PCon "Some" (PVar "index")) () (EMethodRef "index")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextConstant"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextConstant")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constantIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "constantIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "constants")) (EBinOp "::" (EVar "constant") (EUnOp "!" (EFieldAccess (EVar "state") "constants"))))) (DoExpr (EMethodRef "index"))))))
(DTypeSig false "wideBits" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U64"))))
(DFunDef false "wideBits" ((PVar "high") (PVar "low")) (EApp (EApp (EVar "u64BitOr") (EApp (EApp (EVar "u64ShiftLeft") (EApp (EVar "u64Truncate") (EVar "high"))) (ELit (LInt 32)))) (EApp (EVar "u64Truncate") (EVar "low"))))
(DTypeSig false "number" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyFun (TyCon "NumberKind") (TyFun (TyCon "U64") (TyCon "Int"))))))
(DFunDef false "number" ((PVar "state") (PVar "tag") (PVar "kind") (PVar "bits")) (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (EVar "tag") (ELit (LString "")) (EVar "bits"))) (EApp (EApp (EVar "NumberConstant") (EVar "kind")) (EVar "bits"))))
(DTypeSig true "literal" (TyFun (TyCon "EmitState") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))
(DFunDef false "literal" ((PVar "state") (PCon "LInt" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 0))) (EVar "IntBits")) (EApp (EVar "u64Truncate") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LFloat" (PVar "value"))) (EBlock (DoLet false false (PVar "bits") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "byte")) (EApp (EApp (EVar "u64BitOr") (EApp (EApp (EVar "u64ShiftLeft") (EVar "acc")) (ELit (LInt 8)))) (EApp (EVar "u64Truncate") (EVar "byte"))))) (EApp (EVar "u64Truncate") (ELit (LInt 0)))) (EApp (EMethodRef "toList") (EApp (EVar "floatToBytes64") (EVar "value"))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 1))) (EVar "FloatBits")) (EVar "bits"))))))
(DFunDef false "literal" ((PVar "state") (PCon "LU64" (PVar "high") (PVar "low"))) (EApp (EApp (EApp (EApp (EApp (EVar "wideLiteral") (EVar "state")) (ELit (LInt 2))) (EVar "U64Bits")) (EVar "high")) (EVar "low")))
(DFunDef false "literal" ((PVar "state") (PCon "LI64" (PVar "high") (PVar "low"))) (EApp (EApp (EApp (EApp (EApp (EVar "wideLiteral") (EVar "state")) (ELit (LInt 3))) (EVar "I64Bits")) (EVar "high")) (EVar "low")))
(DFunDef false "literal" ((PVar "state") (PCon "LByte" (PVar "value"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "value") (ELit (LInt 0))) (EBinOp ">" (EVar "value") (ELit (LInt 255)))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "byte outside U8 range")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (ELit (LInt 4))) (EVar "U8Bits")) (EApp (EVar "u64Truncate") (EVar "value"))))))
(DFunDef false "literal" ((PVar "state") (PCon "LString" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 5)) (EVar "value") (ELit (LInt 0)))) (EApp (EVar "TextConstant") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LChar" (PVar "value"))) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "value"))) (DoExpr (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "chars")) (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "character must contain one scalar")))) (EBlock (DoLet false false (PVar "scalar") (EApp (EVar "charCode") (EApp (EApp (EVar "$core.index") (EVar "chars")) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 6)) (ELit (LString "")) (EApp (EVar "u64Truncate") (EVar "scalar")))) (EApp (EVar "CharConstant") (EVar "scalar"))))))))))
(DFunDef false "literal" ((PVar "state") (PCon "LBool" (PVar "value"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 7)) (ELit (LString "")) (EIf (EVar "value") (ELit (LInt 1)) (ELit (LInt 0))))) (EApp (EVar "BoolConstant") (EVar "value")))))
(DFunDef false "literal" ((PVar "state") (PCon "LUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 8)) (ELit (LString "")) (ELit (LInt 0)))) (EVar "UnitConstant"))))
(DTypeSig false "wideLiteral" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyFun (TyCon "NumberKind") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))))))
(DFunDef false "wideLiteral" ((PVar "state") (PVar "tag") (PVar "kind") (PVar "high") (PVar "low")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "high") (ELit (LInt 0))) (EBinOp ">" (EVar "high") (ELit (LInt 4294967295)))) (EBinOp "<" (EVar "low") (ELit (LInt 0)))) (EBinOp ">" (EVar "low") (ELit (LInt 4294967295)))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "literal"))) (ELit (LString "wide integer halves must be unsigned 32-bit words")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "number") (EVar "state")) (EVar "tag")) (EVar "kind")) (EApp (EApp (EVar "wideBits") (EVar "high")) (EVar "low"))))))
(DTypeSig true "orderedUnits" (TyFun (TyCon "EmitState") (TyApp (TyCon "List") (TyCon "FunctionUnit"))))
(DFunDef false "orderedUnits" ((PVar "state")) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "units"))))
(DTypeSig true "orderedConstants" (TyFun (TyCon "EmitState") (TyApp (TyCon "List") (TyCon "Constant"))))
(DFunDef false "orderedConstants" ((PVar "state")) (EApp (EVar "reverse") (EUnOp "!" (EFieldAccess (EVar "state") "constants"))))
(DTypeSig true "sourceSite" (TyFun (TyCon "EmitState") (TyFun (TyCon "Loc") (TyCon "Int"))))
(DFunDef false "sourceSite" ((PVar "state") (PCon "Loc" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "<=" (EVar "line") (ELit (LInt 0)))) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "key") (ETuple (EVar "file") (EVar "line") (EVar "column") (EVar "endLine") (EVar "endColumn"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "siteIds"))) (arm (PCon "Some" (PVar "index")) () (EMethodRef "index")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextSite"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextSite")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "siteIds")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EMethodRef "index")) (EUnOp "!" (EFieldAccess (EVar "state") "siteIds"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "sites")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "SourceSite") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn")) (EUnOp "!" (EFieldAccess (EVar "state") "sites"))))) (DoExpr (EMethodRef "index")))))))))
(DTypeSig true "freshSlot" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "freshSlot" ((PVar "output")) (EBlock (DoLet false false (PVar "slot") (EUnOp "!" (EFieldAccess (EVar "output") "nextSlot"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "nextSlot")) (EBinOp "+" (EVar "slot") (ELit (LInt 1))))) (DoExpr (EVar "slot"))))
(DTypeSig true "reference" (TyFun (TyCon "EmitState") (TyFun (TyCon "Reference") (TyCon "Int"))))
(DFunDef false "reference" ((PVar "state") (PVar "value")) (EBlock (DoLet false false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextReference"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextReference")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "references")) (EBinOp "::" (EVar "value") (EUnOp "!" (EFieldAccess (EVar "state") "references"))))) (DoExpr (EMethodRef "index"))))
(DTypeSig true "constructorConstant" (TyFun (TyCon "EmitState") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "constructorConstant" ((PVar "state") (PVar "index")) (EApp (EApp (EApp (EVar "intern") (EVar "state")) (ETuple (ELit (LInt 9)) (ELit (LString "")) (EApp (EVar "u64Truncate") (EMethodRef "index")))) (EApp (EVar "ConstructorConstant") (EMethodRef "index"))))
(DTypeSig true "failure" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyVar "a")))))
(DFunDef false "failure" ((PVar "output") (PVar "message")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EFieldAccess (EFieldAccess (EVar "output") "unit") "name")) (EVar "message"))))
