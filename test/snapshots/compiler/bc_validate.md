# META
source_lines=733
stages=DESUGAR,MARK
# SOURCE
import backend.bc_object.{
  BytecodeObject, FunctionCode, Constant(..), NumberKind(..), Reference(..),
  SourceSite(..), SwitchArm(..)
}
import backend.bc_isa as ISA
import backend.bc_isa.{Instruction(..), OperandKind(..), Flow(..)}
import backend.runtime_layout.{abiVersion, reservedTypeBase}
import array as A
import map as M
import string.{contains}
import list.{zip}
import bytes as B

-- Function faults carry a function index and byte offset; metadata faults use
-- owner (-1) and the affected table index.
public export data ValidationFault =
  ValidationFault Int Int String
  deriving (Eq, Debug, Display)

data Tables = Tables {
  constants : Array Constant,
  references : Array Reference,
  functions : Array FunctionCode,
  siteCount : Int,
  switches : Array SwitchEdges,
  switchBudget : Ref Int,
}

data SwitchEdges = SwitchEdges { targets : List Int, count : Int }

switchEdges : Constant -> SwitchEdges
switchEdges (SwitchConstant arms fallback) =
  let unique =
    fold
      (seen (SwitchArm _ target) => M.insert target () seen)
      (M.insert fallback () empty)
      arms
  let targets = M.keys unique
  SwitchEdges targets (length targets)
switchEdges _ = SwitchEdges [] 0

chargeSwitch : Tables -> Int -> CodeNode -> Result ValidationFault Unit
chargeSwitch tables owner node =
  let remaining = !tables.switchBudget - tables.switches[node.operands[0]].count
  tables.switchBudget := remaining
  require owner node.at (remaining >= 0) "switch validation work limit exceeded"

data CodeNode = CodeNode {
  at : Int,
  next : Int,
  instruction : Instruction,
  row : ISA.OpcodeRow,
  operands : Array Int,
}

require : Int -> Int -> Bool -> String -> Result ValidationFault Unit
require owner at condition reason =
  if condition then Ok () else Err (ValidationFault owner at reason)

unsigned : Int -> Bool
unsigned value = value >= 0 && value <= 4294967295

identityValid : String -> Bool
identityValid name = name /= "" && not (contains "\0" name)

within : Int -> Int -> Bool
within size index = index >= 0 && index < size

walk : (Int -> a -> Result ValidationFault Unit) ->
  List a ->
  Result ValidationFault Unit
walk check values = go 0 values
  where
    go _ [] = Ok ()
    go index (value :: rest) = do
      check index value
      go (index + 1) rest

referenceAt : Tables -> Int -> Int -> Int -> Result ValidationFault Reference
referenceAt tables owner at index = do
  require
    owner
    at
    (within (length tables.references) index)
    "reference index out of bounds"
  Ok tables.references[index]

callArity : Tables -> Int -> Int -> Int -> Result ValidationFault Int
callArity tables owner at index = do
  reference <- referenceAt tables owner at index
  match reference
    BytecodeFunction target => do
      require
        owner
        at
        (within (length tables.functions) target)
        "function index out of bounds"
      Ok tables.functions[target].argumentCount
    NativeFunction _ _ arity => Ok arity
    _ => Err (ValidationFault owner at "reference is not callable")

dictionaryRef : Tables -> Int -> Result ValidationFault Unit
dictionaryRef tables index = do
  reference <- referenceAt tables (-1) index index
  match reference
    DictionaryReference _ _ _ _ _ => Ok ()
    DictionaryDefinition _ _ _ _ _ => Ok ()
    _ => Err (ValidationFault (-1) index "reference is not a dictionary")

requireClosed : Tables -> Int -> Int -> Int -> Result ValidationFault Unit
requireClosed tables owner at index = do
  reference <- referenceAt tables owner at index
  match reference
    BytecodeFunction target =>
      require
        owner
        at
        (tables.functions[target].captureCount == 0)
        "capturing function needs a closure"
    _ => Ok ()

checkReference : String ->
  Tables ->
  Int ->
  Reference ->
  Result ValidationFault Unit
checkReference moduleOwner tables index reference =
  let named name =
    require (-1) index (identityValid name) "invalid symbolic identity"
  match reference
    BytecodeFunction target =>
      require
        (-1)
        index
        (within (length tables.functions) target)
        "function index out of bounds"
    NativeFunction moduleName name arity => do
      named moduleName
      named name
      require (-1) index (unsigned arity) "invalid native arity"
    RuntimeExtern name => named name
    TypeReference moduleName name => do
      named moduleName
      named name
    TypeDefinition moduleName name identity => do
      named moduleName
      named name
      require
        (-1)
        index
        (moduleName == moduleOwner)
        "type definition has a foreign owner"
      require
        (-1)
        index
        (identity > 0 && identity < reservedTypeBase)
        "invalid planned type identity"
      require
        (-1)
        index
        (moduleName /= "core"
          || not
            (name == "Option"
              || name == "Result"
              || name == "Ordering"
              || name == "Bool"
              || name == "List"))
        "runtime type cannot be redefined"
    ConstructorReference typeRef name ordinal arity => do
      named name
      require
        (-1)
        index
        (unsigned ordinal && unsigned arity)
        "invalid constructor metadata"
      target <- referenceAt tables (-1) index typeRef
      match target
        TypeReference _ _ | TypeDefinition _ _ _ => Ok ()
        _ => Err (ValidationFault (-1) index "constructor owner is not a type")
    DictionaryReference iface instance supers prerequisites slots => do
      named iface
      named instance
      require
        (-1)
        index
        (unsigned supers
          && unsigned prerequisites
          && unsigned slots
          && supers + prerequisites + slots <= 4294967295)
        "invalid dictionary witness counts"
    DictionaryDefinition iface instance methods supers prerequisites => do
      named iface
      named instance
      walk
        (_ target => do
          _ <- callArity tables (-1) index target
          requireClosed tables (-1) index target)
        methods
      walk (_ => dictionaryRef tables) supers
      walk (_ => dictionaryRef tables) prerequisites
    DictionaryTemplate iface instance methods supers prerequisites => do
      named iface
      named instance
      require
        (-1)
        index
        (unsigned supers
          && unsigned prerequisites
          && supers + prerequisites <= 4294967295)
        "invalid dictionary witness counts"
      walk
        (_ target => do
          _ <- callArity tables (-1) index target
          requireClosed tables (-1) index target)
        methods
    GlobalDefinition name => named name
    GlobalImport moduleName name => do
      named moduleName
      named name

checkDefinitions : Tables -> List Reference -> Result ValidationFault Unit
checkDefinitions tables references =
  let ids = Ref empty
  let names = Ref empty
  let constructorNames = Ref empty
  let constructorOrdinals = Ref empty
  walk
    (index reference => match reference
      TypeDefinition moduleName name identity => do
        let key = (moduleName, name)
        require
          (-1)
          index
          (option True (== key) (M.get identity !ids))
          "planned type identity names distinct types"
        require
          (-1)
          index
          (option True (== identity) (M.get key !names))
          "type has conflicting planned identities"
        let _ = ids := M.insert identity key !ids
        let _ = names := M.insert key identity !names
        Ok ()
      ConstructorReference _ name ordinal arity => do
        (moduleName, owner, _) <- constructorIdentity tables index index
        let nameKey = (moduleName, owner, name)
        let ordinalKey = (moduleName, owner, ordinal)
        require
          (-1)
          index
          (option True (== (ordinal, arity)) (M.get nameKey !constructorNames))
          "constructor name has conflicting metadata"
        require
          (-1)
          index
          (option
            True
            (== (name, arity))
            (M.get ordinalKey !constructorOrdinals))
          "constructor ordinal has conflicting metadata"
        let _ =
          constructorNames :=
            M.insert nameKey (ordinal, arity) !constructorNames
        let _ =
          constructorOrdinals :=
            M.insert ordinalKey (name, arity) !constructorOrdinals
        Ok ()
      _ => Ok ())
    references

numberFits : NumberKind -> U64 -> Bool
numberFits IntBits bits =
  bits <= 0x3fffffffffffffff || bits >= 0xc000000000000000
numberFits FloatBits _ = True
numberFits U8Bits bits = bits <= 255
numberFits U16Bits bits = bits <= 65535
numberFits U32Bits bits = bits <= 0xffffffff
numberFits U64Bits _ = True
numberFits I32Bits bits = bits <= 0xffffffff
numberFits I64Bits _ = True

checkConstant : Tables -> Int -> Constant -> Result ValidationFault Unit
checkConstant _ index (NumberConstant kind bits) =
  require
    (-1)
    index
    (numberFits kind bits)
    "numeric constant exceeds its representation"
checkConstant _ _ (TextConstant _) = Ok ()
checkConstant _ index (CharConstant scalar) =
  require
    (-1)
    index
    (scalar >= 0
      && scalar <= 0x10ffff
      && not (scalar >= 0xd800 && scalar <= 0xdfff))
    "invalid Unicode scalar"
checkConstant _ _ (BoolConstant _) = Ok ()
checkConstant _ _ UnitConstant = Ok ()
checkConstant tables index (ConstructorConstant reference) = do
  target <- referenceAt tables (-1) index reference
  match target
    ConstructorReference _ _ _ _ => Ok ()
    _ =>
      Err
        (ValidationFault
          (-1)
          index
          "constructor constant names a non-constructor")
checkConstant tables index (SwitchConstant arms fallback) = do
  require (-1) index (unsigned fallback) "invalid switch default"
  let seen = Ref empty
  walk
    (_ (SwitchArm key target) => do
      require
        (-1)
        index
        (within (length tables.constants) key)
        "switch key out of bounds"
      require (-1) index (unsigned target) "invalid switch target"
      match tables.constants[key]
        ConstructorConstant reference => do
          identity <- constructorIdentity tables index reference
          require
            (-1)
            index
            (not (M.has identity !seen))
            "duplicate switch constructor"
          let _ = seen := M.insert identity () !seen
          Ok ()
        _ =>
          Err
            (ValidationFault
              (-1)
              index
              "header switch key is not a constructor"))
    arms

constructorIdentity : Tables ->
  Int ->
  Int ->
  Result ValidationFault (String, String, Int)
constructorIdentity tables index reference = do
  constructor <- referenceAt tables (-1) index reference
  match constructor
    ConstructorReference typeRef _ ordinal _ => do
      owner <- referenceAt tables (-1) index typeRef
      match owner
        TypeReference moduleName name | TypeDefinition moduleName name _ =>
          Ok (moduleName, name, ordinal)
        _ => Err (ValidationFault (-1) index "constructor owner is not a type")
    _ => Err (ValidationFault (-1) index "switch key names a non-constructor")

checkSite : Int -> SourceSite -> Result ValidationFault Unit
checkSite _ NoSourceSite = Ok ()
checkSite index (SourceSite file line column endLine endColumn) =
  require
    (-1)
    index
    (identityValid file
      && line > 0
      && unsigned line
      && unsigned column
      && unsigned endLine
      && unsigned endColumn
      && (endLine > line || endLine == line && endColumn >= column))
    "invalid source site"

codeNodes : Int ->
  List Instruction ->
  Result ValidationFault (M.Map Int CodeNode)
codeNodes owner instructions = go 0 instructions empty
  where
    go _ [] nodes = Ok nodes
    go at ((instruction@(Instruction opcode operands)) :: rest) nodes =
      match ISA.opcodeAt opcode
        None => Err (ValidationFault owner at "unknown opcode")
        Some row =>
          let next = at + 1 + 4 * length operands
          let node = CodeNode at next instruction row (A.fromList operands)
          go next rest (M.insert at node nodes)

checkOperand : Tables ->
  FunctionCode ->
  Int ->
  Int ->
  OperandKind ->
  Int ->
  Result ValidationFault Unit
checkOperand tables entry owner at kind value =
  let bound size =
    require owner at (within size value) "operand index out of bounds"
  match kind
    Slot => bound entry.slotCount
    Capture => bound entry.captureCount
    Dictionary => do
      reference <- referenceAt tables owner at value
      match reference
        DictionaryTemplate _ _ _ _ _ => Ok ()
        DictionaryReference _ _ _ _ _ => Ok ()
        _ =>
          Err (ValidationFault owner at "dictionary operand is not a template")
    Constant => bound (length tables.constants)
    Function => do
      _ <- callArity tables owner at value
      Ok ()
    Global => do
      reference <- referenceAt tables owner at value
      match reference
        GlobalDefinition _ => Ok ()
        GlobalImport _ _ => Ok ()
        _ => Err (ValidationFault owner at "global operand names a non-global")
    Extern => do
      reference <- referenceAt tables owner at value
      match reference
        RuntimeExtern _ => Ok ()
        _ => Err (ValidationFault owner at "extern operand names a non-extern")
    Site => bound tables.siteCount
    Count => Ok ()
    Target => Ok ()
    Field => Ok ()
    ValueKind => Ok ()

checkCallNode : Tables -> Int -> CodeNode -> Result ValidationFault Unit
checkCallNode tables owner node = do
  arity <- callArity tables owner node.at node.operands[0]
  let supplied = node.operands[1]
  let countValid = match node.row.name
    "CALL_PARTIAL" => supplied < arity
    "CALL_OVER" => supplied > arity
    "CALL_OVER_AT" => supplied > arity
    _ => supplied == arity
  require owner node.at countValid "call mode disagrees with function arity"
  requireClosed tables owner node.at node.operands[0]

checkNode : Tables ->
  FunctionCode ->
  Int ->
  M.Map Int CodeNode ->
  Ref (M.Map Int Unit) ->
  CodeNode ->
  Result ValidationFault Unit
checkNode tables entry owner nodes checkedSwitches node = do
  let (Instruction _ operands) = node.instruction
  walk
    (_ (kind, value) => do
      checkOperand tables entry owner node.at kind value
      require
        owner
        node.at
        (kind /= ValueKind || ISA.representationAllowed node.row.name value)
        "representation is not supported by this opcode")
    (zip node.row.operands operands)
  match node.row.name
    "MAKE_DICT" => do
      reference <- referenceAt tables owner node.at node.operands[0]
      let witnessCount =
        supers prerequisites =>
          require
            owner
            node.at
            (node.operands[1] == supers + prerequisites)
            "dictionary witness count disagrees with template"
      match reference
        DictionaryTemplate _ _ _ supers prerequisites =>
          witnessCount supers prerequisites
        DictionaryReference _ _ supers prerequisites _ =>
          witnessCount supers prerequisites
        _ => Err (ValidationFault owner node.at "invalid dictionary template")
    "CLOSURE" => do
      reference <- referenceAt tables owner node.at node.operands[0]
      let captures = match reference
        BytecodeFunction target => tables.functions[target].captureCount
        _ => 0
      require
        owner
        node.at
        (node.operands[1] == captures)
        "closure capture count disagrees with target"
    "CALL_EXACT" => checkCallNode tables owner node
    "CALL_EXACT_AT" => checkCallNode tables owner node
    "CALL_PARTIAL" => checkCallNode tables owner node
    "CALL_OVER" => checkCallNode tables owner node
    "CALL_OVER_AT" => checkCallNode tables owner node
    "TAIL_EXACT" => checkCallNode tables owner node
    "TAIL_EXACT_AT" => checkCallNode tables owner node
    "GLOBAL_INIT" => do
      reference <- referenceAt tables owner node.at node.operands[0]
      match reference
        GlobalDefinition _ => Ok ()
        _ =>
          Err
            (ValidationFault
              owner
              node.at
              "cannot initialize an imported global")
    "SWITCH_HEADER" => match tables.constants[node.operands[0]]
      SwitchConstant _ _ =>
        if M.has node.operands[0] !checkedSwitches then
          Ok ()
        else do
          chargeSwitch tables owner node
          walk
            (_ target =>
              require
                owner
                node.at
                (M.has target nodes)
                "switch target is not an instruction start")
            tables.switches[node.operands[0]].targets
          let _ =
            checkedSwitches := M.insert node.operands[0] () !checkedSwitches
          Ok ()
      _ =>
        Err
          (ValidationFault owner node.at "switch operand is not a switch table")
    "CONSTRUCTOR" => match tables.constants[node.operands[0]]
      ConstructorConstant index => do
        reference <- referenceAt tables owner node.at index
        match reference
          ConstructorReference _ _ _ arity =>
            require
              owner
              node.at
              (node.operands[1] == arity)
              "constructor field count disagrees with metadata"
          _ =>
            Err (ValidationFault owner node.at "invalid constructor reference")
      _ =>
        Err
          (ValidationFault
            owner
            node.at
            "constructor operand is not a constructor constant")
    "VARIANT_CHECK" => constructorOperand tables owner node
    "TEST_TAG" => constructorOperand tables owner node
    "CONST" => literalOperand tables owner node
    "TEST_LITERAL" => literalOperand tables owner node
    _ => Ok ()

constructorOperand : Tables -> Int -> CodeNode -> Result ValidationFault Unit
constructorOperand tables owner node = match tables.constants[node.operands[0]]
  ConstructorConstant _ => Ok ()
  _ => Err (ValidationFault owner node.at "expected constructor constant")

literalOperand : Tables -> Int -> CodeNode -> Result ValidationFault Unit
literalOperand tables owner node = match tables.constants[node.operands[0]]
  ConstructorConstant _ =>
    Err (ValidationFault owner node.at "constructor is not a literal")
  SwitchConstant _ _ =>
    Err (ValidationFault owner node.at "switch table is not a literal")
  _ => Ok ()

successors : Tables -> CodeNode -> List Int
successors tables node = match node.row.flow
  Next => [node.next]
  Jump => [node.operands[0]]
  Branch => [node.operands[0], node.next]
  Return => []
  Tail => []
  Trap => []
  Dispatch => tables.switches[node.operands[0]].targets

checkStack : Tables -> Int -> M.Map Int CodeNode -> Result ValidationFault Unit
checkStack tables owner nodes = go [(0, 0)] empty empty
  where
    go [] _ _ = Ok ()
    go ((at, height) :: rest) seen dispatched = match M.get at seen
      Some previous => do
        require
          owner
          at
          (height == previous)
          "inconsistent stack height at control-flow join"
        go rest seen dispatched
      None => match M.get at nodes
        None =>
          Err
            (ValidationFault
              owner
              at
              "control flow falls outside the instruction stream")
        Some node => match ISA.stackEffect node.instruction
          Err _ =>
            Err (ValidationFault owner at "invalid instruction stack effect")
          Ok (consumes, produces, flow) => do
            require owner at (height >= consumes) "operand stack underflow"
            require
              owner
              at
              (flow /= Return && flow /= Tail || height == consumes)
              "return or tail transfer leaves extra operands"
            let nextHeight = height - consumes + produces
            let visited = M.insert at height seen
            if flow == Dispatch then match M.get node.operands[0] dispatched
              Some previous => do
                require
                  owner
                  at
                  (previous == nextHeight)
                  "inconsistent stack height at shared switch"
                go rest visited dispatched
              None => do
                chargeSwitch tables owner node
                let pending =
                  map (target => (target, nextHeight)) (successors tables node)
                go
                  (pending ++ rest)
                  visited
                  (M.insert node.operands[0] nextHeight dispatched)
            else
              let pending =
                map (target => (target, nextHeight)) (successors tables node)
              go (pending ++ rest) visited dispatched

decodeFaultPosition : ISA.DecodeFault -> Int
decodeFaultPosition (ISA.UnknownOpcode at _) = at
decodeFaultPosition (ISA.OperandCount at _ _) = at
decodeFaultPosition (ISA.OperandRange at _ _) = at
decodeFaultPosition (ISA.TruncatedOperand at) = at
decodeFaultPosition (ISA.InvalidTarget at _) = at

checkFunctionNames : List FunctionCode -> Result ValidationFault Unit
checkFunctionNames entries = go 0 entries empty
  where
    go _ [] _ = Ok ()
    go index (entry :: rest) seen = do
      require
        index
        0
        (not (M.has (entry : FunctionCode).name seen))
        "duplicate function identity"
      go (index + 1) rest (M.insert (entry : FunctionCode).name () seen)

checkNeeds : Int ->
  List String ->
  M.Map String Unit ->
  Result ValidationFault Unit
checkNeeds _ [] _ = Ok ()
checkNeeds index (name :: rest) seen = do
  require (-1) index (identityValid name) "invalid required module"
  require (-1) index (not (M.has name seen)) "duplicate required module"
  checkNeeds (index + 1) rest (M.insert name () seen)

checkPackage : Option String -> List String -> Result ValidationFault Unit
checkPackage None needs =
  require (-1) 0 (isEmpty needs) "required modules without a package"
checkPackage (Some digest) needs = do
  require (-1) 0 (identityValid digest) "invalid package digest"
  checkNeeds 0 needs empty

checkFunction : Tables -> Int -> FunctionCode -> Result ValidationFault Unit
checkFunction tables owner entry = do
  require owner 0 (identityValid entry.name) "invalid function identity"
  require
    owner
    0
    (unsigned entry.argumentCount
      && unsigned entry.slotCount
      && unsigned entry.captureCount)
    "invalid frame count"
  require
    owner
    0
    (entry.argumentCount <= entry.slotCount)
    "argument prefix exceeds frame slots"
  instructions <- match ISA.decodeInstructions entry.code
    Ok instructions => Ok instructions
    Err fault =>
      Err (ValidationFault owner (decodeFaultPosition fault) (display fault))
  nodes <- codeNodes owner instructions
  let checkedSwitches = Ref empty
  walk
    (_ => checkNode tables entry owner nodes checkedSwitches)
    (M.values nodes)
  checkStack tables owner nodes

export
validateObject : BytecodeObject -> Result ValidationFault Unit
validateObject object = do
  require
    (-1)
    0
    (object.isaVersion == ISA.isaVersion)
    "unsupported bytecode ISA"
  require
    (-1)
    0
    (object.nativeAbiVersion == abiVersion)
    "incompatible native ABI"
  require (-1) 0 (identityValid object.moduleName) "invalid module identity"
  checkPackage object.package object.needs
  let switches = A.fromList (map switchEdges object.constants)
  let inputSize =
    1
      + length object.constants
      + length object.functions
      + sum
        (map (entry => B.length (entry : FunctionCode).code) object.functions)
      + sum
        (map
          (constant => match constant
            SwitchConstant arms _ => length arms
            _ => 0)
          object.constants)
  let tables =
    Tables
      (A.fromList object.constants)
      (A.fromList object.references)
      (A.fromList object.functions)
      (length object.sites)
      switches
      (Ref (8 * inputSize))
  walk (checkReference object.moduleName tables) object.references
  checkDefinitions tables object.references
  walk (checkConstant tables) object.constants
  walk checkSite object.sites
  checkFunctionNames object.functions
  walk (checkFunction tables) object.functions
  match object.initializer
    None => Ok ()
    Some index => do
      require
        (-1)
        0
        (within (length tables.functions) index)
        "initializer index out of bounds"
      let entry = tables.functions[index]
      require
        index
        0
        (entry.argumentCount == 0 && entry.captureCount == 0)
        "initializer must be closed and nullary"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Constant" true) (mem "NumberKind" true) (mem "Reference" true) (mem "SourceSite" true) (mem "SwitchArm" true))))
(DUse false (UseAlias ("backend" "bc_isa") "ISA"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "Flow" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "reservedTypeBase" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseAlias ("bytes") "B"))
(DData Public "ValidationFault" () ((variant "ValidationFault" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ValidationFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ValidationFault" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ValidationFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValidationFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DImpl true "Display" ((TyCon "ValidationFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValidationFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2")))))))))
(DData Private "Tables" () ((variant "Tables" (ConNamed (field "constants" (TyApp (TyCon "Array") (TyCon "Constant"))) (field "references" (TyApp (TyCon "Array") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "Array") (TyCon "FunctionCode"))) (field "siteCount" (TyCon "Int")) (field "switches" (TyApp (TyCon "Array") (TyCon "SwitchEdges"))) (field "switchBudget" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Private "SwitchEdges" () ((variant "SwitchEdges" (ConNamed (field "targets" (TyApp (TyCon "List") (TyCon "Int"))) (field "count" (TyCon "Int"))))) ())
(DTypeSig false "switchEdges" (TyFun (TyCon "Constant") (TyCon "SwitchEdges")))
(DFunDef false "switchEdges" ((PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (EBlock (DoLet false false (PVar "unique") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PCon "SwitchArm" PWild (PVar "target"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (ELit LUnit)) (EVar "seen")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "fallback")) (ELit LUnit)) (EVar "empty"))) (EVar "arms"))) (DoLet false false (PVar "targets") (EApp (EVar "M.keys") (EVar "unique"))) (DoExpr (EApp (EApp (EVar "SwitchEdges") (EVar "targets")) (EApp (EVar "length") (EVar "targets"))))))
(DFunDef false "switchEdges" (PWild) (EApp (EApp (EVar "SwitchEdges") (EListLit)) (ELit (LInt 0))))
(DTypeSig false "chargeSwitch" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "chargeSwitch" ((PVar "tables") (PVar "owner") (PVar "node")) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "tables") "switchBudget")) (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "count"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "tables") "switchBudget")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp ">=" (EVar "remaining") (ELit (LInt 0)))) (ELit (LString "switch validation work limit exceeded"))))))
(DData Private "CodeNode" () ((variant "CodeNode" (ConNamed (field "at" (TyCon "Int")) (field "next" (TyCon "Int")) (field "instruction" (TyCon "Instruction")) (field "row" (TyCon "ISA.OpcodeRow")) (field "operands" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "require" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "require" ((PVar "owner") (PVar "at") (PVar "condition") (PVar "reason")) (EIf (EVar "condition") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (EVar "reason")))))
(DTypeSig false "unsigned" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unsigned" ((PVar "value")) (EBinOp "&&" (EBinOp ">=" (EVar "value") (ELit (LInt 0))) (EBinOp "<=" (EVar "value") (ELit (LInt 4294967295)))))
(DTypeSig false "identityValid" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "identityValid" ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\0"))) (EVar "name")))))
(DTypeSig false "within" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "within" ((PVar "size") (PVar "index")) (EBinOp "&&" (EBinOp ">=" (EVar "index") (ELit (LInt 0))) (EBinOp "<" (EVar "index") (EVar "size"))))
(DTypeSig false "walk" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "walk" ((PVar "check") (PVar "values")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "value") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "check") (EVar "index")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "values"))))
(DTypeSig false "referenceAt" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Reference")))))))
(DFunDef false "referenceAt" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EApp (EVar "length") (EFieldAccess (EVar "tables") "references"))) (EVar "index"))) (ELit (LString "reference index out of bounds")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "references")) (EVar "index"))))))
(DTypeSig false "callArity" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Int")))))))
(DFunDef false "callArity" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EApp (EVar "length") (EFieldAccess (EVar "tables") "functions"))) (EVar "target"))) (ELit (LString "function index out of bounds")))) (ELam (PWild) (EApp (EVar "Ok") (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "argumentCount"))))) (arm (PCon "NativeFunction" PWild PWild (PVar "arity")) () (EApp (EVar "Ok") (EVar "arity"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "reference is not callable")))))))))
(DTypeSig false "dictionaryRef" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "dictionaryRef" ((PVar "tables") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "DictionaryReference" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "DictionaryDefinition" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "reference is not a dictionary")))))))))
(DTypeSig false "requireClosed" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "requireClosed" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "captureCount") (ELit (LInt 0)))) (ELit (LString "capturing function needs a closure")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkReference" (TyFun (TyCon "String") (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Reference") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "checkReference" ((PVar "moduleOwner") (PVar "tables") (PVar "index") (PVar "reference")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "identityValid") (EVar "name"))) (ELit (LString "invalid symbolic identity"))))) (DoExpr (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EVar "within") (EApp (EVar "length") (EFieldAccess (EVar "tables") "functions"))) (EVar "target"))) (ELit (LString "function index out of bounds")))) (arm (PCon "NativeFunction" (PVar "moduleName") (PVar "name") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "unsigned") (EVar "arity"))) (ELit (LString "invalid native arity")))))))) (arm (PCon "RuntimeExtern" (PVar "name")) () (EApp (EVar "named") (EVar "name"))) (arm (PCon "TypeReference" (PVar "moduleName") (PVar "name")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EVar "named") (EVar "name"))))) (arm (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "==" (EVar "moduleName") (EVar "moduleOwner"))) (ELit (LString "type definition has a foreign owner")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EBinOp ">" (EVar "identity") (ELit (LInt 0))) (EBinOp "<" (EVar "identity") (EVar "reservedTypeBase")))) (ELit (LString "invalid planned type identity")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "||" (EBinOp "/=" (EVar "moduleName") (ELit (LString "core"))) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Option"))) (EBinOp "==" (EVar "name") (ELit (LString "Result")))) (EBinOp "==" (EVar "name") (ELit (LString "Ordering")))) (EBinOp "==" (EVar "name") (ELit (LString "Bool")))) (EBinOp "==" (EVar "name") (ELit (LString "List"))))))) (ELit (LString "runtime type cannot be redefined")))))))))))) (arm (PCon "ConstructorReference" (PVar "typeRef") (PVar "name") (PVar "ordinal") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EApp (EVar "unsigned") (EVar "ordinal")) (EApp (EVar "unsigned") (EVar "arity")))) (ELit (LString "invalid constructor metadata")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "typeRef"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (POr (PCon "TypeReference" PWild PWild) (PCon "TypeDefinition" PWild PWild PWild)) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "constructor owner is not a type"))))))))))))) (arm (PCon "DictionaryReference" (PVar "iface") (PVar "instance") (PVar "supers") (PVar "prerequisites") (PVar "slots")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EVar "supers")) (EApp (EVar "unsigned") (EVar "prerequisites"))) (EApp (EVar "unsigned") (EVar "slots"))) (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "supers") (EVar "prerequisites")) (EVar "slots")) (ELit (LInt 4294967295))))) (ELit (LString "invalid dictionary witness counts")))))))) (arm (PCon "DictionaryDefinition" (PVar "iface") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "target"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "target")))))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EVar "dictionaryRef") (EVar "tables")))) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EVar "dictionaryRef") (EVar "tables")))) (EVar "prerequisites"))))))))))) (arm (PCon "DictionaryTemplate" (PVar "iface") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EVar "supers")) (EApp (EVar "unsigned") (EVar "prerequisites"))) (EBinOp "<=" (EBinOp "+" (EVar "supers") (EVar "prerequisites")) (ELit (LInt 4294967295))))) (ELit (LString "invalid dictionary witness counts")))) (ELam (PWild) (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "target"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "target")))))) (EVar "methods"))))))))) (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EVar "named") (EVar "name"))) (arm (PCon "GlobalImport" (PVar "moduleName") (PVar "name")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EVar "named") (EVar "name")))))))))
(DTypeSig false "checkDefinitions" (TyFun (TyCon "Tables") (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkDefinitions" ((PVar "tables") (PVar "references")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "Ref") (EVar "empty"))) (DoLet false false (PVar "names") (EApp (EVar "Ref") (EVar "empty"))) (DoLet false false (PVar "constructorNames") (EApp (EVar "Ref") (EVar "empty"))) (DoLet false false (PVar "constructorOrdinals") (EApp (EVar "Ref") (EVar "empty"))) (DoExpr (EApp (EApp (EVar "walk") (ELam ((PVar "index") (PVar "reference")) (EMatch (EVar "reference") (arm (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity")) () (ELet false (PVar "key") (ETuple (EVar "moduleName") (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EApp (EVar "M.get") (EVar "identity")) (EUnOp "!" (EVar "ids"))))) (ELit (LString "planned type identity names distinct types")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "identity")))) (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EVar "names"))))) (ELit (LString "type has conflicting planned identities")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "ids")) (EApp (EApp (EApp (EVar "M.insert") (EVar "identity")) (EVar "key")) (EUnOp "!" (EVar "ids")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "names")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "identity")) (EUnOp "!" (EVar "names")))) (EApp (EVar "Ok") (ELit LUnit)))))))))) (arm (PCon "ConstructorReference" PWild (PVar "name") (PVar "ordinal") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "tables")) (EVar "index")) (EVar "index"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "moduleName") (PVar "owner") PWild) () (ELet false (PVar "nameKey") (ETuple (EVar "moduleName") (EVar "owner") (EVar "name")) (ELet false (PVar "ordinalKey") (ETuple (EVar "moduleName") (EVar "owner") (EVar "ordinal")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "ordinal") (EVar "arity"))))) (EApp (EApp (EVar "M.get") (EVar "nameKey")) (EUnOp "!" (EVar "constructorNames"))))) (ELit (LString "constructor name has conflicting metadata")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "name") (EVar "arity"))))) (EApp (EApp (EVar "M.get") (EVar "ordinalKey")) (EUnOp "!" (EVar "constructorOrdinals"))))) (ELit (LString "constructor ordinal has conflicting metadata")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "constructorNames")) (EApp (EApp (EApp (EVar "M.insert") (EVar "nameKey")) (ETuple (EVar "ordinal") (EVar "arity"))) (EUnOp "!" (EVar "constructorNames")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "constructorOrdinals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "ordinalKey")) (ETuple (EVar "name") (EVar "arity"))) (EUnOp "!" (EVar "constructorOrdinals")))) (EApp (EVar "Ok") (ELit LUnit))))))))))))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (EVar "references")))))
(DTypeSig false "numberFits" (TyFun (TyCon "NumberKind") (TyFun (TyCon "U64") (TyCon "Bool"))))
(DFunDef false "numberFits" ((PCon "IntBits") (PVar "bits")) (EBinOp "||" (EBinOp "<=" (EVar "bits") (ELit (LInt 4611686018427387903))) (EBinOp ">=" (EVar "bits") (ELit (LU64 3221225472 0)))))
(DFunDef false "numberFits" ((PCon "FloatBits") PWild) (EVar "True"))
(DFunDef false "numberFits" ((PCon "U8Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 255))))
(DFunDef false "numberFits" ((PCon "U16Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 65535))))
(DFunDef false "numberFits" ((PCon "U32Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 4294967295))))
(DFunDef false "numberFits" ((PCon "U64Bits") PWild) (EVar "True"))
(DFunDef false "numberFits" ((PCon "I32Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 4294967295))))
(DFunDef false "numberFits" ((PCon "I64Bits") PWild) (EVar "True"))
(DTypeSig false "checkConstant" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Constant") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkConstant" (PWild (PVar "index") (PCon "NumberConstant" (PVar "kind") (PVar "bits"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EVar "numberFits") (EVar "kind")) (EVar "bits"))) (ELit (LString "numeric constant exceeds its representation"))))
(DFunDef false "checkConstant" (PWild PWild (PCon "TextConstant" PWild)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" (PWild (PVar "index") (PCon "CharConstant" (PVar "scalar"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 0))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 1114111)))) (EApp (EVar "not") (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 55296))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 57343))))))) (ELit (LString "invalid Unicode scalar"))))
(DFunDef false "checkConstant" (PWild PWild (PCon "BoolConstant" PWild)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" (PWild PWild (PCon "UnitConstant")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" ((PVar "tables") (PVar "index") (PCon "ConstructorConstant" (PVar "reference"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "reference"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "ConstructorReference" PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "constructor constant names a non-constructor")))))))))
(DFunDef false "checkConstant" ((PVar "tables") (PVar "index") (PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "unsigned") (EVar "fallback"))) (ELit (LString "invalid switch default")))) (ELam (PWild) (ELet false (PVar "seen") (EApp (EVar "Ref") (EVar "empty")) (EApp (EApp (EVar "walk") (ELam (PWild (PCon "SwitchArm" (PVar "key") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EApp (EVar "within") (EApp (EVar "length") (EFieldAccess (EVar "tables") "constants"))) (EVar "key"))) (ELit (LString "switch key out of bounds")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "unsigned") (EVar "target"))) (ELit (LString "invalid switch target")))) (ELam (PWild) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EVar "key")) (arm (PCon "ConstructorConstant" (PVar "reference")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "tables")) (EVar "index")) (EVar "reference"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "identity")) (EUnOp "!" (EVar "seen"))))) (ELit (LString "duplicate switch constructor")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EApp (EApp (EVar "M.insert") (EVar "identity")) (ELit LUnit)) (EUnOp "!" (EVar "seen")))) (EApp (EVar "Ok") (ELit LUnit)))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "header switch key is not a constructor")))))))))))) (EVar "arms"))))))
(DTypeSig false "constructorIdentity" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))))
(DFunDef false "constructorIdentity" ((PVar "tables") (PVar "index") (PVar "reference")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "reference"))) (ELam ((PVar "constructor")) (EMatch (EVar "constructor") (arm (PCon "ConstructorReference" (PVar "typeRef") PWild (PVar "ordinal") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EVar "typeRef"))) (ELam ((PVar "owner")) (EMatch (EVar "owner") (arm (POr (PCon "TypeReference" (PVar "moduleName") (PVar "name")) (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") PWild)) () (EApp (EVar "Ok") (ETuple (EVar "moduleName") (EVar "name") (EVar "ordinal")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "constructor owner is not a type"))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (ELit (LString "switch key names a non-constructor")))))))))
(DTypeSig false "checkSite" (TyFun (TyCon "Int") (TyFun (TyCon "SourceSite") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkSite" (PWild (PCon "NoSourceSite")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkSite" ((PVar "index") (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "identityValid") (EVar "file")) (EBinOp ">" (EVar "line") (ELit (LInt 0)))) (EApp (EVar "unsigned") (EVar "line"))) (EApp (EVar "unsigned") (EVar "column"))) (EApp (EVar "unsigned") (EVar "endLine"))) (EApp (EVar "unsigned") (EVar "endColumn"))) (EBinOp "||" (EBinOp ">" (EVar "endLine") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp ">=" (EVar "endColumn") (EVar "column")))))) (ELit (LString "invalid source site"))))
(DTypeSig false "codeNodes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode"))))))
(DFunDef false "codeNodes" ((PVar "owner") (PVar "instructions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "nodes")) (EApp (EVar "Ok") (EVar "nodes"))) (clause ((PVar "at") (PCons (PAs "instruction" (PCon "Instruction" (PVar "opcode") (PVar "operands"))) (PVar "rest")) (PVar "nodes")) (EMatch (EApp (EVar "ISA.opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "unknown opcode"))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "length") (EVar "operands"))))) (DoLet false false (PVar "node") (EApp (EApp (EApp (EApp (EApp (EVar "CodeNode") (EVar "at")) (EVar "next")) (EVar "instruction")) (EVar "row")) (EApp (EVar "A.fromList") (EVar "operands")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (EVar "node")) (EVar "nodes")))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "instructions")) (EVar "empty"))))
(DTypeSig false "checkOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "FunctionCode") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))))
(DFunDef false "checkOperand" ((PVar "tables") (PVar "entry") (PVar "owner") (PVar "at") (PVar "kind") (PVar "value")) (EBlock (DoLet false true (PVar "bound") (ELam ((PVar "size")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EVar "size")) (EVar "value"))) (ELit (LString "operand index out of bounds"))))) (DoExpr (EMatch (EVar "kind") (arm (PCon "Slot") () (EApp (EVar "bound") (EFieldAccess (EVar "entry") "slotCount"))) (arm (PCon "Capture") () (EApp (EVar "bound") (EFieldAccess (EVar "entry") "captureCount"))) (arm (PCon "Dictionary") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "DictionaryTemplate" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "DictionaryReference" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "dictionary operand is not a template"))))))))) (arm (PCon "Constant") () (EApp (EVar "bound") (EApp (EVar "length") (EFieldAccess (EVar "tables") "constants")))) (arm (PCon "Function") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit))))) (arm (PCon "Global") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "GlobalDefinition" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "GlobalImport" PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "global operand names a non-global"))))))))) (arm (PCon "Extern") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "RuntimeExtern" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "extern operand names a non-extern"))))))))) (arm (PCon "Site") () (EApp (EVar "bound") (EFieldAccess (EVar "tables") "siteCount"))) (arm (PCon "Count") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Target") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Field") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "ValueKind") () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkCallNode" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkCallNode" ((PVar "tables") (PVar "owner") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "arity")) (ELet false (PVar "supplied") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (ELet false (PVar "countValid") (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "name") (arm (PLit (LString "CALL_PARTIAL")) () (EBinOp "<" (EVar "supplied") (EVar "arity"))) (arm (PLit (LString "CALL_OVER")) () (EBinOp ">" (EVar "supplied") (EVar "arity"))) (arm (PLit (LString "CALL_OVER_AT")) () (EBinOp ">" (EVar "supplied") (EVar "arity"))) (arm PWild () (EBinOp "==" (EVar "supplied") (EVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EVar "countValid")) (ELit (LString "call mode disagrees with function arity")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))))))))))
(DTypeSig false "checkNode" (TyFun (TyCon "Tables") (TyFun (TyCon "FunctionCode") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))))
(DFunDef false "checkNode" ((PVar "tables") (PVar "entry") (PVar "owner") (PVar "nodes") (PVar "checkedSwitches") (PVar "node")) (ELet false (PCon "Instruction" PWild (PVar "operands")) (EFieldAccess (EVar "node") "instruction") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PTuple (PVar "kind") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOperand") (EVar "tables")) (EVar "entry")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EVar "kind")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "||" (EBinOp "/=" (EVar "kind") (EVar "ValueKind")) (EApp (EApp (EVar "ISA.representationAllowed") (EFieldAccess (EFieldAccess (EVar "node") "row") "name")) (EVar "value")))) (ELit (LString "representation is not supported by this opcode"))))))) (EApp (EApp (EVar "zip") (EFieldAccess (EFieldAccess (EVar "node") "row") "operands")) (EVar "operands")))) (ELam (PWild) (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "name") (arm (PLit (LString "MAKE_DICT")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (ELet false (PVar "witnessCount") (ELam ((PVar "supers") (PVar "prerequisites")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EBinOp "+" (EVar "supers") (EVar "prerequisites")))) (ELit (LString "dictionary witness count disagrees with template")))) (EMatch (EVar "reference") (arm (PCon "DictionaryTemplate" PWild PWild PWild (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "witnessCount") (EVar "supers")) (EVar "prerequisites"))) (arm (PCon "DictionaryReference" PWild PWild (PVar "supers") (PVar "prerequisites") PWild) () (EApp (EApp (EVar "witnessCount") (EVar "supers")) (EVar "prerequisites"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "invalid dictionary template")))))))))) (arm (PLit (LString "CLOSURE")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (ELet false (PVar "captures") (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "captureCount")) (arm PWild () (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EVar "captures"))) (ELit (LString "closure capture count disagrees with target"))))))) (arm (PLit (LString "CALL_EXACT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_EXACT_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_PARTIAL")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_OVER")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_OVER_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TAIL_EXACT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TAIL_EXACT_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "GLOBAL_INIT")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "GlobalDefinition" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "cannot initialize an imported global"))))))))) (arm (PLit (LString "SWITCH_HEADER")) () (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "SwitchConstant" PWild PWild) () (EIf (EApp (EApp (EVar "M.has") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EUnOp "!" (EVar "checkedSwitches"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "chargeSwitch") (EVar "tables")) (EVar "owner")) (EVar "node"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "nodes"))) (ELit (LString "switch target is not an instruction start"))))) (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "targets"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "checkedSwitches")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (ELit LUnit)) (EUnOp "!" (EVar "checkedSwitches")))) (EApp (EVar "Ok") (ELit LUnit))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "switch operand is not a switch table"))))))) (arm (PLit (LString "CONSTRUCTOR")) () (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" (PVar "index")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EVar "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "ConstructorReference" PWild PWild PWild (PVar "arity")) () (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EVar "arity"))) (ELit (LString "constructor field count disagrees with metadata")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "invalid constructor reference"))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "constructor operand is not a constructor constant"))))))) (arm (PLit (LString "VARIANT_CHECK")) () (EApp (EApp (EApp (EVar "constructorOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TEST_TAG")) () (EApp (EApp (EApp (EVar "constructorOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CONST")) () (EApp (EApp (EApp (EVar "literalOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TEST_LITERAL")) () (EApp (EApp (EApp (EVar "literalOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))))))
(DTypeSig false "constructorOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "constructorOperand" ((PVar "tables") (PVar "owner") (PVar "node")) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "expected constructor constant")))))))
(DTypeSig false "literalOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "literalOperand" ((PVar "tables") (PVar "owner") (PVar "node")) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "constructor is not a literal"))))) (arm (PCon "SwitchConstant" PWild PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "switch table is not a literal"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "successors" (TyFun (TyCon "Tables") (TyFun (TyCon "CodeNode") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "successors" ((PVar "tables") (PVar "node")) (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "flow") (arm (PCon "Next") () (EListLit (EFieldAccess (EVar "node") "next"))) (arm (PCon "Jump") () (EListLit (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (arm (PCon "Branch") () (EListLit (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))) (EFieldAccess (EVar "node") "next"))) (arm (PCon "Return") () (EListLit)) (arm (PCon "Tail") () (EListLit)) (arm (PCon "Trap") () (EListLit)) (arm (PCon "Dispatch") () (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "targets"))))
(DTypeSig false "checkStack" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkStack" ((PVar "tables") (PVar "owner") (PVar "nodes")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "at") (PVar "height")) (PVar "rest")) (PVar "seen") (PVar "dispatched")) (EMatch (EApp (EApp (EVar "M.get") (EVar "at")) (EVar "seen")) (arm (PCon "Some" (PVar "previous")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EVar "height") (EVar "previous"))) (ELit (LString "inconsistent stack height at control-flow join")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "dispatched"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "at")) (EVar "nodes")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "control flow falls outside the instruction stream"))))) (arm (PCon "Some" (PVar "node")) () (EMatch (EApp (EVar "ISA.stackEffect") (EFieldAccess (EVar "node") "instruction")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "invalid instruction stack effect"))))) (arm (PCon "Ok" (PTuple (PVar "consumes") (PVar "produces") (PVar "flow"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp ">=" (EVar "height") (EVar "consumes"))) (ELit (LString "operand stack underflow")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "flow") (EVar "Return")) (EBinOp "/=" (EVar "flow") (EVar "Tail"))) (EBinOp "==" (EVar "height") (EVar "consumes")))) (ELit (LString "return or tail transfer leaves extra operands")))) (ELam (PWild) (ELet false (PVar "nextHeight") (EBinOp "+" (EBinOp "-" (EVar "height") (EVar "consumes")) (EVar "produces")) (ELet false (PVar "visited") (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (EVar "height")) (EVar "seen")) (EIf (EBinOp "==" (EVar "flow") (EVar "Dispatch")) (EMatch (EApp (EApp (EVar "M.get") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EVar "dispatched")) (arm (PCon "Some" (PVar "previous")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EVar "previous") (EVar "nextHeight"))) (ELit (LString "inconsistent stack height at shared switch")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "visited")) (EVar "dispatched"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "chargeSwitch") (EVar "tables")) (EVar "owner")) (EVar "node"))) (ELam (PWild) (ELet false (PVar "pending") (EApp (EApp (EVar "map") (ELam ((PVar "target")) (ETuple (EVar "target") (EVar "nextHeight")))) (EApp (EApp (EVar "successors") (EVar "tables")) (EVar "node"))) (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "pending") (EVar "rest"))) (EVar "visited")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EVar "nextHeight")) (EVar "dispatched")))))))) (EBlock (DoLet false false (PVar "pending") (EApp (EApp (EVar "map") (ELam ((PVar "target")) (ETuple (EVar "target") (EVar "nextHeight")))) (EApp (EApp (EVar "successors") (EVar "tables")) (EVar "node")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "pending") (EVar "rest"))) (EVar "visited")) (EVar "dispatched")))))))))))))))))))) (EApp (EApp (EApp (EVar "go") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (EVar "empty")) (EVar "empty"))))
(DTypeSig false "decodeFaultPosition" (TyFun (TyCon "ISA.DecodeFault") (TyCon "Int")))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.UnknownOpcode" (PVar "at") PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.OperandCount" (PVar "at") PWild PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.OperandRange" (PVar "at") PWild PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.TruncatedOperand" (PVar "at"))) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.InvalidTarget" (PVar "at") PWild)) (EVar "at"))
(DTypeSig false "checkFunctionNames" (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))
(DFunDef false "checkFunctionNames" ((PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList) PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "index")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (EVar "seen")))) (ELit (LString "duplicate function identity")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (ELit LUnit)) (EVar "seen")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "entries")) (EVar "empty"))))
(DTypeSig false "checkNeeds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkNeeds" (PWild (PList) PWild) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkNeeds" ((PVar "index") (PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "identityValid") (EVar "name"))) (ELit (LString "invalid required module")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EVar "index")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")))) (ELit (LString "duplicate required module")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkNeeds") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))))
(DTypeSig false "checkPackage" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkPackage" ((PCon "None") (PVar "needs")) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EVar "isEmpty") (EVar "needs"))) (ELit (LString "required modules without a package"))))
(DFunDef false "checkPackage" ((PCon "Some" (PVar "digest")) (PVar "needs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EVar "identityValid") (EVar "digest"))) (ELit (LString "invalid package digest")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkNeeds") (ELit (LInt 0))) (EVar "needs")) (EVar "empty")))))
(DTypeSig false "checkFunction" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "FunctionCode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkFunction" ((PVar "tables") (PVar "owner") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EApp (EVar "identityValid") (EFieldAccess (EVar "entry") "name"))) (ELit (LString "invalid function identity")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "argumentCount")) (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "slotCount"))) (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "captureCount")))) (ELit (LString "invalid frame count")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "entry") "argumentCount") (EFieldAccess (EVar "entry") "slotCount"))) (ELit (LString "argument prefix exceeds frame slots")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "ISA.decodeInstructions") (EFieldAccess (EVar "entry") "code")) (arm (PCon "Ok" (PVar "instructions")) () (EApp (EVar "Ok") (EVar "instructions"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EApp (EVar "decodeFaultPosition") (EVar "fault"))) (EApp (EVar "display") (EVar "fault"))))))) (ELam ((PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "codeNodes") (EVar "owner")) (EVar "instructions"))) (ELam ((PVar "nodes")) (ELet false (PVar "checkedSwitches") (EApp (EVar "Ref") (EVar "empty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "checkNode") (EVar "tables")) (EVar "entry")) (EVar "owner")) (EVar "nodes")) (EVar "checkedSwitches")))) (EApp (EVar "M.values") (EVar "nodes")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkStack") (EVar "tables")) (EVar "owner")) (EVar "nodes"))))))))))))))))
(DTypeSig true "validateObject" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))
(DFunDef false "validateObject" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "object") "isaVersion") (EVar "ISA.isaVersion"))) (ELit (LString "unsupported bytecode ISA")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "object") "nativeAbiVersion") (EVar "abiVersion"))) (ELit (LString "incompatible native ABI")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EVar "identityValid") (EFieldAccess (EVar "object") "moduleName"))) (ELit (LString "invalid module identity")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkPackage") (EFieldAccess (EVar "object") "package")) (EFieldAccess (EVar "object") "needs"))) (ELam (PWild) (ELet false (PVar "switches") (EApp (EVar "A.fromList") (EApp (EApp (EVar "map") (EVar "switchEdges")) (EFieldAccess (EVar "object") "constants"))) (ELet false (PVar "inputSize") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "length") (EFieldAccess (EVar "object") "constants"))) (EApp (EVar "length") (EFieldAccess (EVar "object") "functions"))) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EVar "B.length") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "code")))) (EFieldAccess (EVar "object") "functions")))) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "constant")) (EMatch (EVar "constant") (arm (PCon "SwitchConstant" (PVar "arms") PWild) () (EApp (EVar "length") (EVar "arms"))) (arm PWild () (ELit (LInt 0)))))) (EFieldAccess (EVar "object") "constants")))) (ELet false (PVar "tables") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Tables") (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "constants"))) (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "references"))) (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "functions"))) (EApp (EVar "length") (EFieldAccess (EVar "object") "sites"))) (EVar "switches")) (EApp (EVar "Ref") (EBinOp "*" (ELit (LInt 8)) (EVar "inputSize")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EApp (EVar "checkReference") (EFieldAccess (EVar "object") "moduleName")) (EVar "tables"))) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkDefinitions") (EVar "tables")) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EVar "checkConstant") (EVar "tables"))) (EFieldAccess (EVar "object") "constants"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EVar "checkSite")) (EFieldAccess (EVar "object") "sites"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkFunctionNames") (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EVar "checkFunction") (EVar "tables"))) (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EMatch (EFieldAccess (EVar "object") "initializer") (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EApp (EVar "within") (EApp (EVar "length") (EFieldAccess (EVar "tables") "functions"))) (EVar "index"))) (ELit (LString "initializer index out of bounds")))) (ELam (PWild) (ELet false (PVar "entry") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "index")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "index")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "entry") "captureCount") (ELit (LInt 0))))) (ELit (LString "initializer must be closed and nullary"))))))))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Constant" true) (mem "NumberKind" true) (mem "Reference" true) (mem "SourceSite" true) (mem "SwitchArm" true))))
(DUse false (UseAlias ("backend" "bc_isa") "ISA"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "Flow" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false) (mem "reservedTypeBase" false))))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseAlias ("bytes") "B"))
(DData Public "ValidationFault" () ((variant "ValidationFault" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ValidationFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ValidationFault" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ValidationFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValidationFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DImpl true "Display" ((TyCon "ValidationFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ValidationFault" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValidationFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2")))))))))
(DData Private "Tables" () ((variant "Tables" (ConNamed (field "constants" (TyApp (TyCon "Array") (TyCon "Constant"))) (field "references" (TyApp (TyCon "Array") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "Array") (TyCon "FunctionCode"))) (field "siteCount" (TyCon "Int")) (field "switches" (TyApp (TyCon "Array") (TyCon "SwitchEdges"))) (field "switchBudget" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DData Private "SwitchEdges" () ((variant "SwitchEdges" (ConNamed (field "targets" (TyApp (TyCon "List") (TyCon "Int"))) (field "count" (TyCon "Int"))))) ())
(DTypeSig false "switchEdges" (TyFun (TyCon "Constant") (TyCon "SwitchEdges")))
(DFunDef false "switchEdges" ((PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (EBlock (DoLet false false (PVar "unique") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PCon "SwitchArm" PWild (PVar "target"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (ELit LUnit)) (EVar "seen")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "fallback")) (ELit LUnit)) (EMethodRef "empty"))) (EVar "arms"))) (DoLet false false (PVar "targets") (EApp (EVar "M.keys") (EVar "unique"))) (DoExpr (EApp (EApp (EVar "SwitchEdges") (EVar "targets")) (EApp (EMethodRef "length") (EVar "targets"))))))
(DFunDef false "switchEdges" (PWild) (EApp (EApp (EVar "SwitchEdges") (EListLit)) (ELit (LInt 0))))
(DTypeSig false "chargeSwitch" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "chargeSwitch" ((PVar "tables") (PVar "owner") (PVar "node")) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EUnOp "!" (EFieldAccess (EVar "tables") "switchBudget")) (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "count"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "tables") "switchBudget")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp ">=" (EVar "remaining") (ELit (LInt 0)))) (ELit (LString "switch validation work limit exceeded"))))))
(DData Private "CodeNode" () ((variant "CodeNode" (ConNamed (field "at" (TyCon "Int")) (field "next" (TyCon "Int")) (field "instruction" (TyCon "Instruction")) (field "row" (TyCon "ISA.OpcodeRow")) (field "operands" (TyApp (TyCon "Array") (TyCon "Int")))))) ())
(DTypeSig false "require" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "require" ((PVar "owner") (PVar "at") (PVar "condition") (PVar "reason")) (EIf (EVar "condition") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (EVar "reason")))))
(DTypeSig false "unsigned" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "unsigned" ((PVar "value")) (EBinOp "&&" (EBinOp ">=" (EVar "value") (ELit (LInt 0))) (EBinOp "<=" (EVar "value") (ELit (LInt 4294967295)))))
(DTypeSig false "identityValid" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "identityValid" ((PVar "name")) (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\0"))) (EVar "name")))))
(DTypeSig false "within" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "within" ((PVar "size") (PVar "index")) (EBinOp "&&" (EBinOp ">=" (EMethodRef "index") (ELit (LInt 0))) (EBinOp "<" (EMethodRef "index") (EVar "size"))))
(DTypeSig false "walk" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "walk" ((PVar "check") (PVar "values")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "value") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "check") (EMethodRef "index")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "values"))))
(DTypeSig false "referenceAt" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Reference")))))))
(DFunDef false "referenceAt" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "references"))) (EMethodRef "index"))) (ELit (LString "reference index out of bounds")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "references")) (EMethodRef "index"))))))
(DTypeSig false "callArity" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Int")))))))
(DFunDef false "callArity" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EMethodRef "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "functions"))) (EVar "target"))) (ELit (LString "function index out of bounds")))) (ELam (PWild) (EApp (EVar "Ok") (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "argumentCount"))))) (arm (PCon "NativeFunction" PWild PWild (PVar "arity")) () (EApp (EVar "Ok") (EVar "arity"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "reference is not callable")))))))))
(DTypeSig false "dictionaryRef" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "dictionaryRef" ((PVar "tables") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EMethodRef "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "DictionaryReference" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "DictionaryDefinition" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "reference is not a dictionary")))))))))
(DTypeSig false "requireClosed" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "requireClosed" ((PVar "tables") (PVar "owner") (PVar "at") (PVar "index")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EMethodRef "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "captureCount") (ELit (LInt 0)))) (ELit (LString "capturing function needs a closure")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkReference" (TyFun (TyCon "String") (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Reference") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))
(DFunDef false "checkReference" ((PVar "moduleOwner") (PVar "tables") (PVar "index") (PVar "reference")) (EBlock (DoLet false true (PVar "named") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "identityValid") (EVar "name"))) (ELit (LString "invalid symbolic identity"))))) (DoExpr (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EVar "within") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "functions"))) (EVar "target"))) (ELit (LString "function index out of bounds")))) (arm (PCon "NativeFunction" (PVar "moduleName") (PVar "name") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "unsigned") (EVar "arity"))) (ELit (LString "invalid native arity")))))))) (arm (PCon "RuntimeExtern" (PVar "name")) () (EApp (EVar "named") (EVar "name"))) (arm (PCon "TypeReference" (PVar "moduleName") (PVar "name")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EVar "named") (EVar "name"))))) (arm (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "==" (EVar "moduleName") (EVar "moduleOwner"))) (ELit (LString "type definition has a foreign owner")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EBinOp ">" (EVar "identity") (ELit (LInt 0))) (EBinOp "<" (EVar "identity") (EVar "reservedTypeBase")))) (ELit (LString "invalid planned type identity")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "||" (EBinOp "/=" (EVar "moduleName") (ELit (LString "core"))) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "Option"))) (EBinOp "==" (EVar "name") (ELit (LString "Result")))) (EBinOp "==" (EVar "name") (ELit (LString "Ordering")))) (EBinOp "==" (EVar "name") (ELit (LString "Bool")))) (EBinOp "==" (EVar "name") (ELit (LString "List"))))))) (ELit (LString "runtime type cannot be redefined")))))))))))) (arm (PCon "ConstructorReference" (PVar "typeRef") (PVar "name") (PVar "ordinal") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EApp (EVar "unsigned") (EVar "ordinal")) (EApp (EVar "unsigned") (EVar "arity")))) (ELit (LString "invalid constructor metadata")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "typeRef"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (POr (PCon "TypeReference" PWild PWild) (PCon "TypeDefinition" PWild PWild PWild)) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "constructor owner is not a type"))))))))))))) (arm (PCon "DictionaryReference" (PVar "iface") (PVar "instance") (PVar "supers") (PVar "prerequisites") (PVar "slots")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EVar "supers")) (EApp (EVar "unsigned") (EVar "prerequisites"))) (EApp (EVar "unsigned") (EVar "slots"))) (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "supers") (EVar "prerequisites")) (EVar "slots")) (ELit (LInt 4294967295))))) (ELit (LString "invalid dictionary witness counts")))))))) (arm (PCon "DictionaryDefinition" (PVar "iface") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "target"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "target")))))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EVar "dictionaryRef") (EVar "tables")))) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EVar "dictionaryRef") (EVar "tables")))) (EVar "prerequisites"))))))))))) (arm (PCon "DictionaryTemplate" (PVar "iface") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "iface"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EVar "supers")) (EApp (EVar "unsigned") (EVar "prerequisites"))) (EBinOp "<=" (EBinOp "+" (EVar "supers") (EVar "prerequisites")) (ELit (LInt 4294967295))))) (ELit (LString "invalid dictionary witness counts")))) (ELam (PWild) (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "target"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "target")))))) (EVar "methods"))))))))) (arm (PCon "GlobalDefinition" (PVar "name")) () (EApp (EVar "named") (EVar "name"))) (arm (PCon "GlobalImport" (PVar "moduleName") (PVar "name")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "named") (EVar "moduleName"))) (ELam (PWild) (EApp (EVar "named") (EVar "name")))))))))
(DTypeSig false "checkDefinitions" (TyFun (TyCon "Tables") (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkDefinitions" ((PVar "tables") (PVar "references")) (EBlock (DoLet false false (PVar "ids") (EApp (EVar "Ref") (EMethodRef "empty"))) (DoLet false false (PVar "names") (EApp (EVar "Ref") (EMethodRef "empty"))) (DoLet false false (PVar "constructorNames") (EApp (EVar "Ref") (EMethodRef "empty"))) (DoLet false false (PVar "constructorOrdinals") (EApp (EVar "Ref") (EMethodRef "empty"))) (DoExpr (EApp (EApp (EVar "walk") (ELam ((PVar "index") (PVar "reference")) (EMatch (EVar "reference") (arm (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity")) () (ELet false (PVar "key") (ETuple (EVar "moduleName") (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EApp (EApp (EVar "M.get") (EVar "identity")) (EUnOp "!" (EVar "ids"))))) (ELit (LString "planned type identity names distinct types")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "identity")))) (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EVar "names"))))) (ELit (LString "type has conflicting planned identities")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "ids")) (EApp (EApp (EApp (EVar "M.insert") (EVar "identity")) (EVar "key")) (EUnOp "!" (EVar "ids")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "names")) (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (EVar "identity")) (EUnOp "!" (EVar "names")))) (EApp (EVar "Ok") (ELit LUnit)))))))))) (arm (PCon "ConstructorReference" PWild (PVar "name") (PVar "ordinal") (PVar "arity")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "tables")) (EMethodRef "index")) (EMethodRef "index"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "moduleName") (PVar "owner") PWild) () (ELet false (PVar "nameKey") (ETuple (EVar "moduleName") (EVar "owner") (EVar "name")) (ELet false (PVar "ordinalKey") (ETuple (EVar "moduleName") (EVar "owner") (EVar "ordinal")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "ordinal") (EVar "arity"))))) (EApp (EApp (EVar "M.get") (EVar "nameKey")) (EUnOp "!" (EVar "constructorNames"))))) (ELit (LString "constructor name has conflicting metadata")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "name") (EVar "arity"))))) (EApp (EApp (EVar "M.get") (EVar "ordinalKey")) (EUnOp "!" (EVar "constructorOrdinals"))))) (ELit (LString "constructor ordinal has conflicting metadata")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "constructorNames")) (EApp (EApp (EApp (EVar "M.insert") (EVar "nameKey")) (ETuple (EVar "ordinal") (EVar "arity"))) (EUnOp "!" (EVar "constructorNames")))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "constructorOrdinals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "ordinalKey")) (ETuple (EVar "name") (EVar "arity"))) (EUnOp "!" (EVar "constructorOrdinals")))) (EApp (EVar "Ok") (ELit LUnit))))))))))))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))) (EVar "references")))))
(DTypeSig false "numberFits" (TyFun (TyCon "NumberKind") (TyFun (TyCon "U64") (TyCon "Bool"))))
(DFunDef false "numberFits" ((PCon "IntBits") (PVar "bits")) (EBinOp "||" (EBinOp "<=" (EVar "bits") (ELit (LInt 4611686018427387903))) (EBinOp ">=" (EVar "bits") (ELit (LU64 3221225472 0)))))
(DFunDef false "numberFits" ((PCon "FloatBits") PWild) (EVar "True"))
(DFunDef false "numberFits" ((PCon "U8Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 255))))
(DFunDef false "numberFits" ((PCon "U16Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 65535))))
(DFunDef false "numberFits" ((PCon "U32Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 4294967295))))
(DFunDef false "numberFits" ((PCon "U64Bits") PWild) (EVar "True"))
(DFunDef false "numberFits" ((PCon "I32Bits") (PVar "bits")) (EBinOp "<=" (EVar "bits") (ELit (LInt 4294967295))))
(DFunDef false "numberFits" ((PCon "I64Bits") PWild) (EVar "True"))
(DTypeSig false "checkConstant" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Constant") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkConstant" (PWild (PVar "index") (PCon "NumberConstant" (PVar "kind") (PVar "bits"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EVar "numberFits") (EVar "kind")) (EVar "bits"))) (ELit (LString "numeric constant exceeds its representation"))))
(DFunDef false "checkConstant" (PWild PWild (PCon "TextConstant" PWild)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" (PWild (PVar "index") (PCon "CharConstant" (PVar "scalar"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 0))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 1114111)))) (EApp (EVar "not") (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 55296))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 57343))))))) (ELit (LString "invalid Unicode scalar"))))
(DFunDef false "checkConstant" (PWild PWild (PCon "BoolConstant" PWild)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" (PWild PWild (PCon "UnitConstant")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkConstant" ((PVar "tables") (PVar "index") (PCon "ConstructorConstant" (PVar "reference"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "reference"))) (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "ConstructorReference" PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "constructor constant names a non-constructor")))))))))
(DFunDef false "checkConstant" ((PVar "tables") (PVar "index") (PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "unsigned") (EVar "fallback"))) (ELit (LString "invalid switch default")))) (ELam (PWild) (ELet false (PVar "seen") (EApp (EVar "Ref") (EMethodRef "empty")) (EApp (EApp (EVar "walk") (ELam (PWild (PCon "SwitchArm" (PVar "key") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EApp (EVar "within") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "constants"))) (EVar "key"))) (ELit (LString "switch key out of bounds")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "unsigned") (EVar "target"))) (ELit (LString "invalid switch target")))) (ELam (PWild) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EVar "key")) (arm (PCon "ConstructorConstant" (PVar "reference")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "constructorIdentity") (EVar "tables")) (EMethodRef "index")) (EVar "reference"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "identity")) (EUnOp "!" (EVar "seen"))))) (ELit (LString "duplicate switch constructor")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EApp (EApp (EVar "M.insert") (EVar "identity")) (ELit LUnit)) (EUnOp "!" (EVar "seen")))) (EApp (EVar "Ok") (ELit LUnit)))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "header switch key is not a constructor")))))))))))) (EVar "arms"))))))
(DTypeSig false "constructorIdentity" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))))
(DFunDef false "constructorIdentity" ((PVar "tables") (PVar "index") (PVar "reference")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "reference"))) (ELam ((PVar "constructor")) (EMatch (EVar "constructor") (arm (PCon "ConstructorReference" (PVar "typeRef") PWild (PVar "ordinal") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EVar "typeRef"))) (ELam ((PVar "owner")) (EMatch (EVar "owner") (arm (POr (PCon "TypeReference" (PVar "moduleName") (PVar "name")) (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") PWild)) () (EApp (EVar "Ok") (ETuple (EVar "moduleName") (EVar "name") (EVar "ordinal")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "constructor owner is not a type"))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (ELit (LString "switch key names a non-constructor")))))))))
(DTypeSig false "checkSite" (TyFun (TyCon "Int") (TyFun (TyCon "SourceSite") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkSite" (PWild (PCon "NoSourceSite")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkSite" ((PVar "index") (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "identityValid") (EVar "file")) (EBinOp ">" (EVar "line") (ELit (LInt 0)))) (EApp (EVar "unsigned") (EVar "line"))) (EApp (EVar "unsigned") (EVar "column"))) (EApp (EVar "unsigned") (EVar "endLine"))) (EApp (EVar "unsigned") (EVar "endColumn"))) (EBinOp "||" (EBinOp ">" (EVar "endLine") (EVar "line")) (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp ">=" (EVar "endColumn") (EVar "column")))))) (ELit (LString "invalid source site"))))
(DTypeSig false "codeNodes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode"))))))
(DFunDef false "codeNodes" ((PVar "owner") (PVar "instructions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "nodes")) (EApp (EVar "Ok") (EVar "nodes"))) (clause ((PVar "at") (PCons (PAs "instruction" (PCon "Instruction" (PVar "opcode") (PVar "operands"))) (PVar "rest")) (PVar "nodes")) (EMatch (EApp (EVar "ISA.opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "unknown opcode"))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EMethodRef "length") (EVar "operands"))))) (DoLet false false (PVar "node") (EApp (EApp (EApp (EApp (EApp (EVar "CodeNode") (EVar "at")) (EVar "next")) (EVar "instruction")) (EVar "row")) (EApp (EVar "A.fromList") (EVar "operands")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (EVar "node")) (EVar "nodes")))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "instructions")) (EMethodRef "empty"))))
(DTypeSig false "checkOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "FunctionCode") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))))
(DFunDef false "checkOperand" ((PVar "tables") (PVar "entry") (PVar "owner") (PVar "at") (PVar "kind") (PVar "value")) (EBlock (DoLet false true (PVar "bound") (ELam ((PVar "size")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EApp (EApp (EVar "within") (EVar "size")) (EVar "value"))) (ELit (LString "operand index out of bounds"))))) (DoExpr (EMatch (EVar "kind") (arm (PCon "Slot") () (EApp (EVar "bound") (EFieldAccess (EVar "entry") "slotCount"))) (arm (PCon "Capture") () (EApp (EVar "bound") (EFieldAccess (EVar "entry") "captureCount"))) (arm (PCon "Dictionary") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "DictionaryTemplate" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "DictionaryReference" PWild PWild PWild PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "dictionary operand is not a template"))))))))) (arm (PCon "Constant") () (EApp (EVar "bound") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "constants")))) (arm (PCon "Function") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit))))) (arm (PCon "Global") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "GlobalDefinition" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "GlobalImport" PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "global operand names a non-global"))))))))) (arm (PCon "Extern") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EVar "at")) (EVar "value"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "RuntimeExtern" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "extern operand names a non-extern"))))))))) (arm (PCon "Site") () (EApp (EVar "bound") (EFieldAccess (EVar "tables") "siteCount"))) (arm (PCon "Count") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Target") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Field") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "ValueKind") () (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "checkCallNode" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkCallNode" ((PVar "tables") (PVar "owner") (PVar "node")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "callArity") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "arity")) (ELet false (PVar "supplied") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (ELet false (PVar "countValid") (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "name") (arm (PLit (LString "CALL_PARTIAL")) () (EBinOp "<" (EVar "supplied") (EVar "arity"))) (arm (PLit (LString "CALL_OVER")) () (EBinOp ">" (EVar "supplied") (EVar "arity"))) (arm (PLit (LString "CALL_OVER_AT")) () (EBinOp ">" (EVar "supplied") (EVar "arity"))) (arm PWild () (EBinOp "==" (EVar "supplied") (EVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EVar "countValid")) (ELit (LString "call mode disagrees with function arity")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "requireClosed") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))))))))))
(DTypeSig false "checkNode" (TyFun (TyCon "Tables") (TyFun (TyCon "FunctionCode") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))))))
(DFunDef false "checkNode" ((PVar "tables") (PVar "entry") (PVar "owner") (PVar "nodes") (PVar "checkedSwitches") (PVar "node")) (ELet false (PCon "Instruction" PWild (PVar "operands")) (EFieldAccess (EVar "node") "instruction") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PTuple (PVar "kind") (PVar "value"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkOperand") (EVar "tables")) (EVar "entry")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EVar "kind")) (EVar "value"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "||" (EBinOp "/=" (EVar "kind") (EVar "ValueKind")) (EApp (EApp (EVar "ISA.representationAllowed") (EFieldAccess (EFieldAccess (EVar "node") "row") "name")) (EVar "value")))) (ELit (LString "representation is not supported by this opcode"))))))) (EApp (EApp (EVar "zip") (EFieldAccess (EFieldAccess (EVar "node") "row") "operands")) (EVar "operands")))) (ELam (PWild) (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "name") (arm (PLit (LString "MAKE_DICT")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (ELet false (PVar "witnessCount") (ELam ((PVar "supers") (PVar "prerequisites")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EBinOp "+" (EVar "supers") (EVar "prerequisites")))) (ELit (LString "dictionary witness count disagrees with template")))) (EMatch (EVar "reference") (arm (PCon "DictionaryTemplate" PWild PWild PWild (PVar "supers") (PVar "prerequisites")) () (EApp (EApp (EVar "witnessCount") (EVar "supers")) (EVar "prerequisites"))) (arm (PCon "DictionaryReference" PWild PWild (PVar "supers") (PVar "prerequisites") PWild) () (EApp (EApp (EVar "witnessCount") (EVar "supers")) (EVar "prerequisites"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "invalid dictionary template")))))))))) (arm (PLit (LString "CLOSURE")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (ELet false (PVar "captures") (EMatch (EVar "reference") (arm (PCon "BytecodeFunction" (PVar "target")) () (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EVar "target")) "captureCount")) (arm PWild () (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EVar "captures"))) (ELit (LString "closure capture count disagrees with target"))))))) (arm (PLit (LString "CALL_EXACT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_EXACT_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_PARTIAL")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_OVER")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CALL_OVER_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TAIL_EXACT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TAIL_EXACT_AT")) () (EApp (EApp (EApp (EVar "checkCallNode") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "GLOBAL_INIT")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "GlobalDefinition" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "cannot initialize an imported global"))))))))) (arm (PLit (LString "SWITCH_HEADER")) () (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "SwitchConstant" PWild PWild) () (EIf (EApp (EApp (EVar "M.has") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EUnOp "!" (EVar "checkedSwitches"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "chargeSwitch") (EVar "tables")) (EVar "owner")) (EVar "node"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild (PVar "target")) (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EApp (EApp (EVar "M.has") (EVar "target")) (EVar "nodes"))) (ELit (LString "switch target is not an instruction start"))))) (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "targets"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "checkedSwitches")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (ELit LUnit)) (EUnOp "!" (EVar "checkedSwitches")))) (EApp (EVar "Ok") (ELit LUnit))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "switch operand is not a switch table"))))))) (arm (PLit (LString "CONSTRUCTOR")) () (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" (PVar "index")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "referenceAt") (EVar "tables")) (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EMethodRef "index"))) (ELam ((PVar "reference")) (EMatch (EVar "reference") (arm (PCon "ConstructorReference" PWild PWild PWild (PVar "arity")) () (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 1))) (EVar "arity"))) (ELit (LString "constructor field count disagrees with metadata")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "invalid constructor reference"))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "constructor operand is not a constructor constant"))))))) (arm (PLit (LString "VARIANT_CHECK")) () (EApp (EApp (EApp (EVar "constructorOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TEST_TAG")) () (EApp (EApp (EApp (EVar "constructorOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "CONST")) () (EApp (EApp (EApp (EVar "literalOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm (PLit (LString "TEST_LITERAL")) () (EApp (EApp (EApp (EVar "literalOperand") (EVar "tables")) (EVar "owner")) (EVar "node"))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))))))
(DTypeSig false "constructorOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "constructorOperand" ((PVar "tables") (PVar "owner") (PVar "node")) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "expected constructor constant")))))))
(DTypeSig false "literalOperand" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "CodeNode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "literalOperand" ((PVar "tables") (PVar "owner") (PVar "node")) (EMatch (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "constants")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (arm (PCon "ConstructorConstant" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "constructor is not a literal"))))) (arm (PCon "SwitchConstant" PWild PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EFieldAccess (EVar "node") "at")) (ELit (LString "switch table is not a literal"))))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "successors" (TyFun (TyCon "Tables") (TyFun (TyCon "CodeNode") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "successors" ((PVar "tables") (PVar "node")) (EMatch (EFieldAccess (EFieldAccess (EVar "node") "row") "flow") (arm (PCon "Next") () (EListLit (EFieldAccess (EVar "node") "next"))) (arm (PCon "Jump") () (EListLit (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))))) (arm (PCon "Branch") () (EListLit (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0))) (EFieldAccess (EVar "node") "next"))) (arm (PCon "Return") () (EListLit)) (arm (PCon "Tail") () (EListLit)) (arm (PCon "Trap") () (EListLit)) (arm (PCon "Dispatch") () (EFieldAccess (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "switches")) (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) "targets"))))
(DTypeSig false "checkStack" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CodeNode")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkStack" ((PVar "tables") (PVar "owner") (PVar "nodes")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "at") (PVar "height")) (PVar "rest")) (PVar "seen") (PVar "dispatched")) (EMatch (EApp (EApp (EVar "M.get") (EVar "at")) (EVar "seen")) (arm (PCon "Some" (PVar "previous")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EVar "height") (EVar "previous"))) (ELit (LString "inconsistent stack height at control-flow join")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "dispatched"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "M.get") (EVar "at")) (EVar "nodes")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "control flow falls outside the instruction stream"))))) (arm (PCon "Some" (PVar "node")) () (EMatch (EApp (EVar "ISA.stackEffect") (EFieldAccess (EVar "node") "instruction")) (arm (PCon "Err" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EVar "at")) (ELit (LString "invalid instruction stack effect"))))) (arm (PCon "Ok" (PTuple (PVar "consumes") (PVar "produces") (PVar "flow"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp ">=" (EVar "height") (EVar "consumes"))) (ELit (LString "operand stack underflow")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "flow") (EVar "Return")) (EBinOp "/=" (EVar "flow") (EVar "Tail"))) (EBinOp "==" (EVar "height") (EVar "consumes")))) (ELit (LString "return or tail transfer leaves extra operands")))) (ELam (PWild) (ELet false (PVar "nextHeight") (EBinOp "+" (EBinOp "-" (EVar "height") (EVar "consumes")) (EVar "produces")) (ELet false (PVar "visited") (EApp (EApp (EApp (EVar "M.insert") (EVar "at")) (EVar "height")) (EVar "seen")) (EIf (EBinOp "==" (EVar "flow") (EVar "Dispatch")) (EMatch (EApp (EApp (EVar "M.get") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EVar "dispatched")) (arm (PCon "Some" (PVar "previous")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (EVar "at")) (EBinOp "==" (EVar "previous") (EVar "nextHeight"))) (ELit (LString "inconsistent stack height at shared switch")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "visited")) (EVar "dispatched"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "chargeSwitch") (EVar "tables")) (EVar "owner")) (EVar "node"))) (ELam (PWild) (ELet false (PVar "pending") (EApp (EApp (EMethodRef "map") (ELam ((PVar "target")) (ETuple (EVar "target") (EVar "nextHeight")))) (EApp (EApp (EVar "successors") (EVar "tables")) (EVar "node"))) (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "pending") (EVar "rest"))) (EVar "visited")) (EApp (EApp (EApp (EVar "M.insert") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "node") "operands")) (ELit (LInt 0)))) (EVar "nextHeight")) (EVar "dispatched")))))))) (EBlock (DoLet false false (PVar "pending") (EApp (EApp (EMethodRef "map") (ELam ((PVar "target")) (ETuple (EVar "target") (EVar "nextHeight")))) (EApp (EApp (EVar "successors") (EVar "tables")) (EVar "node")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EVar "pending") (EVar "rest"))) (EVar "visited")) (EVar "dispatched")))))))))))))))))))) (EApp (EApp (EApp (EVar "go") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0))))) (EMethodRef "empty")) (EMethodRef "empty"))))
(DTypeSig false "decodeFaultPosition" (TyFun (TyCon "ISA.DecodeFault") (TyCon "Int")))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.UnknownOpcode" (PVar "at") PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.OperandCount" (PVar "at") PWild PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.OperandRange" (PVar "at") PWild PWild)) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.TruncatedOperand" (PVar "at"))) (EVar "at"))
(DFunDef false "decodeFaultPosition" ((PCon "ISA.InvalidTarget" (PVar "at") PWild)) (EVar "at"))
(DTypeSig false "checkFunctionNames" (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))
(DFunDef false "checkFunctionNames" ((PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList) PWild) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EMethodRef "index")) (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (EVar "seen")))) (ELit (LString "duplicate function identity")))) (ELam (PWild) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (ELit LUnit)) (EVar "seen")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "entries")) (EMethodRef "empty"))))
(DTypeSig false "checkNeeds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkNeeds" (PWild (PList) PWild) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkNeeds" ((PVar "index") (PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "identityValid") (EVar "name"))) (ELit (LString "invalid required module")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (EMethodRef "index")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "seen")))) (ELit (LString "duplicate required module")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkNeeds") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "M.insert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))))
(DTypeSig false "checkPackage" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit")))))
(DFunDef false "checkPackage" ((PCon "None") (PVar "needs")) (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EVar "needs"))) (ELit (LString "required modules without a package"))))
(DFunDef false "checkPackage" ((PCon "Some" (PVar "digest")) (PVar "needs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EVar "identityValid") (EVar "digest"))) (ELit (LString "invalid package digest")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkNeeds") (ELit (LInt 0))) (EVar "needs")) (EMethodRef "empty")))))
(DTypeSig false "checkFunction" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyCon "FunctionCode") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))))
(DFunDef false "checkFunction" ((PVar "tables") (PVar "owner") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EApp (EVar "identityValid") (EFieldAccess (EVar "entry") "name"))) (ELit (LString "invalid function identity")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "argumentCount")) (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "slotCount"))) (EApp (EVar "unsigned") (EFieldAccess (EVar "entry") "captureCount")))) (ELit (LString "invalid frame count")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EVar "owner")) (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "entry") "argumentCount") (EFieldAccess (EVar "entry") "slotCount"))) (ELit (LString "argument prefix exceeds frame slots")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "ISA.decodeInstructions") (EFieldAccess (EVar "entry") "code")) (arm (PCon "Ok" (PVar "instructions")) () (EApp (EVar "Ok") (EVar "instructions"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "ValidationFault") (EVar "owner")) (EApp (EVar "decodeFaultPosition") (EVar "fault"))) (EApp (EMethodRef "display") (EVar "fault"))))))) (ELam ((PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "codeNodes") (EVar "owner")) (EVar "instructions"))) (ELam ((PVar "nodes")) (ELet false (PVar "checkedSwitches") (EApp (EVar "Ref") (EMethodRef "empty")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "checkNode") (EVar "tables")) (EVar "entry")) (EVar "owner")) (EVar "nodes")) (EVar "checkedSwitches")))) (EApp (EVar "M.values") (EVar "nodes")))) (ELam (PWild) (EApp (EApp (EApp (EVar "checkStack") (EVar "tables")) (EVar "owner")) (EVar "nodes"))))))))))))))))
(DTypeSig true "validateObject" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "ValidationFault")) (TyCon "Unit"))))
(DFunDef false "validateObject" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "object") "isaVersion") (EVar "ISA.isaVersion"))) (ELit (LString "unsupported bytecode ISA")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "object") "nativeAbiVersion") (EVar "abiVersion"))) (ELit (LString "incompatible native ABI")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EVar "identityValid") (EFieldAccess (EVar "object") "moduleName"))) (ELit (LString "invalid module identity")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkPackage") (EFieldAccess (EVar "object") "package")) (EFieldAccess (EVar "object") "needs"))) (ELam (PWild) (ELet false (PVar "switches") (EApp (EVar "A.fromList") (EApp (EApp (EMethodRef "map") (EVar "switchEdges")) (EFieldAccess (EVar "object") "constants"))) (ELet false (PVar "inputSize") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EMethodRef "length") (EFieldAccess (EVar "object") "constants"))) (EApp (EMethodRef "length") (EFieldAccess (EVar "object") "functions"))) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EVar "B.length") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "code")))) (EFieldAccess (EVar "object") "functions")))) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "constant")) (EMatch (EVar "constant") (arm (PCon "SwitchConstant" (PVar "arms") PWild) () (EApp (EMethodRef "length") (EVar "arms"))) (arm PWild () (ELit (LInt 0)))))) (EFieldAccess (EVar "object") "constants")))) (ELet false (PVar "tables") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Tables") (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "constants"))) (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "references"))) (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "functions"))) (EApp (EMethodRef "length") (EFieldAccess (EVar "object") "sites"))) (EVar "switches")) (EApp (EVar "Ref") (EBinOp "*" (ELit (LInt 8)) (EVar "inputSize")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EApp (EVar "checkReference") (EFieldAccess (EVar "object") "moduleName")) (EVar "tables"))) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkDefinitions") (EVar "tables")) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EVar "checkConstant") (EVar "tables"))) (EFieldAccess (EVar "object") "constants"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EVar "checkSite")) (EFieldAccess (EVar "object") "sites"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkFunctionNames") (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "walk") (EApp (EVar "checkFunction") (EVar "tables"))) (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EMatch (EFieldAccess (EVar "object") "initializer") (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "require") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (EApp (EApp (EVar "within") (EApp (EMethodRef "length") (EFieldAccess (EVar "tables") "functions"))) (EMethodRef "index"))) (ELit (LString "initializer index out of bounds")))) (ELam (PWild) (ELet false (PVar "entry") (EApp (EApp (EVar "$core.index") (EFieldAccess (EVar "tables") "functions")) (EMethodRef "index")) (EApp (EApp (EApp (EApp (EVar "require") (EMethodRef "index")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "argumentCount") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "entry") "captureCount") (ELit (LInt 0))))) (ELit (LString "initializer must be closed and nullary"))))))))))))))))))))))))))))))))
