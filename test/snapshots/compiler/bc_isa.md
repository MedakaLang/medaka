# META
source_lines=555
stages=DESUGAR,MARK
# SOURCE
import array as A
import bytes as B
import byte_builder as BB
import byte_parser as BP
import map as M
import set as S
import list.{reverse, zip, lookup}

-- Instructions use one opcode byte followed by unsigned little-endian u32
-- operands. Literals live in the constant pool, including full-width words.
-- Targets are absolute byte offsets into this stream, at instruction starts.
public export data OperandKind =
  | Slot
  | Count
  | Constant
  | Function
  | Global
  | Extern
  | Target
  | Site
  | Field
  | ValueKind
  | Capture
  | Dictionary
  deriving (Eq, Debug)

public export data StackUse = Fixed Int | Counted Int Int deriving (Eq, Debug)
public export data Flow =
  | Next
  | Jump
  | Branch
  | Return
  | Tail
  | Trap
  | Dispatch
  deriving (Eq, Debug)

public export data OpcodeRow = OpcodeRow {
  ordinal : Int,
  name : String,
  operands : List OperandKind,
  consumes : StackUse,
  produces : Int,
  flow : Flow,
  inlineExtern : Option String,
}

public export data Instruction = Instruction Int (List Int) deriving (Eq, Debug)
public export data DecodeFault =
  | UnknownOpcode Int Int
  | OperandCount Int Int Int
  | OperandRange Int Int Int
  | TruncatedOperand Int
  | InvalidTarget Int Int
  deriving (Eq, Debug, Display)

export
isaVersion : Int
isaVersion = 11

-- Value-kind ordinals select representations, not source-level type IDs.
export
valueKinds : List String
valueKinds = [
  "INT", "FLOAT", "U8", "U16", "U32", "U64", "I32", "I64", "CHAR", "BOOL",
  "STRING", "UNIT"
]

-- Counted's first field is a zero-based operand index; its second field is
-- an additional pop count (the closure of an indirect application, for example).
row : Int ->
  String ->
  List OperandKind ->
  StackUse ->
  Int ->
  Flow ->
  Option String ->
  OpcodeRow
row ordinal name operands consumes produces flow inlineExtern = OpcodeRow {
  ordinal = ordinal,
  name = name,
  operands = operands,
  consumes = consumes,
  produces = produces,
  flow = flow,
  inlineExtern = inlineExtern,
}

-- Extern names that share another extern's inline opcode.  The key is a
-- generated name: `support.util.setRefName` is spelled out because this table
-- imports no compiler module; bc_emit_extern_test fails if the two differ.
export
inlineAliases : List (String, String)
inlineAliases = [("$setRef", "setRef")]

-- The extern name the opcode table files an inline extern under.
export
inlineOwner : String -> String
inlineOwner key = optionOr key (lookup key inlineAliases)

export
opcodeRows : List OpcodeRow
opcodeRows = [
  row 0 "CONST" [Constant] (Fixed 0) 1 Next None,
  row 1 "LOAD_SLOT" [Slot] (Fixed 0) 1 Next None,
  row 2 "STORE_SLOT" [Slot] (Fixed 1) 0 Next None,
  row 3 "DROP" [] (Fixed 1) 0 Next None,
  row 4 "DUP" [] (Fixed 1) 2 Next None,
  row 5 "GLOBAL_GET" [Global] (Fixed 0) 1 Next None,
  row 6 "GLOBAL_INIT" [Global] (Fixed 1) 0 Next None,
  row 7 "CLOSURE" [Function, Count] (Counted 1 0) 1 Next None,
  row 8 "CELL_NEW" [] (Fixed 0) 1 Next None,
  row 9 "CELL_GET" [] (Fixed 1) 1 Next None,
  row 10 "CELL_SET" [] (Fixed 2) 0 Next None,
  row 11 "CONSTRUCTOR" [Constant, Count] (Counted 1 0) 1 Next None,
  row 12 "TUPLE" [Count] (Counted 0 0) 1 Next None,
  row 13 "CONS" [] (Fixed 2) 1 Next None,
  row 14 "NIL" [] (Fixed 0) 1 Next None,
  row 15 "ARRAY" [Count] (Counted 0 0) 1 Next None,
  row 16 "FIELD_GET" [Field] (Fixed 1) 1 Next None,
  row 17 "FIELD_UPDATE" [Field] (Fixed 2) 1 Next None,
  row 18 "VARIANT_CHECK" [Constant, Site] (Fixed 1) 1 Next None,
  row 19 "JUMP" [Target] (Fixed 0) 0 Jump None,
  row 20 "BRANCH_FALSE" [Target] (Fixed 1) 0 Branch None,
  row 21 "TEST_TAG" [Constant] (Fixed 1) 1 Next None,
  row 22 "TEST_LITERAL" [Constant] (Fixed 1) 1 Next None,
  row 23 "TEST_TUPLE" [Count] (Fixed 1) 1 Next None,
  row 24 "TEST_CONS" [] (Fixed 1) 1 Next None,
  row 25 "TEST_NIL" [] (Fixed 1) 1 Next None,
  row 26 "TEST_UNIT" [] (Fixed 1) 1 Next None,
  row 27 "MATCH_FAIL" [Site] (Fixed 0) 0 Trap None,
  row 28 "LET_REFUTED" [Site] (Fixed 0) 0 Trap None,
  row 29 "CALL_EXACT" [Function, Count] (Counted 1 0) 1 Next None,
  row 30 "CALL_PARTIAL" [Function, Count] (Counted 1 0) 1 Next None,
  row 31 "CALL_OVER" [Function, Count] (Counted 1 0) 1 Next None,
  row 32 "CALL_DYNAMIC" [Count] (Counted 0 1) 1 Next None,
  row 33 "TAIL_EXACT" [Function, Count] (Counted 1 0) 0 Tail None,
  row 34 "TAIL_DYNAMIC" [Count] (Counted 0 1) 0 Tail None,
  row 35 "RETURN" [] (Fixed 1) 0 Return None,
  row 36 "EXTERN_CALL" [Extern, Count, Site] (Counted 1 0) 1 Next None,
  row 37 "ADD" [ValueKind] (Fixed 2) 1 Next None,
  row 38 "ADD_CHECKED" [ValueKind, Site] (Fixed 2) 1 Next None,
  row 39 "SUB" [ValueKind] (Fixed 2) 1 Next None,
  row 40 "SUB_CHECKED" [ValueKind, Site] (Fixed 2) 1 Next None,
  row 41 "MUL" [ValueKind] (Fixed 2) 1 Next None,
  row 42 "MUL_CHECKED" [ValueKind, Site] (Fixed 2) 1 Next None,
  row 43 "DIV" [ValueKind] (Fixed 2) 1 Next None,
  row 44 "DIV_CHECKED" [ValueKind, Site] (Fixed 2) 1 Next None,
  row 45 "REM" [ValueKind] (Fixed 2) 1 Next None,
  row 46 "REM_CHECKED" [ValueKind, Site] (Fixed 2) 1 Next None,
  row 47 "EQ" [ValueKind] (Fixed 2) 1 Next None,
  row 48 "NE" [ValueKind] (Fixed 2) 1 Next None,
  row 49 "LT" [ValueKind] (Fixed 2) 1 Next None,
  row 50 "LE" [ValueKind] (Fixed 2) 1 Next None,
  row 51 "GT" [ValueKind] (Fixed 2) 1 Next None,
  row 52 "GE" [ValueKind] (Fixed 2) 1 Next None,
  row 53 "NEGATE" [ValueKind] (Fixed 1) 1 Next None,
  row 54 "NEGATE_CHECKED" [ValueKind, Site] (Fixed 1) 1 Next None,
  row 55 "NOT" [] (Fixed 1) 1 Next None,
  row 56 "APPEND" [ValueKind] (Fixed 2) 1 Next None,
  row 57 "REF" [] (Fixed 1) 1 Next (Some "Ref"),
  row 58 "SET_REF" [] (Fixed 2) 1 Next (Some "setRef"),
  -- The extern key is `support.util.fallthroughName`, spelled out because this
  -- table imports nothing; bc_emit_extern_test fails if the two differ.
  row 59 "FALLTHROUGH" [] (Fixed 0) 0 Trap (Some "$fallthrough"),
  row 60 "SOCKET_FD" [] (Fixed 1) 1 Next (Some "socketFd"),
  row 61 "LISTEN_SOCKET_FD" [] (Fixed 1) 1 Next (Some "listenSocketFd"),
  row 62 "PI" [] (Fixed 0) 1 Next (Some "pi"),
  row 63 "E" [] (Fixed 0) 1 Next (Some "e"),
  row 64 "INT_MIN" [] (Fixed 0) 1 Next (Some "intMinBound"),
  row 65 "INT_MAX" [] (Fixed 0) 1 Next (Some "intMaxBound"),
  row 66 "CHAR_MIN" [] (Fixed 0) 1 Next (Some "charMinBound"),
  row 67 "CHAR_MAX" [] (Fixed 0) 1 Next (Some "charMaxBound"),
  row 68 "INT_TO_FLOAT" [] (Fixed 1) 1 Next (Some "intToFloat"),
  row 69 "FLOAT_TO_INT" [Site] (Fixed 1) 1 Next (Some "floatToInt"),
  row 70 "ARRAY_LENGTH" [] (Fixed 1) 1 Next (Some "arrayLength"),
  row 71 "CHAR_CODE" [] (Fixed 1) 1 Next (Some "charCode"),
  row 72 "STRING_LENGTH" [] (Fixed 1) 1 Next (Some "stringLength"),
  row 73 "STRING_BYTE_LENGTH" [] (Fixed 1) 1 Next (Some "stringByteLength"),
  row 74 "ARRAY_GET_UNSAFE" [] (Fixed 2) 1 Next (Some "arrayGetUnsafe"),
  row 75 "ARRAY_SET_UNSAFE" [] (Fixed 3) 1 Next (Some "arraySetUnsafe"),
  row 76 "ARRAY_MAKE_WITH" [] (Fixed 2) 1 Next (Some "arrayMakeWith"),
  row 77 "U8_TRUNCATE" [] (Fixed 1) 1 Next (Some "u8Truncate"),
  row 78 "U8_TO_INT" [] (Fixed 1) 1 Next (Some "u8ToInt"),
  row 79 "U16_TRUNCATE" [] (Fixed 1) 1 Next (Some "u16Truncate"),
  row 80 "U16_TO_INT" [] (Fixed 1) 1 Next (Some "u16ToInt"),
  row 81 "U32_TRUNCATE" [] (Fixed 1) 1 Next (Some "u32Truncate"),
  row 82 "U32_TO_INT" [] (Fixed 1) 1 Next (Some "u32ToInt"),
  row 83 "I32_TRUNCATE" [] (Fixed 1) 1 Next (Some "i32Truncate"),
  row 84 "I32_TO_INT" [] (Fixed 1) 1 Next (Some "i32ToInt"),
  row 85 "U64_TRUNCATE" [] (Fixed 1) 1 Next (Some "u64Truncate"),
  row 86 "U64_TO_INT" [] (Fixed 1) 1 Next (Some "u64TruncateToInt"),
  row 87 "U64_AND" [] (Fixed 2) 1 Next (Some "u64BitAnd"),
  row 88 "U64_OR" [] (Fixed 2) 1 Next (Some "u64BitOr"),
  row 89 "U64_XOR" [] (Fixed 2) 1 Next (Some "u64BitXor"),
  row 90 "U64_SHL" [] (Fixed 2) 1 Next (Some "u64ShiftLeft"),
  row 91 "U64_SHR" [] (Fixed 2) 1 Next (Some "u64ShiftRight"),
  row 92 "U64_MUL_HIGH" [] (Fixed 2) 1 Next (Some "u64MulHigh"),
  row 93 "I64_FROM_BITS" [] (Fixed 1) 1 Next (Some "i64FromBits"),
  row 94 "I64_TO_BITS" [] (Fixed 1) 1 Next (Some "i64ToBits"),
  row 95 "SWITCH_HEADER" [Constant] (Fixed 1) 0 Dispatch None,
  row 96 "LOAD_CAPTURE" [Capture] (Fixed 0) 1 Next None,
  row 97 "MAKE_DICT" [Dictionary, Count] (Counted 1 0) 1 Next None,
  row 98 "NULL_DICT" [] (Fixed 0) 1 Next None,
  row 99 "DICT_SLOT" [Field] (Fixed 1) 1 Next None,
  row 100 "APPEND_SEQUENCE" [] (Fixed 2) 1 Next None,
  row 101 "WITH_FILE_READ" [] (Fixed 2) 1 Next None,
  row 102 "WITH_FILE_WRITE" [] (Fixed 2) 1 Next None,
  row 103 "TAIL_FILE_READ" [] (Fixed 2) 0 Tail None,
  row 104 "TAIL_FILE_WRITE" [] (Fixed 2) 0 Tail None,
  row 105 "LIST_BUILDER_NEW" [] (Fixed 0) 1 Next None,
  row 106 "LIST_BUILDER_APPEND" [] (Fixed 2) 0 Next None,
  row 107 "LIST_BUILDER_FINISH" [] (Fixed 2) 1 Next None,
  row 108 "VARIANT_MISS" [Site] (Fixed 1) 0 Trap None,
  row 109 "CALL_DYNAMIC_AT" [Count, Site] (Counted 0 1) 1 Next None,
  row 110 "TAIL_DYNAMIC_AT" [Count, Site] (Counted 0 1) 0 Tail None,
  row 111 "CALL_EXACT_AT" [Function, Count, Site] (Counted 1 0) 1 Next None,
  row 112 "TAIL_EXACT_AT" [Function, Count, Site] (Counted 1 0) 0 Tail None,
  row 113 "CALL_OVER_AT" [Function, Count, Site] (Counted 1 0) 1 Next None,
  row 114 "ARRAY_INDEX" [Site] (Fixed 2) 1 Next None,
  row 115 "WITH_EXEC" [] (Fixed 2) 1 Next None,
  row 116 "TAIL_EXEC" [] (Fixed 2) 0 Tail None,
  row 117 "WITH_NET" [] (Fixed 2) 1 Next None,
  row 118 "TAIL_NET" [] (Fixed 2) 0 Tail None,
  row 119 "SOME_PAYLOAD" [] (Fixed 1) 1 Next None,
]

-- Primitive rows admit only representations with defined scalar operations.
representationPairs : M.Map (String, Int) Unit
representationPairs =
  M.fromList
    (flatMap
      ((names, kinds) =>
        flatMap (name => map (kind => ((name, kind), ())) kinds) names)
      [
        (["ADD", "SUB", "MUL", "DIV", "REM", "NEGATE"], [0..8]),
        (
          [
            "ADD_CHECKED", "SUB_CHECKED", "MUL_CHECKED", "DIV_CHECKED",
            "REM_CHECKED", "NEGATE_CHECKED"
          ],
          [0, 2, 3, 4, 5, 6, 7],
        ),
        (["EQ", "NE", "LT", "LE", "GT", "GE"], [0..12]),
        (["APPEND"], [10]),
      ])

export
representationAllowed : String -> Int -> Bool
representationAllowed name kind = M.has (name, kind) representationPairs

rowsByNumber : M.Map Int OpcodeRow
rowsByNumber = M.fromList (map (r => (r.ordinal, r)) opcodeRows)

rowsByName : M.Map String OpcodeRow
rowsByName = M.fromList (map (r => (r.name, r)) opcodeRows)

-- Wire definitions can precede execution support. New opcodes remain refused
-- until their dispatcher is implemented and their name is admitted here.
runtimeOpcodeNames : S.Set String
runtimeOpcodeNames = S.fromList [
  "CONST",
  "LOAD_SLOT",
  "STORE_SLOT",
  "DROP",
  "DUP",
  "GLOBAL_GET",
  "GLOBAL_INIT",
  "CLOSURE",
  "CELL_NEW",
  "CELL_GET",
  "CELL_SET",
  "CONSTRUCTOR",
  "TUPLE",
  "CONS",
  "NIL",
  "ARRAY",
  "FIELD_GET",
  "VARIANT_CHECK",
  "JUMP",
  "BRANCH_FALSE",
  "TEST_TAG",
  "TEST_LITERAL",
  "TEST_TUPLE",
  "TEST_CONS",
  "TEST_NIL",
  "TEST_UNIT",
  "MATCH_FAIL",
  "LET_REFUTED",
  "CALL_EXACT",
  "CALL_PARTIAL",
  "CALL_OVER",
  "CALL_DYNAMIC",
  "CALL_DYNAMIC_AT",
  "TAIL_DYNAMIC_AT",
  "CALL_EXACT_AT",
  "TAIL_EXACT_AT",
  "CALL_OVER_AT",
  "ARRAY_INDEX",
  "TAIL_EXACT",
  "TAIL_DYNAMIC",
  "RETURN",
  "EXTERN_CALL",
  "ADD",
  "ADD_CHECKED",
  "SUB",
  "SUB_CHECKED",
  "MUL",
  "MUL_CHECKED",
  "DIV",
  "DIV_CHECKED",
  "REM",
  "REM_CHECKED",
  "EQ",
  "NE",
  "LT",
  "LE",
  "GT",
  "GE",
  "NEGATE",
  "NEGATE_CHECKED",
  "NOT",
  "APPEND",
  "REF",
  "SET_REF",
  "PI",
  "E",
  "INT_MIN",
  "INT_MAX",
  "CHAR_MIN",
  "CHAR_MAX",
  "INT_TO_FLOAT",
  "FLOAT_TO_INT",
  "ARRAY_LENGTH",
  "CHAR_CODE",
  "STRING_LENGTH",
  "STRING_BYTE_LENGTH",
  "ARRAY_GET_UNSAFE",
  "ARRAY_SET_UNSAFE",
  "ARRAY_MAKE_WITH",
  "U8_TRUNCATE",
  "U8_TO_INT",
  "U16_TRUNCATE",
  "U16_TO_INT",
  "U32_TRUNCATE",
  "U32_TO_INT",
  "I32_TRUNCATE",
  "I32_TO_INT",
  "U64_TRUNCATE",
  "U64_TO_INT",
  "U64_AND",
  "U64_OR",
  "U64_XOR",
  "U64_SHL",
  "U64_SHR",
  "U64_MUL_HIGH",
  "I64_FROM_BITS",
  "I64_TO_BITS",
  "SWITCH_HEADER",
  "LOAD_CAPTURE",
  "MAKE_DICT",
  "NULL_DICT",
  "DICT_SLOT",
  "APPEND_SEQUENCE",
  "WITH_FILE_READ",
  "WITH_FILE_WRITE",
  "TAIL_FILE_READ",
  "TAIL_FILE_WRITE",
  "WITH_EXEC",
  "TAIL_EXEC",
  "WITH_NET",
  "TAIL_NET",
  "LIST_BUILDER_NEW",
  "LIST_BUILDER_APPEND",
  "LIST_BUILDER_FINISH",
  "VARIANT_MISS",
  "SOME_PAYLOAD",
]

export
opcodeImplemented : Int -> Bool
opcodeImplemented ordinal = match opcodeAt ordinal
  Some row => S.has row.name runtimeOpcodeNames
  None => False

export
opcodeAt : Int -> Option OpcodeRow
opcodeAt n = M.get n rowsByNumber

export
opcodeNamed : String -> Option OpcodeRow
opcodeNamed name = M.get name rowsByName

validOperand : OperandKind -> Int -> Bool
validOperand ValueKind n = n >= 0 && n < length valueKinds
validOperand _ n = n >= 0 && n <= 4294967295

checkOperands : Int -> List OperandKind -> List Int -> Result DecodeFault Unit
checkOperands at kinds values = go 0 kinds values
  where
    go _ [] [] = Ok ()
    go i (kind :: rest) (value :: remaining) =
      if validOperand kind value then
        go (i + 1) rest remaining
      else
        Err (OperandRange at i value)
    go _ _ _ = Err (OperandCount at (length kinds) (length values))

instructionRow : Int -> Instruction -> Result DecodeFault OpcodeRow
instructionRow at (Instruction code operands) = match opcodeAt code
  None => Err (UnknownOpcode at code)
  Some r => do
    checkOperands at r.operands operands
    Ok r

export
instructionSize : Instruction -> Result DecodeFault Int
instructionSize instruction = do
  r <- instructionRow 0 instruction
  Ok (1 + 4 * length r.operands)

export
stackEffect : Instruction -> Result DecodeFault (Int, Int, Flow)
stackEffect (instruction@(Instruction _ operands)) = do
  r <- instructionRow 0 instruction
  let consumed = match r.consumes
    Fixed n => n
    Counted index base => base + (A.fromList operands)[index]
  Ok (consumed, r.produces, r.flow)

writeInstructions : BB.Builder ->
  Int ->
  List Instruction ->
  Result DecodeFault Unit
writeInstructions _ _ [] = Ok ()
writeInstructions builder at ((instruction@(Instruction code operands)) :: rest) =
  match instructionRow at instruction
    Err fault => Err fault
    Ok r =>
      BB.emitU8 (u8Truncate code) builder
      each (value => BB.emitU32LE (u32Truncate value) builder) operands
      writeInstructions builder (at + 1 + 4 * length r.operands) rest

export
encodeInstructions : List Instruction -> Result DecodeFault B.Bytes
encodeInstructions instructions = do
  let builder = BB.new ()
  writeInstructions builder 0 instructions
  let encoded = BB.buildBytes builder
  _ <- decodeInstructions encoded
  Ok encoded

readOperands : B.Bytes ->
  Int ->
  List OperandKind ->
  Result DecodeFault (List Int, Int)
readOperands _ at [] = Ok ([], at)
readOperands bytes at (_ :: rest) =
  match BP.runFrom BP.leU32 bytes at (B.length bytes)
    BP.BErr _ _ => Err (TruncatedOperand at)
    BP.BOk word next => do
      (values, end) <- readOperands bytes next rest
      Ok (u32ToInt word :: values, end)

readInstructions : B.Bytes ->
  Int ->
  List (Int, Instruction) ->
  Result DecodeFault (List (Int, Instruction))
readInstructions bytes at acc =
  if at == B.length bytes then
    Ok (reverse acc)
  else
    let code = u8ToInt bytes[at]
    match opcodeAt code
      None => Err (UnknownOpcode at code)
      Some r => do
        (operands, next) <- readOperands bytes (at + 1) r.operands
        checkOperands at r.operands operands
        readInstructions bytes next ((at, Instruction code operands) :: acc)

checkTargets : M.Map Int Unit ->
  Int ->
  List OperandKind ->
  List Int ->
  Result DecodeFault Unit
checkTargets starts at kinds values = go kinds values
  where
    go [] [] = Ok ()
    go (kind :: rest) (value :: remaining) =
      if kind == Target && not (M.has value starts) then
        Err (InvalidTarget at value)
      else
        go rest remaining
    go remaining values =
      Err (OperandCount at (length remaining) (length values))

checkStreamTargets : M.Map Int Unit ->
  List (Int, Instruction) ->
  Result DecodeFault Unit
checkStreamTargets _ [] = Ok ()
checkStreamTargets starts ((at, instruction@(Instruction _ operands)) :: rest) =
  do
    r <- instructionRow at instruction
    checkTargets starts at r.operands operands
    checkStreamTargets starts rest

export
decodeInstructions : B.Bytes -> Result DecodeFault (List Instruction)
decodeInstructions bytes = do
  positioned <- readInstructions bytes 0 []
  let starts = M.fromList (map ((at, _) => (at, ())) positioned)
  checkStreamTargets starts positioned
  Ok (map snd positioned)

export
renderOpcodeHeader : Int -> String
renderOpcodeHeader objectVersion = stringConcat [
  "/* Generated by compiler/entries/bc_isa_gen_main.mdk. */\n",
  "#ifndef MEDAKA_VM_OPCODES_H\n#define MEDAKA_VM_OPCODES_H\n",
  "#define MDK_BC_ISA_VERSION \{intToString isaVersion}\n",
  "#define MDK_BCO_FORMAT_VERSION \{intToString objectVersion}\n",
  "enum mdk_bc_opcode {\n",
  stringConcat
    (map (r => "  MDK_BC_\{r.name} = \{intToString r.ordinal},\n") opcodeRows),
  "  MDK_BC_OPCODE_COUNT = \{intToString (length opcodeRows)}\n};\n",
  "enum mdk_bc_value_kind {\n",
  stringConcat
    (map
      ((n, name) => "  MDK_BC_KIND_\{name} = \{intToString n},\n")
      (zip [0..length valueKinds] valueKinds)),
  "};\n",
  "enum mdk_bc_flow { MDK_BC_FLOW_NEXT, MDK_BC_FLOW_JUMP, MDK_BC_FLOW_BRANCH, MDK_BC_FLOW_RETURN, MDK_BC_FLOW_TAIL, MDK_BC_FLOW_TRAP, MDK_BC_FLOW_DISPATCH };\n",
  "struct mdk_bc_shape { int operands, count_operand, pops, pushes, implemented; enum mdk_bc_flow flow; };\n",
  "static inline const struct mdk_bc_shape *mdk_bc_shape_at(unsigned opcode) {\n",
  "  static const struct mdk_bc_shape shapes[MDK_BC_OPCODE_COUNT] = {\n",
  stringConcat (map renderShape opcodeRows),
  "  };\n  return opcode < MDK_BC_OPCODE_COUNT ? &shapes[opcode] : 0;\n}\n#endif\n",
]

flowName : Flow -> String
flowName Next = "NEXT"
flowName Jump = "JUMP"
flowName Branch = "BRANCH"
flowName Return = "RETURN"
flowName Tail = "TAIL"
flowName Trap = "TRAP"
flowName Dispatch = "DISPATCH"

renderShape : OpcodeRow -> String
renderShape row =
  let (operand, fixed) = match row.consumes
    Fixed count => (-1, count)
    Counted index extra => (index, extra)
  let implemented = if S.has row.name runtimeOpcodeNames then 1 else 0
  "    {\{length row.operands}, \{operand}, \{fixed}, \{row.produces}, \{implemented}, MDK_BC_FLOW_\{flowName row.flow}},\n"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false) (mem "lookup" false))))
(DData Public "OperandKind" () ((variant "Slot" (ConPos)) (variant "Count" (ConPos)) (variant "Constant" (ConPos)) (variant "Function" (ConPos)) (variant "Global" (ConPos)) (variant "Extern" (ConPos)) (variant "Target" (ConPos)) (variant "Site" (ConPos)) (variant "Field" (ConPos)) (variant "ValueKind" (ConPos)) (variant "Capture" (ConPos)) (variant "Dictionary" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OperandKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Slot") (PCon "Slot")) () (EVar "True")) (arm (PTuple (PCon "Count") (PCon "Count")) () (EVar "True")) (arm (PTuple (PCon "Constant") (PCon "Constant")) () (EVar "True")) (arm (PTuple (PCon "Function") (PCon "Function")) () (EVar "True")) (arm (PTuple (PCon "Global") (PCon "Global")) () (EVar "True")) (arm (PTuple (PCon "Extern") (PCon "Extern")) () (EVar "True")) (arm (PTuple (PCon "Target") (PCon "Target")) () (EVar "True")) (arm (PTuple (PCon "Site") (PCon "Site")) () (EVar "True")) (arm (PTuple (PCon "Field") (PCon "Field")) () (EVar "True")) (arm (PTuple (PCon "ValueKind") (PCon "ValueKind")) () (EVar "True")) (arm (PTuple (PCon "Capture") (PCon "Capture")) () (EVar "True")) (arm (PTuple (PCon "Dictionary") (PCon "Dictionary")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OperandKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Slot") () (ELit (LString "Slot"))) (arm (PCon "Count") () (ELit (LString "Count"))) (arm (PCon "Constant") () (ELit (LString "Constant"))) (arm (PCon "Function") () (ELit (LString "Function"))) (arm (PCon "Global") () (ELit (LString "Global"))) (arm (PCon "Extern") () (ELit (LString "Extern"))) (arm (PCon "Target") () (ELit (LString "Target"))) (arm (PCon "Site") () (ELit (LString "Site"))) (arm (PCon "Field") () (ELit (LString "Field"))) (arm (PCon "ValueKind") () (ELit (LString "ValueKind"))) (arm (PCon "Capture") () (ELit (LString "Capture"))) (arm (PCon "Dictionary") () (ELit (LString "Dictionary")))))))
(DData Public "StackUse" () ((variant "Fixed" (ConPos (TyCon "Int"))) (variant "Counted" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "StackUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fixed" (PVar "$der$a0")) (PCon "Fixed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Counted" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Counted" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "StackUse")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Fixed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Fixed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Counted" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Counted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Flow" () ((variant "Next" (ConPos)) (variant "Jump" (ConPos)) (variant "Branch" (ConPos)) (variant "Return" (ConPos)) (variant "Tail" (ConPos)) (variant "Trap" (ConPos)) (variant "Dispatch" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Flow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Next") (PCon "Next")) () (EVar "True")) (arm (PTuple (PCon "Jump") (PCon "Jump")) () (EVar "True")) (arm (PTuple (PCon "Branch") (PCon "Branch")) () (EVar "True")) (arm (PTuple (PCon "Return") (PCon "Return")) () (EVar "True")) (arm (PTuple (PCon "Tail") (PCon "Tail")) () (EVar "True")) (arm (PTuple (PCon "Trap") (PCon "Trap")) () (EVar "True")) (arm (PTuple (PCon "Dispatch") (PCon "Dispatch")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Flow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Next") () (ELit (LString "Next"))) (arm (PCon "Jump") () (ELit (LString "Jump"))) (arm (PCon "Branch") () (ELit (LString "Branch"))) (arm (PCon "Return") () (ELit (LString "Return"))) (arm (PCon "Tail") () (ELit (LString "Tail"))) (arm (PCon "Trap") () (ELit (LString "Trap"))) (arm (PCon "Dispatch") () (ELit (LString "Dispatch")))))))
(DData Public "OpcodeRow" () ((variant "OpcodeRow" (ConNamed (field "ordinal" (TyCon "Int")) (field "name" (TyCon "String")) (field "operands" (TyApp (TyCon "List") (TyCon "OperandKind"))) (field "consumes" (TyCon "StackUse")) (field "produces" (TyCon "Int")) (field "flow" (TyCon "Flow")) (field "inlineExtern" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "Instruction" () ((variant "Instruction" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Instruction")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instruction" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Instruction" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Instruction")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Instruction" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Instruction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "DecodeFault" () ((variant "UnknownOpcode" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "OperandCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "OperandRange" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "TruncatedOperand" (ConPos (TyCon "Int"))) (variant "InvalidTarget" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "DecodeFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UnknownOpcode" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "OperandCount" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "OperandRange" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "TruncatedOperand" (PVar "$der$a0")) (PCon "TruncatedOperand" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidTarget" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DecodeFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UnknownOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandCount ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandRange ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "TruncatedOperand" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TruncatedOperand ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidTarget ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "DecodeFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UnknownOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandCount ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandRange ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "TruncatedOperand" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TruncatedOperand ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidTarget ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig true "isaVersion" (TyCon "Int"))
(DFunDef false "isaVersion" () (ELit (LInt 11)))
(DTypeSig true "valueKinds" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "valueKinds" () (EListLit (ELit (LString "INT")) (ELit (LString "FLOAT")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "U64")) (ELit (LString "I32")) (ELit (LString "I64")) (ELit (LString "CHAR")) (ELit (LString "BOOL")) (ELit (LString "STRING")) (ELit (LString "UNIT"))))
(DTypeSig false "row" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyCon "StackUse") (TyFun (TyCon "Int") (TyFun (TyCon "Flow") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "OpcodeRow")))))))))
(DFunDef false "row" ((PVar "ordinal") (PVar "name") (PVar "operands") (PVar "consumes") (PVar "produces") (PVar "flow") (PVar "inlineExtern")) (ERecordCreate "OpcodeRow" ((fa "ordinal" (EVar "ordinal")) (fa "name" (EVar "name")) (fa "operands" (EVar "operands")) (fa "consumes" (EVar "consumes")) (fa "produces" (EVar "produces")) (fa "flow" (EVar "flow")) (fa "inlineExtern" (EVar "inlineExtern")))))
(DTypeSig true "inlineAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "inlineAliases" () (EListLit (ETuple (ELit (LString "$setRef")) (ELit (LString "setRef")))))
(DTypeSig true "inlineOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inlineOwner" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "inlineAliases"))))
(DTypeSig true "opcodeRows" (TyApp (TyCon "List") (TyCon "OpcodeRow")))
(DFunDef false "opcodeRows" () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 0))) (ELit (LString "CONST"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 1))) (ELit (LString "LOAD_SLOT"))) (EListLit (EVar "Slot"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 2))) (ELit (LString "STORE_SLOT"))) (EListLit (EVar "Slot"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 3))) (ELit (LString "DROP"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 4))) (ELit (LString "DUP"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 2))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 5))) (ELit (LString "GLOBAL_GET"))) (EListLit (EVar "Global"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 6))) (ELit (LString "GLOBAL_INIT"))) (EListLit (EVar "Global"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 7))) (ELit (LString "CLOSURE"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 8))) (ELit (LString "CELL_NEW"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 9))) (ELit (LString "CELL_GET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 10))) (ELit (LString "CELL_SET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 11))) (ELit (LString "CONSTRUCTOR"))) (EListLit (EVar "Constant") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 12))) (ELit (LString "TUPLE"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 13))) (ELit (LString "CONS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 14))) (ELit (LString "NIL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 15))) (ELit (LString "ARRAY"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 16))) (ELit (LString "FIELD_GET"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 17))) (ELit (LString "FIELD_UPDATE"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 18))) (ELit (LString "VARIANT_CHECK"))) (EListLit (EVar "Constant") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 19))) (ELit (LString "JUMP"))) (EListLit (EVar "Target"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Jump")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 20))) (ELit (LString "BRANCH_FALSE"))) (EListLit (EVar "Target"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Branch")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 21))) (ELit (LString "TEST_TAG"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 22))) (ELit (LString "TEST_LITERAL"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 23))) (ELit (LString "TEST_TUPLE"))) (EListLit (EVar "Count"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 24))) (ELit (LString "TEST_CONS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 25))) (ELit (LString "TEST_NIL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 26))) (ELit (LString "TEST_UNIT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 27))) (ELit (LString "MATCH_FAIL"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 28))) (ELit (LString "LET_REFUTED"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 29))) (ELit (LString "CALL_EXACT"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 30))) (ELit (LString "CALL_PARTIAL"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 31))) (ELit (LString "CALL_OVER"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 32))) (ELit (LString "CALL_DYNAMIC"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 33))) (ELit (LString "TAIL_EXACT"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 34))) (ELit (LString "TAIL_DYNAMIC"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 35))) (ELit (LString "RETURN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Return")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 36))) (ELit (LString "EXTERN_CALL"))) (EListLit (EVar "Extern") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 37))) (ELit (LString "ADD"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 38))) (ELit (LString "ADD_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 39))) (ELit (LString "SUB"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 40))) (ELit (LString "SUB_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 41))) (ELit (LString "MUL"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 42))) (ELit (LString "MUL_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 43))) (ELit (LString "DIV"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 44))) (ELit (LString "DIV_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 45))) (ELit (LString "REM"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 46))) (ELit (LString "REM_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 47))) (ELit (LString "EQ"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 48))) (ELit (LString "NE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 49))) (ELit (LString "LT"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 50))) (ELit (LString "LE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 51))) (ELit (LString "GT"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 52))) (ELit (LString "GE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 53))) (ELit (LString "NEGATE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 54))) (ELit (LString "NEGATE_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 55))) (ELit (LString "NOT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 56))) (ELit (LString "APPEND"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 57))) (ELit (LString "REF"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "Ref")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 58))) (ELit (LString "SET_REF"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "setRef")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 59))) (ELit (LString "FALLTHROUGH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EApp (EVar "Some") (ELit (LString "$fallthrough")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 60))) (ELit (LString "SOCKET_FD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "socketFd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 61))) (ELit (LString "LISTEN_SOCKET_FD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "listenSocketFd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 62))) (ELit (LString "PI"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "pi")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 63))) (ELit (LString "E"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "e")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 64))) (ELit (LString "INT_MIN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intMinBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 65))) (ELit (LString "INT_MAX"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intMaxBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 66))) (ELit (LString "CHAR_MIN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charMinBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 67))) (ELit (LString "CHAR_MAX"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charMaxBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 68))) (ELit (LString "INT_TO_FLOAT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intToFloat")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 69))) (ELit (LString "FLOAT_TO_INT"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "floatToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 70))) (ELit (LString "ARRAY_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 71))) (ELit (LString "CHAR_CODE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charCode")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 72))) (ELit (LString "STRING_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "stringLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 73))) (ELit (LString "STRING_BYTE_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "stringByteLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 74))) (ELit (LString "ARRAY_GET_UNSAFE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayGetUnsafe")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 75))) (ELit (LString "ARRAY_SET_UNSAFE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 3)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arraySetUnsafe")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 76))) (ELit (LString "ARRAY_MAKE_WITH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayMakeWith")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 77))) (ELit (LString "U8_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u8Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 78))) (ELit (LString "U8_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u8ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 79))) (ELit (LString "U16_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u16Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 80))) (ELit (LString "U16_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u16ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 81))) (ELit (LString "U32_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u32Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 82))) (ELit (LString "U32_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u32ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 83))) (ELit (LString "I32_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i32Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 84))) (ELit (LString "I32_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i32ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 85))) (ELit (LString "U64_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 86))) (ELit (LString "U64_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64TruncateToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 87))) (ELit (LString "U64_AND"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitAnd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 88))) (ELit (LString "U64_OR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitOr")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 89))) (ELit (LString "U64_XOR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitXor")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 90))) (ELit (LString "U64_SHL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64ShiftLeft")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 91))) (ELit (LString "U64_SHR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64ShiftRight")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 92))) (ELit (LString "U64_MUL_HIGH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64MulHigh")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 93))) (ELit (LString "I64_FROM_BITS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i64FromBits")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 94))) (ELit (LString "I64_TO_BITS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i64ToBits")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 95))) (ELit (LString "SWITCH_HEADER"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Dispatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 96))) (ELit (LString "LOAD_CAPTURE"))) (EListLit (EVar "Capture"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 97))) (ELit (LString "MAKE_DICT"))) (EListLit (EVar "Dictionary") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 98))) (ELit (LString "NULL_DICT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 99))) (ELit (LString "DICT_SLOT"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 100))) (ELit (LString "APPEND_SEQUENCE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 101))) (ELit (LString "WITH_FILE_READ"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 102))) (ELit (LString "WITH_FILE_WRITE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 103))) (ELit (LString "TAIL_FILE_READ"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 104))) (ELit (LString "TAIL_FILE_WRITE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 105))) (ELit (LString "LIST_BUILDER_NEW"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 106))) (ELit (LString "LIST_BUILDER_APPEND"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 107))) (ELit (LString "LIST_BUILDER_FINISH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 108))) (ELit (LString "VARIANT_MISS"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 109))) (ELit (LString "CALL_DYNAMIC_AT"))) (EListLit (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 110))) (ELit (LString "TAIL_DYNAMIC_AT"))) (EListLit (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 111))) (ELit (LString "CALL_EXACT_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 112))) (ELit (LString "TAIL_EXACT_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 113))) (ELit (LString "CALL_OVER_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 114))) (ELit (LString "ARRAY_INDEX"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 115))) (ELit (LString "WITH_EXEC"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 116))) (ELit (LString "TAIL_EXEC"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 117))) (ELit (LString "WITH_NET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 118))) (ELit (LString "TAIL_NET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 119))) (ELit (LString "SOME_PAYLOAD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None"))))
(DTypeSig false "representationPairs" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "representationPairs" () (EApp (EVar "M.fromList") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "names") (PVar "kinds"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (ETuple (EVar "name") (EVar "kind")) (ELit LUnit)))) (EVar "kinds")))) (EVar "names")))) (EListLit (ETuple (EListLit (ELit (LString "ADD")) (ELit (LString "SUB")) (ELit (LString "MUL")) (ELit (LString "DIV")) (ELit (LString "REM")) (ELit (LString "NEGATE"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 8)) false)) (ETuple (EListLit (ELit (LString "ADD_CHECKED")) (ELit (LString "SUB_CHECKED")) (ELit (LString "MUL_CHECKED")) (ELit (LString "DIV_CHECKED")) (ELit (LString "REM_CHECKED")) (ELit (LString "NEGATE_CHECKED"))) (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)))) (ETuple (EListLit (ELit (LString "EQ")) (ELit (LString "NE")) (ELit (LString "LT")) (ELit (LString "LE")) (ELit (LString "GT")) (ELit (LString "GE"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) false)) (ETuple (EListLit (ELit (LString "APPEND"))) (EListLit (ELit (LInt 10))))))))
(DTypeSig true "representationAllowed" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "representationAllowed" ((PVar "name") (PVar "kind")) (EApp (EApp (EVar "M.has") (ETuple (EVar "name") (EVar "kind"))) (EVar "representationPairs")))
(DTypeSig false "rowsByNumber" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "OpcodeRow")))
(DFunDef false "rowsByNumber" () (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "ordinal") (EVar "r")))) (EVar "opcodeRows"))))
(DTypeSig false "rowsByName" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "OpcodeRow")))
(DFunDef false "rowsByName" () (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "name") (EVar "r")))) (EVar "opcodeRows"))))
(DTypeSig false "runtimeOpcodeNames" (TyApp (TyCon "S.Set") (TyCon "String")))
(DFunDef false "runtimeOpcodeNames" () (EApp (EVar "S.fromList") (EListLit (ELit (LString "CONST")) (ELit (LString "LOAD_SLOT")) (ELit (LString "STORE_SLOT")) (ELit (LString "DROP")) (ELit (LString "DUP")) (ELit (LString "GLOBAL_GET")) (ELit (LString "GLOBAL_INIT")) (ELit (LString "CLOSURE")) (ELit (LString "CELL_NEW")) (ELit (LString "CELL_GET")) (ELit (LString "CELL_SET")) (ELit (LString "CONSTRUCTOR")) (ELit (LString "TUPLE")) (ELit (LString "CONS")) (ELit (LString "NIL")) (ELit (LString "ARRAY")) (ELit (LString "FIELD_GET")) (ELit (LString "VARIANT_CHECK")) (ELit (LString "JUMP")) (ELit (LString "BRANCH_FALSE")) (ELit (LString "TEST_TAG")) (ELit (LString "TEST_LITERAL")) (ELit (LString "TEST_TUPLE")) (ELit (LString "TEST_CONS")) (ELit (LString "TEST_NIL")) (ELit (LString "TEST_UNIT")) (ELit (LString "MATCH_FAIL")) (ELit (LString "LET_REFUTED")) (ELit (LString "CALL_EXACT")) (ELit (LString "CALL_PARTIAL")) (ELit (LString "CALL_OVER")) (ELit (LString "CALL_DYNAMIC")) (ELit (LString "CALL_DYNAMIC_AT")) (ELit (LString "TAIL_DYNAMIC_AT")) (ELit (LString "CALL_EXACT_AT")) (ELit (LString "TAIL_EXACT_AT")) (ELit (LString "CALL_OVER_AT")) (ELit (LString "ARRAY_INDEX")) (ELit (LString "TAIL_EXACT")) (ELit (LString "TAIL_DYNAMIC")) (ELit (LString "RETURN")) (ELit (LString "EXTERN_CALL")) (ELit (LString "ADD")) (ELit (LString "ADD_CHECKED")) (ELit (LString "SUB")) (ELit (LString "SUB_CHECKED")) (ELit (LString "MUL")) (ELit (LString "MUL_CHECKED")) (ELit (LString "DIV")) (ELit (LString "DIV_CHECKED")) (ELit (LString "REM")) (ELit (LString "REM_CHECKED")) (ELit (LString "EQ")) (ELit (LString "NE")) (ELit (LString "LT")) (ELit (LString "LE")) (ELit (LString "GT")) (ELit (LString "GE")) (ELit (LString "NEGATE")) (ELit (LString "NEGATE_CHECKED")) (ELit (LString "NOT")) (ELit (LString "APPEND")) (ELit (LString "REF")) (ELit (LString "SET_REF")) (ELit (LString "PI")) (ELit (LString "E")) (ELit (LString "INT_MIN")) (ELit (LString "INT_MAX")) (ELit (LString "CHAR_MIN")) (ELit (LString "CHAR_MAX")) (ELit (LString "INT_TO_FLOAT")) (ELit (LString "FLOAT_TO_INT")) (ELit (LString "ARRAY_LENGTH")) (ELit (LString "CHAR_CODE")) (ELit (LString "STRING_LENGTH")) (ELit (LString "STRING_BYTE_LENGTH")) (ELit (LString "ARRAY_GET_UNSAFE")) (ELit (LString "ARRAY_SET_UNSAFE")) (ELit (LString "ARRAY_MAKE_WITH")) (ELit (LString "U8_TRUNCATE")) (ELit (LString "U8_TO_INT")) (ELit (LString "U16_TRUNCATE")) (ELit (LString "U16_TO_INT")) (ELit (LString "U32_TRUNCATE")) (ELit (LString "U32_TO_INT")) (ELit (LString "I32_TRUNCATE")) (ELit (LString "I32_TO_INT")) (ELit (LString "U64_TRUNCATE")) (ELit (LString "U64_TO_INT")) (ELit (LString "U64_AND")) (ELit (LString "U64_OR")) (ELit (LString "U64_XOR")) (ELit (LString "U64_SHL")) (ELit (LString "U64_SHR")) (ELit (LString "U64_MUL_HIGH")) (ELit (LString "I64_FROM_BITS")) (ELit (LString "I64_TO_BITS")) (ELit (LString "SWITCH_HEADER")) (ELit (LString "LOAD_CAPTURE")) (ELit (LString "MAKE_DICT")) (ELit (LString "NULL_DICT")) (ELit (LString "DICT_SLOT")) (ELit (LString "APPEND_SEQUENCE")) (ELit (LString "WITH_FILE_READ")) (ELit (LString "WITH_FILE_WRITE")) (ELit (LString "TAIL_FILE_READ")) (ELit (LString "TAIL_FILE_WRITE")) (ELit (LString "WITH_EXEC")) (ELit (LString "TAIL_EXEC")) (ELit (LString "WITH_NET")) (ELit (LString "TAIL_NET")) (ELit (LString "LIST_BUILDER_NEW")) (ELit (LString "LIST_BUILDER_APPEND")) (ELit (LString "LIST_BUILDER_FINISH")) (ELit (LString "VARIANT_MISS")) (ELit (LString "SOME_PAYLOAD")))))
(DTypeSig true "opcodeImplemented" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "opcodeImplemented" ((PVar "ordinal")) (EMatch (EApp (EVar "opcodeAt") (EVar "ordinal")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "row") "name")) (EVar "runtimeOpcodeNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "opcodeAt" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "OpcodeRow"))))
(DFunDef false "opcodeAt" ((PVar "n")) (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "rowsByNumber")))
(DTypeSig true "opcodeNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "OpcodeRow"))))
(DFunDef false "opcodeNamed" ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "rowsByName")))
(DTypeSig false "validOperand" (TyFun (TyCon "OperandKind") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "validOperand" ((PCon "ValueKind") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EApp (EVar "length") (EVar "valueKinds")))))
(DFunDef false "validOperand" (PWild (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 4294967295)))))
(DTypeSig false "checkOperands" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit"))))))
(DFunDef false "checkOperands" ((PVar "at") (PVar "kinds") (PVar "values")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "i") (PCons (PVar "kind") (PVar "rest")) (PCons (PVar "value") (PVar "remaining"))) (EIf (EApp (EApp (EVar "validOperand") (EVar "kind")) (EVar "value")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "remaining")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandRange") (EVar "at")) (EVar "i")) (EVar "value"))))) (clause (PWild PWild PWild) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandCount") (EVar "at")) (EApp (EVar "length") (EVar "kinds"))) (EApp (EVar "length") (EVar "values"))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "kinds")) (EVar "values"))))
(DTypeSig false "instructionRow" (TyFun (TyCon "Int") (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "OpcodeRow")))))
(DFunDef false "instructionRow" ((PVar "at") (PCon "Instruction" (PVar "code") (PVar "operands"))) (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UnknownOpcode") (EVar "at")) (EVar "code")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkOperands") (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "r")))))))
(DTypeSig true "instructionSize" (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Int"))))
(DFunDef false "instructionSize" ((PVar "instruction")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (ELit (LInt 0))) (EVar "instruction"))) (ELam ((PVar "r")) (EApp (EVar "Ok") (EBinOp "+" (ELit (LInt 1)) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "length") (EFieldAccess (EVar "r") "operands"))))))))
(DTypeSig true "stackEffect" (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Flow")))))
(DFunDef false "stackEffect" ((PAs "instruction" (PCon "Instruction" PWild (PVar "operands")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (ELit (LInt 0))) (EVar "instruction"))) (ELam ((PVar "r")) (ELet false (PVar "consumed") (EMatch (EFieldAccess (EVar "r") "consumes") (arm (PCon "Fixed" (PVar "n")) () (EVar "n")) (arm (PCon "Counted" (PVar "index") (PVar "base")) () (EBinOp "+" (EVar "base") (EApp (EApp (EVar "$core.index") (EApp (EVar "A.fromList") (EVar "operands"))) (EVar "index"))))) (EApp (EVar "Ok") (ETuple (EVar "consumed") (EFieldAccess (EVar "r") "produces") (EFieldAccess (EVar "r") "flow")))))))
(DTypeSig false "writeInstructions" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit"))))))
(DFunDef false "writeInstructions" (PWild PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeInstructions" ((PVar "builder") (PVar "at") (PCons (PAs "instruction" (PCon "Instruction" (PVar "code") (PVar "operands"))) (PVar "rest"))) (EMatch (EApp (EApp (EVar "instructionRow") (EVar "at")) (EVar "instruction")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Ok" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "u8Truncate") (EVar "code"))) (EVar "builder"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "value")) (EApp (EApp (EVar "BB.emitU32LE") (EApp (EVar "u32Truncate") (EVar "value"))) (EVar "builder")))) (EVar "operands"))) (DoExpr (EApp (EApp (EApp (EVar "writeInstructions") (EVar "builder")) (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "length") (EFieldAccess (EVar "r") "operands"))))) (EVar "rest")))))))
(DTypeSig true "encodeInstructions" (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "B.Bytes"))))
(DFunDef false "encodeInstructions" ((PVar "instructions")) (ELet false (PVar "builder") (EApp (EVar "BB.new") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeInstructions") (EVar "builder")) (ELit (LInt 0))) (EVar "instructions"))) (ELam (PWild) (ELet false (PVar "encoded") (EApp (EVar "BB.buildBytes") (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeInstructions") (EVar "encoded"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "encoded")))))))))
(DTypeSig false "readOperands" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "readOperands" (PWild (PVar "at") (PList)) (EApp (EVar "Ok") (ETuple (EListLit) (EVar "at"))))
(DFunDef false "readOperands" ((PVar "bytes") (PVar "at") (PCons PWild (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "BP.leU32")) (EVar "bytes")) (EVar "at")) (EApp (EVar "B.length") (EVar "bytes"))) (arm (PCon "BP.BErr" PWild PWild) () (EApp (EVar "Err") (EApp (EVar "TruncatedOperand") (EVar "at")))) (arm (PCon "BP.BOk" (PVar "word") (PVar "next")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readOperands") (EVar "bytes")) (EVar "next")) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "values") (PVar "end")) () (EApp (EVar "Ok") (ETuple (EBinOp "::" (EApp (EVar "u32ToInt") (EVar "word")) (EVar "values")) (EVar "end"))))))))))
(DTypeSig false "readInstructions" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))))))))
(DFunDef false "readInstructions" ((PVar "bytes") (PVar "at") (PVar "acc")) (EIf (EBinOp "==" (EVar "at") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "u8ToInt") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "at")))) (DoExpr (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UnknownOpcode") (EVar "at")) (EVar "code")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readOperands") (EVar "bytes")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "r") "operands"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "operands") (PVar "next")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkOperands") (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EApp (EApp (EVar "readInstructions") (EVar "bytes")) (EVar "next")) (EBinOp "::" (ETuple (EVar "at") (EApp (EApp (EVar "Instruction") (EVar "code")) (EVar "operands"))) (EVar "acc")))))))))))))))
(DTypeSig false "checkTargets" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit")))))))
(DFunDef false "checkTargets" ((PVar "starts") (PVar "at") (PVar "kinds") (PVar "values")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "kind") (PVar "rest")) (PCons (PVar "value") (PVar "remaining"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "Target")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "value")) (EVar "starts")))) (EApp (EVar "Err") (EApp (EApp (EVar "InvalidTarget") (EVar "at")) (EVar "value"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "remaining")))) (clause ((PVar "remaining") (PVar "values")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandCount") (EVar "at")) (EApp (EVar "length") (EVar "remaining"))) (EApp (EVar "length") (EVar "values"))))))) (EApp (EApp (EVar "go") (EVar "kinds")) (EVar "values"))))
(DTypeSig false "checkStreamTargets" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit")))))
(DFunDef false "checkStreamTargets" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkStreamTargets" ((PVar "starts") (PCons (PTuple (PVar "at") (PAs "instruction" (PCon "Instruction" PWild (PVar "operands")))) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (EVar "at")) (EVar "instruction"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkTargets") (EVar "starts")) (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EApp (EVar "checkStreamTargets") (EVar "starts")) (EVar "rest")))))))
(DTypeSig true "decodeInstructions" (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyApp (TyCon "List") (TyCon "Instruction")))))
(DFunDef false "decodeInstructions" ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readInstructions") (EVar "bytes")) (ELit (LInt 0))) (EListLit))) (ELam ((PVar "positioned")) (ELet false (PVar "starts") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "at") PWild)) (ETuple (EVar "at") (ELit LUnit)))) (EVar "positioned"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkStreamTargets") (EVar "starts")) (EVar "positioned"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "positioned")))))))))
(DTypeSig true "renderOpcodeHeader" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "renderOpcodeHeader" ((PVar "objectVersion")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "/* Generated by compiler/entries/bc_isa_gen_main.mdk. */\n")) (ELit (LString "#ifndef MEDAKA_VM_OPCODES_H\n#define MEDAKA_VM_OPCODES_H\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_BC_ISA_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "isaVersion")))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_BCO_FORMAT_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "objectVersion")))) (ELit (LString "\n"))) (ELit (LString "enum mdk_bc_opcode {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ordinal")))) (ELit (LString ",\n"))))) (EVar "opcodeRows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_OPCODE_COUNT = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "opcodeRows"))))) (ELit (LString "\n};\n"))) (ELit (LString "enum mdk_bc_value_kind {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_KIND_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ",\n"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EVar "valueKinds")) false)) (EVar "valueKinds")))) (ELit (LString "};\n")) (ELit (LString "enum mdk_bc_flow { MDK_BC_FLOW_NEXT, MDK_BC_FLOW_JUMP, MDK_BC_FLOW_BRANCH, MDK_BC_FLOW_RETURN, MDK_BC_FLOW_TAIL, MDK_BC_FLOW_TRAP, MDK_BC_FLOW_DISPATCH };\n")) (ELit (LString "struct mdk_bc_shape { int operands, count_operand, pops, pushes, implemented; enum mdk_bc_flow flow; };\n")) (ELit (LString "static inline const struct mdk_bc_shape *mdk_bc_shape_at(unsigned opcode) {\n")) (ELit (LString "  static const struct mdk_bc_shape shapes[MDK_BC_OPCODE_COUNT] = {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "renderShape")) (EVar "opcodeRows"))) (ELit (LString "  };\n  return opcode < MDK_BC_OPCODE_COUNT ? &shapes[opcode] : 0;\n}\n#endif\n")))))
(DTypeSig false "flowName" (TyFun (TyCon "Flow") (TyCon "String")))
(DFunDef false "flowName" ((PCon "Next")) (ELit (LString "NEXT")))
(DFunDef false "flowName" ((PCon "Jump")) (ELit (LString "JUMP")))
(DFunDef false "flowName" ((PCon "Branch")) (ELit (LString "BRANCH")))
(DFunDef false "flowName" ((PCon "Return")) (ELit (LString "RETURN")))
(DFunDef false "flowName" ((PCon "Tail")) (ELit (LString "TAIL")))
(DFunDef false "flowName" ((PCon "Trap")) (ELit (LString "TRAP")))
(DFunDef false "flowName" ((PCon "Dispatch")) (ELit (LString "DISPATCH")))
(DTypeSig false "renderShape" (TyFun (TyCon "OpcodeRow") (TyCon "String")))
(DFunDef false "renderShape" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "operand") (PVar "fixed")) (EMatch (EFieldAccess (EVar "row") "consumes") (arm (PCon "Fixed" (PVar "count")) () (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "count"))) (arm (PCon "Counted" (PVar "index") (PVar "extra")) () (ETuple (EVar "index") (EVar "extra"))))) (DoLet false false (PVar "implemented") (EIf (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "row") "name")) (EVar "runtimeOpcodeNames")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    {")) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "row") "operands")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "operand"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "fixed"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "produces"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "implemented"))) (ELit (LString ", MDK_BC_FLOW_"))) (EApp (EVar "$core.display") (EApp (EVar "flowName") (EFieldAccess (EVar "row") "flow")))) (ELit (LString "},\n"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false) (mem "lookup" false))))
(DData Public "OperandKind" () ((variant "Slot" (ConPos)) (variant "Count" (ConPos)) (variant "Constant" (ConPos)) (variant "Function" (ConPos)) (variant "Global" (ConPos)) (variant "Extern" (ConPos)) (variant "Target" (ConPos)) (variant "Site" (ConPos)) (variant "Field" (ConPos)) (variant "ValueKind" (ConPos)) (variant "Capture" (ConPos)) (variant "Dictionary" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OperandKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Slot") (PCon "Slot")) () (EVar "True")) (arm (PTuple (PCon "Count") (PCon "Count")) () (EVar "True")) (arm (PTuple (PCon "Constant") (PCon "Constant")) () (EVar "True")) (arm (PTuple (PCon "Function") (PCon "Function")) () (EVar "True")) (arm (PTuple (PCon "Global") (PCon "Global")) () (EVar "True")) (arm (PTuple (PCon "Extern") (PCon "Extern")) () (EVar "True")) (arm (PTuple (PCon "Target") (PCon "Target")) () (EVar "True")) (arm (PTuple (PCon "Site") (PCon "Site")) () (EVar "True")) (arm (PTuple (PCon "Field") (PCon "Field")) () (EVar "True")) (arm (PTuple (PCon "ValueKind") (PCon "ValueKind")) () (EVar "True")) (arm (PTuple (PCon "Capture") (PCon "Capture")) () (EVar "True")) (arm (PTuple (PCon "Dictionary") (PCon "Dictionary")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OperandKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Slot") () (ELit (LString "Slot"))) (arm (PCon "Count") () (ELit (LString "Count"))) (arm (PCon "Constant") () (ELit (LString "Constant"))) (arm (PCon "Function") () (ELit (LString "Function"))) (arm (PCon "Global") () (ELit (LString "Global"))) (arm (PCon "Extern") () (ELit (LString "Extern"))) (arm (PCon "Target") () (ELit (LString "Target"))) (arm (PCon "Site") () (ELit (LString "Site"))) (arm (PCon "Field") () (ELit (LString "Field"))) (arm (PCon "ValueKind") () (ELit (LString "ValueKind"))) (arm (PCon "Capture") () (ELit (LString "Capture"))) (arm (PCon "Dictionary") () (ELit (LString "Dictionary")))))))
(DData Public "StackUse" () ((variant "Fixed" (ConPos (TyCon "Int"))) (variant "Counted" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "StackUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Fixed" (PVar "$der$a0")) (PCon "Fixed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Counted" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Counted" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "StackUse")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Fixed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Fixed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Counted" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Counted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Flow" () ((variant "Next" (ConPos)) (variant "Jump" (ConPos)) (variant "Branch" (ConPos)) (variant "Return" (ConPos)) (variant "Tail" (ConPos)) (variant "Trap" (ConPos)) (variant "Dispatch" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Flow")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Next") (PCon "Next")) () (EVar "True")) (arm (PTuple (PCon "Jump") (PCon "Jump")) () (EVar "True")) (arm (PTuple (PCon "Branch") (PCon "Branch")) () (EVar "True")) (arm (PTuple (PCon "Return") (PCon "Return")) () (EVar "True")) (arm (PTuple (PCon "Tail") (PCon "Tail")) () (EVar "True")) (arm (PTuple (PCon "Trap") (PCon "Trap")) () (EVar "True")) (arm (PTuple (PCon "Dispatch") (PCon "Dispatch")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Flow")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Next") () (ELit (LString "Next"))) (arm (PCon "Jump") () (ELit (LString "Jump"))) (arm (PCon "Branch") () (ELit (LString "Branch"))) (arm (PCon "Return") () (ELit (LString "Return"))) (arm (PCon "Tail") () (ELit (LString "Tail"))) (arm (PCon "Trap") () (ELit (LString "Trap"))) (arm (PCon "Dispatch") () (ELit (LString "Dispatch")))))))
(DData Public "OpcodeRow" () ((variant "OpcodeRow" (ConNamed (field "ordinal" (TyCon "Int")) (field "name" (TyCon "String")) (field "operands" (TyApp (TyCon "List") (TyCon "OperandKind"))) (field "consumes" (TyCon "StackUse")) (field "produces" (TyCon "Int")) (field "flow" (TyCon "Flow")) (field "inlineExtern" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "Instruction" () ((variant "Instruction" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Instruction")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instruction" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Instruction" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Instruction")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Instruction" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Instruction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "DecodeFault" () ((variant "UnknownOpcode" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "OperandCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "OperandRange" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "TruncatedOperand" (ConPos (TyCon "Int"))) (variant "InvalidTarget" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "DecodeFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) (PCon "UnknownOpcode" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "OperandCount" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "OperandRange" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "TruncatedOperand" (PVar "$der$a0")) (PCon "TruncatedOperand" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InvalidTarget" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DecodeFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UnknownOpcode ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandCount ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandRange ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "TruncatedOperand" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TruncatedOperand ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidTarget ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "DecodeFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "UnknownOpcode" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "UnknownOpcode ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1"))))) (arm (PCon "OperandCount" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandCount ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "OperandRange" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OperandRange ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a2"))))) (arm (PCon "TruncatedOperand" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TruncatedOperand ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0"))))) (arm (PCon "InvalidTarget" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidTarget ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig true "isaVersion" (TyCon "Int"))
(DFunDef false "isaVersion" () (ELit (LInt 11)))
(DTypeSig true "valueKinds" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "valueKinds" () (EListLit (ELit (LString "INT")) (ELit (LString "FLOAT")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "U64")) (ELit (LString "I32")) (ELit (LString "I64")) (ELit (LString "CHAR")) (ELit (LString "BOOL")) (ELit (LString "STRING")) (ELit (LString "UNIT"))))
(DTypeSig false "row" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyCon "StackUse") (TyFun (TyCon "Int") (TyFun (TyCon "Flow") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "OpcodeRow")))))))))
(DFunDef false "row" ((PVar "ordinal") (PVar "name") (PVar "operands") (PVar "consumes") (PVar "produces") (PVar "flow") (PVar "inlineExtern")) (ERecordCreate "OpcodeRow" ((fa "ordinal" (EVar "ordinal")) (fa "name" (EVar "name")) (fa "operands" (EVar "operands")) (fa "consumes" (EVar "consumes")) (fa "produces" (EVar "produces")) (fa "flow" (EVar "flow")) (fa "inlineExtern" (EVar "inlineExtern")))))
(DTypeSig true "inlineAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "inlineAliases" () (EListLit (ETuple (ELit (LString "$setRef")) (ELit (LString "setRef")))))
(DTypeSig true "inlineOwner" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inlineOwner" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "inlineAliases"))))
(DTypeSig true "opcodeRows" (TyApp (TyCon "List") (TyCon "OpcodeRow")))
(DFunDef false "opcodeRows" () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 0))) (ELit (LString "CONST"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 1))) (ELit (LString "LOAD_SLOT"))) (EListLit (EVar "Slot"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 2))) (ELit (LString "STORE_SLOT"))) (EListLit (EVar "Slot"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 3))) (ELit (LString "DROP"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 4))) (ELit (LString "DUP"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 2))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 5))) (ELit (LString "GLOBAL_GET"))) (EListLit (EVar "Global"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 6))) (ELit (LString "GLOBAL_INIT"))) (EListLit (EVar "Global"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 7))) (ELit (LString "CLOSURE"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 8))) (ELit (LString "CELL_NEW"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 9))) (ELit (LString "CELL_GET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 10))) (ELit (LString "CELL_SET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 11))) (ELit (LString "CONSTRUCTOR"))) (EListLit (EVar "Constant") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 12))) (ELit (LString "TUPLE"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 13))) (ELit (LString "CONS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 14))) (ELit (LString "NIL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 15))) (ELit (LString "ARRAY"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 16))) (ELit (LString "FIELD_GET"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 17))) (ELit (LString "FIELD_UPDATE"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 18))) (ELit (LString "VARIANT_CHECK"))) (EListLit (EVar "Constant") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 19))) (ELit (LString "JUMP"))) (EListLit (EVar "Target"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Jump")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 20))) (ELit (LString "BRANCH_FALSE"))) (EListLit (EVar "Target"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Branch")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 21))) (ELit (LString "TEST_TAG"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 22))) (ELit (LString "TEST_LITERAL"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 23))) (ELit (LString "TEST_TUPLE"))) (EListLit (EVar "Count"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 24))) (ELit (LString "TEST_CONS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 25))) (ELit (LString "TEST_NIL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 26))) (ELit (LString "TEST_UNIT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 27))) (ELit (LString "MATCH_FAIL"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 28))) (ELit (LString "LET_REFUTED"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 29))) (ELit (LString "CALL_EXACT"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 30))) (ELit (LString "CALL_PARTIAL"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 31))) (ELit (LString "CALL_OVER"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 32))) (ELit (LString "CALL_DYNAMIC"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 33))) (ELit (LString "TAIL_EXACT"))) (EListLit (EVar "Function") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 34))) (ELit (LString "TAIL_DYNAMIC"))) (EListLit (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 35))) (ELit (LString "RETURN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Return")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 36))) (ELit (LString "EXTERN_CALL"))) (EListLit (EVar "Extern") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 37))) (ELit (LString "ADD"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 38))) (ELit (LString "ADD_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 39))) (ELit (LString "SUB"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 40))) (ELit (LString "SUB_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 41))) (ELit (LString "MUL"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 42))) (ELit (LString "MUL_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 43))) (ELit (LString "DIV"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 44))) (ELit (LString "DIV_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 45))) (ELit (LString "REM"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 46))) (ELit (LString "REM_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 47))) (ELit (LString "EQ"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 48))) (ELit (LString "NE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 49))) (ELit (LString "LT"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 50))) (ELit (LString "LE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 51))) (ELit (LString "GT"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 52))) (ELit (LString "GE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 53))) (ELit (LString "NEGATE"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 54))) (ELit (LString "NEGATE_CHECKED"))) (EListLit (EVar "ValueKind") (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 55))) (ELit (LString "NOT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 56))) (ELit (LString "APPEND"))) (EListLit (EVar "ValueKind"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 57))) (ELit (LString "REF"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "Ref")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 58))) (ELit (LString "SET_REF"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "setRef")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 59))) (ELit (LString "FALLTHROUGH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Trap")) (EApp (EVar "Some") (ELit (LString "$fallthrough")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 60))) (ELit (LString "SOCKET_FD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "socketFd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 61))) (ELit (LString "LISTEN_SOCKET_FD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "listenSocketFd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 62))) (ELit (LString "PI"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "pi")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 63))) (ELit (LString "E"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "e")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 64))) (ELit (LString "INT_MIN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intMinBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 65))) (ELit (LString "INT_MAX"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intMaxBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 66))) (ELit (LString "CHAR_MIN"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charMinBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 67))) (ELit (LString "CHAR_MAX"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charMaxBound")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 68))) (ELit (LString "INT_TO_FLOAT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "intToFloat")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 69))) (ELit (LString "FLOAT_TO_INT"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "floatToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 70))) (ELit (LString "ARRAY_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 71))) (ELit (LString "CHAR_CODE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "charCode")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 72))) (ELit (LString "STRING_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "stringLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 73))) (ELit (LString "STRING_BYTE_LENGTH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "stringByteLength")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 74))) (ELit (LString "ARRAY_GET_UNSAFE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayGetUnsafe")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 75))) (ELit (LString "ARRAY_SET_UNSAFE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 3)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arraySetUnsafe")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 76))) (ELit (LString "ARRAY_MAKE_WITH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "arrayMakeWith")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 77))) (ELit (LString "U8_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u8Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 78))) (ELit (LString "U8_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u8ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 79))) (ELit (LString "U16_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u16Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 80))) (ELit (LString "U16_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u16ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 81))) (ELit (LString "U32_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u32Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 82))) (ELit (LString "U32_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u32ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 83))) (ELit (LString "I32_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i32Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 84))) (ELit (LString "I32_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i32ToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 85))) (ELit (LString "U64_TRUNCATE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64Truncate")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 86))) (ELit (LString "U64_TO_INT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64TruncateToInt")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 87))) (ELit (LString "U64_AND"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitAnd")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 88))) (ELit (LString "U64_OR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitOr")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 89))) (ELit (LString "U64_XOR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64BitXor")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 90))) (ELit (LString "U64_SHL"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64ShiftLeft")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 91))) (ELit (LString "U64_SHR"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64ShiftRight")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 92))) (ELit (LString "U64_MUL_HIGH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "u64MulHigh")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 93))) (ELit (LString "I64_FROM_BITS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i64FromBits")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 94))) (ELit (LString "I64_TO_BITS"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EApp (EVar "Some") (ELit (LString "i64ToBits")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 95))) (ELit (LString "SWITCH_HEADER"))) (EListLit (EVar "Constant"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Dispatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 96))) (ELit (LString "LOAD_CAPTURE"))) (EListLit (EVar "Capture"))) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 97))) (ELit (LString "MAKE_DICT"))) (EListLit (EVar "Dictionary") (EVar "Count"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 98))) (ELit (LString "NULL_DICT"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 99))) (ELit (LString "DICT_SLOT"))) (EListLit (EVar "Field"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 100))) (ELit (LString "APPEND_SEQUENCE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 101))) (ELit (LString "WITH_FILE_READ"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 102))) (ELit (LString "WITH_FILE_WRITE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 103))) (ELit (LString "TAIL_FILE_READ"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 104))) (ELit (LString "TAIL_FILE_WRITE"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 105))) (ELit (LString "LIST_BUILDER_NEW"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 106))) (ELit (LString "LIST_BUILDER_APPEND"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 107))) (ELit (LString "LIST_BUILDER_FINISH"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 108))) (ELit (LString "VARIANT_MISS"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Trap")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 109))) (ELit (LString "CALL_DYNAMIC_AT"))) (EListLit (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 110))) (ELit (LString "TAIL_DYNAMIC_AT"))) (EListLit (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 0))) (ELit (LInt 1)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 111))) (ELit (LString "CALL_EXACT_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 112))) (ELit (LString "TAIL_EXACT_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 113))) (ELit (LString "CALL_OVER_AT"))) (EListLit (EVar "Function") (EVar "Count") (EVar "Site"))) (EApp (EApp (EVar "Counted") (ELit (LInt 1))) (ELit (LInt 0)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 114))) (ELit (LString "ARRAY_INDEX"))) (EListLit (EVar "Site"))) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 115))) (ELit (LString "WITH_EXEC"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 116))) (ELit (LString "TAIL_EXEC"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 117))) (ELit (LString "WITH_NET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 118))) (ELit (LString "TAIL_NET"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 2)))) (ELit (LInt 0))) (EVar "Tail")) (EVar "None")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "row") (ELit (LInt 119))) (ELit (LString "SOME_PAYLOAD"))) (EListLit)) (EApp (EVar "Fixed") (ELit (LInt 1)))) (ELit (LInt 1))) (EVar "Next")) (EVar "None"))))
(DTypeSig false "representationPairs" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "representationPairs" () (EApp (EVar "M.fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "names") (PVar "kinds"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (ETuple (EVar "name") (EVar "kind")) (ELit LUnit)))) (EVar "kinds")))) (EVar "names")))) (EListLit (ETuple (EListLit (ELit (LString "ADD")) (ELit (LString "SUB")) (ELit (LString "MUL")) (ELit (LString "DIV")) (ELit (LString "REM")) (ELit (LString "NEGATE"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 8)) false)) (ETuple (EListLit (ELit (LString "ADD_CHECKED")) (ELit (LString "SUB_CHECKED")) (ELit (LString "MUL_CHECKED")) (ELit (LString "DIV_CHECKED")) (ELit (LString "REM_CHECKED")) (ELit (LString "NEGATE_CHECKED"))) (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)))) (ETuple (EListLit (ELit (LString "EQ")) (ELit (LString "NE")) (ELit (LString "LT")) (ELit (LString "LE")) (ELit (LString "GT")) (ELit (LString "GE"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) false)) (ETuple (EListLit (ELit (LString "APPEND"))) (EListLit (ELit (LInt 10))))))))
(DTypeSig true "representationAllowed" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "representationAllowed" ((PVar "name") (PVar "kind")) (EApp (EApp (EVar "M.has") (ETuple (EVar "name") (EVar "kind"))) (EVar "representationPairs")))
(DTypeSig false "rowsByNumber" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "OpcodeRow")))
(DFunDef false "rowsByNumber" () (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "ordinal") (EVar "r")))) (EVar "opcodeRows"))))
(DTypeSig false "rowsByName" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "OpcodeRow")))
(DFunDef false "rowsByName" () (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "name") (EVar "r")))) (EVar "opcodeRows"))))
(DTypeSig false "runtimeOpcodeNames" (TyApp (TyCon "S.Set") (TyCon "String")))
(DFunDef false "runtimeOpcodeNames" () (EApp (EVar "S.fromList") (EListLit (ELit (LString "CONST")) (ELit (LString "LOAD_SLOT")) (ELit (LString "STORE_SLOT")) (ELit (LString "DROP")) (ELit (LString "DUP")) (ELit (LString "GLOBAL_GET")) (ELit (LString "GLOBAL_INIT")) (ELit (LString "CLOSURE")) (ELit (LString "CELL_NEW")) (ELit (LString "CELL_GET")) (ELit (LString "CELL_SET")) (ELit (LString "CONSTRUCTOR")) (ELit (LString "TUPLE")) (ELit (LString "CONS")) (ELit (LString "NIL")) (ELit (LString "ARRAY")) (ELit (LString "FIELD_GET")) (ELit (LString "VARIANT_CHECK")) (ELit (LString "JUMP")) (ELit (LString "BRANCH_FALSE")) (ELit (LString "TEST_TAG")) (ELit (LString "TEST_LITERAL")) (ELit (LString "TEST_TUPLE")) (ELit (LString "TEST_CONS")) (ELit (LString "TEST_NIL")) (ELit (LString "TEST_UNIT")) (ELit (LString "MATCH_FAIL")) (ELit (LString "LET_REFUTED")) (ELit (LString "CALL_EXACT")) (ELit (LString "CALL_PARTIAL")) (ELit (LString "CALL_OVER")) (ELit (LString "CALL_DYNAMIC")) (ELit (LString "CALL_DYNAMIC_AT")) (ELit (LString "TAIL_DYNAMIC_AT")) (ELit (LString "CALL_EXACT_AT")) (ELit (LString "TAIL_EXACT_AT")) (ELit (LString "CALL_OVER_AT")) (ELit (LString "ARRAY_INDEX")) (ELit (LString "TAIL_EXACT")) (ELit (LString "TAIL_DYNAMIC")) (ELit (LString "RETURN")) (ELit (LString "EXTERN_CALL")) (ELit (LString "ADD")) (ELit (LString "ADD_CHECKED")) (ELit (LString "SUB")) (ELit (LString "SUB_CHECKED")) (ELit (LString "MUL")) (ELit (LString "MUL_CHECKED")) (ELit (LString "DIV")) (ELit (LString "DIV_CHECKED")) (ELit (LString "REM")) (ELit (LString "REM_CHECKED")) (ELit (LString "EQ")) (ELit (LString "NE")) (ELit (LString "LT")) (ELit (LString "LE")) (ELit (LString "GT")) (ELit (LString "GE")) (ELit (LString "NEGATE")) (ELit (LString "NEGATE_CHECKED")) (ELit (LString "NOT")) (ELit (LString "APPEND")) (ELit (LString "REF")) (ELit (LString "SET_REF")) (ELit (LString "PI")) (ELit (LString "E")) (ELit (LString "INT_MIN")) (ELit (LString "INT_MAX")) (ELit (LString "CHAR_MIN")) (ELit (LString "CHAR_MAX")) (ELit (LString "INT_TO_FLOAT")) (ELit (LString "FLOAT_TO_INT")) (ELit (LString "ARRAY_LENGTH")) (ELit (LString "CHAR_CODE")) (ELit (LString "STRING_LENGTH")) (ELit (LString "STRING_BYTE_LENGTH")) (ELit (LString "ARRAY_GET_UNSAFE")) (ELit (LString "ARRAY_SET_UNSAFE")) (ELit (LString "ARRAY_MAKE_WITH")) (ELit (LString "U8_TRUNCATE")) (ELit (LString "U8_TO_INT")) (ELit (LString "U16_TRUNCATE")) (ELit (LString "U16_TO_INT")) (ELit (LString "U32_TRUNCATE")) (ELit (LString "U32_TO_INT")) (ELit (LString "I32_TRUNCATE")) (ELit (LString "I32_TO_INT")) (ELit (LString "U64_TRUNCATE")) (ELit (LString "U64_TO_INT")) (ELit (LString "U64_AND")) (ELit (LString "U64_OR")) (ELit (LString "U64_XOR")) (ELit (LString "U64_SHL")) (ELit (LString "U64_SHR")) (ELit (LString "U64_MUL_HIGH")) (ELit (LString "I64_FROM_BITS")) (ELit (LString "I64_TO_BITS")) (ELit (LString "SWITCH_HEADER")) (ELit (LString "LOAD_CAPTURE")) (ELit (LString "MAKE_DICT")) (ELit (LString "NULL_DICT")) (ELit (LString "DICT_SLOT")) (ELit (LString "APPEND_SEQUENCE")) (ELit (LString "WITH_FILE_READ")) (ELit (LString "WITH_FILE_WRITE")) (ELit (LString "TAIL_FILE_READ")) (ELit (LString "TAIL_FILE_WRITE")) (ELit (LString "WITH_EXEC")) (ELit (LString "TAIL_EXEC")) (ELit (LString "WITH_NET")) (ELit (LString "TAIL_NET")) (ELit (LString "LIST_BUILDER_NEW")) (ELit (LString "LIST_BUILDER_APPEND")) (ELit (LString "LIST_BUILDER_FINISH")) (ELit (LString "VARIANT_MISS")) (ELit (LString "SOME_PAYLOAD")))))
(DTypeSig true "opcodeImplemented" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "opcodeImplemented" ((PVar "ordinal")) (EMatch (EApp (EVar "opcodeAt") (EVar "ordinal")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "row") "name")) (EVar "runtimeOpcodeNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "opcodeAt" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "OpcodeRow"))))
(DFunDef false "opcodeAt" ((PVar "n")) (EApp (EApp (EVar "M.get") (EVar "n")) (EVar "rowsByNumber")))
(DTypeSig true "opcodeNamed" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "OpcodeRow"))))
(DFunDef false "opcodeNamed" ((PVar "name")) (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "rowsByName")))
(DTypeSig false "validOperand" (TyFun (TyCon "OperandKind") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "validOperand" ((PCon "ValueKind") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (EApp (EMethodRef "length") (EVar "valueKinds")))))
(DFunDef false "validOperand" (PWild (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 4294967295)))))
(DTypeSig false "checkOperands" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit"))))))
(DFunDef false "checkOperands" ((PVar "at") (PVar "kinds") (PVar "values")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "i") (PCons (PVar "kind") (PVar "rest")) (PCons (PVar "value") (PVar "remaining"))) (EIf (EApp (EApp (EVar "validOperand") (EVar "kind")) (EVar "value")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "remaining")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandRange") (EVar "at")) (EVar "i")) (EVar "value"))))) (clause (PWild PWild PWild) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandCount") (EVar "at")) (EApp (EMethodRef "length") (EVar "kinds"))) (EApp (EMethodRef "length") (EVar "values"))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "kinds")) (EVar "values"))))
(DTypeSig false "instructionRow" (TyFun (TyCon "Int") (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "OpcodeRow")))))
(DFunDef false "instructionRow" ((PVar "at") (PCon "Instruction" (PVar "code") (PVar "operands"))) (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UnknownOpcode") (EVar "at")) (EVar "code")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkOperands") (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "r")))))))
(DTypeSig true "instructionSize" (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Int"))))
(DFunDef false "instructionSize" ((PVar "instruction")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (ELit (LInt 0))) (EVar "instruction"))) (ELam ((PVar "r")) (EApp (EVar "Ok") (EBinOp "+" (ELit (LInt 1)) (EBinOp "*" (ELit (LInt 4)) (EApp (EMethodRef "length") (EFieldAccess (EVar "r") "operands"))))))))
(DTypeSig true "stackEffect" (TyFun (TyCon "Instruction") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Flow")))))
(DFunDef false "stackEffect" ((PAs "instruction" (PCon "Instruction" PWild (PVar "operands")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (ELit (LInt 0))) (EVar "instruction"))) (ELam ((PVar "r")) (ELet false (PVar "consumed") (EMatch (EFieldAccess (EVar "r") "consumes") (arm (PCon "Fixed" (PVar "n")) () (EVar "n")) (arm (PCon "Counted" (PVar "index") (PVar "base")) () (EBinOp "+" (EVar "base") (EApp (EApp (EVar "$core.index") (EApp (EVar "A.fromList") (EVar "operands"))) (EMethodRef "index"))))) (EApp (EVar "Ok") (ETuple (EVar "consumed") (EFieldAccess (EVar "r") "produces") (EFieldAccess (EVar "r") "flow")))))))
(DTypeSig false "writeInstructions" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit"))))))
(DFunDef false "writeInstructions" (PWild PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeInstructions" ((PVar "builder") (PVar "at") (PCons (PAs "instruction" (PCon "Instruction" (PVar "code") (PVar "operands"))) (PVar "rest"))) (EMatch (EApp (EApp (EVar "instructionRow") (EVar "at")) (EVar "instruction")) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EVar "fault"))) (arm (PCon "Ok" (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "u8Truncate") (EVar "code"))) (EVar "builder"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "value")) (EApp (EApp (EVar "BB.emitU32LE") (EApp (EVar "u32Truncate") (EVar "value"))) (EVar "builder")))) (EVar "operands"))) (DoExpr (EApp (EApp (EApp (EVar "writeInstructions") (EVar "builder")) (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EMethodRef "length") (EFieldAccess (EVar "r") "operands"))))) (EVar "rest")))))))
(DTypeSig true "encodeInstructions" (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "B.Bytes"))))
(DFunDef false "encodeInstructions" ((PVar "instructions")) (ELet false (PVar "builder") (EApp (EVar "BB.new") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeInstructions") (EVar "builder")) (ELit (LInt 0))) (EVar "instructions"))) (ELam (PWild) (ELet false (PVar "encoded") (EApp (EVar "BB.buildBytes") (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeInstructions") (EVar "encoded"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "encoded")))))))))
(DTypeSig false "readOperands" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "readOperands" (PWild (PVar "at") (PList)) (EApp (EVar "Ok") (ETuple (EListLit) (EVar "at"))))
(DFunDef false "readOperands" ((PVar "bytes") (PVar "at") (PCons PWild (PVar "rest"))) (EMatch (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "BP.leU32")) (EVar "bytes")) (EVar "at")) (EApp (EVar "B.length") (EVar "bytes"))) (arm (PCon "BP.BErr" PWild PWild) () (EApp (EVar "Err") (EApp (EVar "TruncatedOperand") (EVar "at")))) (arm (PCon "BP.BOk" (PVar "word") (PVar "next")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readOperands") (EVar "bytes")) (EVar "next")) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "values") (PVar "end")) () (EApp (EVar "Ok") (ETuple (EBinOp "::" (EApp (EVar "u32ToInt") (EVar "word")) (EVar "values")) (EVar "end"))))))))))
(DTypeSig false "readInstructions" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))))))))
(DFunDef false "readInstructions" ((PVar "bytes") (PVar "at") (PVar "acc")) (EIf (EBinOp "==" (EVar "at") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc"))) (EBlock (DoLet false false (PVar "code") (EApp (EVar "u8ToInt") (EApp (EApp (EVar "$core.index") (EVar "bytes")) (EVar "at")))) (DoExpr (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UnknownOpcode") (EVar "at")) (EVar "code")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readOperands") (EVar "bytes")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EFieldAccess (EVar "r") "operands"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "operands") (PVar "next")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "checkOperands") (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EApp (EApp (EVar "readInstructions") (EVar "bytes")) (EVar "next")) (EBinOp "::" (ETuple (EVar "at") (EApp (EApp (EVar "Instruction") (EVar "code")) (EVar "operands"))) (EVar "acc")))))))))))))))
(DTypeSig false "checkTargets" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit")))))))
(DFunDef false "checkTargets" ((PVar "starts") (PVar "at") (PVar "kinds") (PVar "values")) (ELetGroup ((lgb "go" (clause ((PList) (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "kind") (PVar "rest")) (PCons (PVar "value") (PVar "remaining"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "Target")) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "value")) (EVar "starts")))) (EApp (EVar "Err") (EApp (EApp (EVar "InvalidTarget") (EVar "at")) (EVar "value"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "remaining")))) (clause ((PVar "remaining") (PVar "values")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "OperandCount") (EVar "at")) (EApp (EMethodRef "length") (EVar "remaining"))) (EApp (EMethodRef "length") (EVar "values"))))))) (EApp (EApp (EVar "go") (EVar "kinds")) (EVar "values"))))
(DTypeSig false "checkStreamTargets" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Instruction"))) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyCon "Unit")))))
(DFunDef false "checkStreamTargets" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkStreamTargets" ((PVar "starts") (PCons (PTuple (PVar "at") (PAs "instruction" (PCon "Instruction" PWild (PVar "operands")))) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "instructionRow") (EVar "at")) (EVar "instruction"))) (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkTargets") (EVar "starts")) (EVar "at")) (EFieldAccess (EVar "r") "operands")) (EVar "operands"))) (ELam (PWild) (EApp (EApp (EVar "checkStreamTargets") (EVar "starts")) (EVar "rest")))))))
(DTypeSig true "decodeInstructions" (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeFault")) (TyApp (TyCon "List") (TyCon "Instruction")))))
(DFunDef false "decodeInstructions" ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readInstructions") (EVar "bytes")) (ELit (LInt 0))) (EListLit))) (ELam ((PVar "positioned")) (ELet false (PVar "starts") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "at") PWild)) (ETuple (EVar "at") (ELit LUnit)))) (EVar "positioned"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkStreamTargets") (EVar "starts")) (EVar "positioned"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "positioned")))))))))
(DTypeSig true "renderOpcodeHeader" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "renderOpcodeHeader" ((PVar "objectVersion")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "/* Generated by compiler/entries/bc_isa_gen_main.mdk. */\n")) (ELit (LString "#ifndef MEDAKA_VM_OPCODES_H\n#define MEDAKA_VM_OPCODES_H\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_BC_ISA_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "isaVersion")))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_BCO_FORMAT_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "objectVersion")))) (ELit (LString "\n"))) (ELit (LString "enum mdk_bc_opcode {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "ordinal")))) (ELit (LString ",\n"))))) (EVar "opcodeRows"))) (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_OPCODE_COUNT = ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "opcodeRows"))))) (ELit (LString "\n};\n"))) (ELit (LString "enum mdk_bc_value_kind {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  MDK_BC_KIND_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ",\n"))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "valueKinds")) false)) (EVar "valueKinds")))) (ELit (LString "};\n")) (ELit (LString "enum mdk_bc_flow { MDK_BC_FLOW_NEXT, MDK_BC_FLOW_JUMP, MDK_BC_FLOW_BRANCH, MDK_BC_FLOW_RETURN, MDK_BC_FLOW_TAIL, MDK_BC_FLOW_TRAP, MDK_BC_FLOW_DISPATCH };\n")) (ELit (LString "struct mdk_bc_shape { int operands, count_operand, pops, pushes, implemented; enum mdk_bc_flow flow; };\n")) (ELit (LString "static inline const struct mdk_bc_shape *mdk_bc_shape_at(unsigned opcode) {\n")) (ELit (LString "  static const struct mdk_bc_shape shapes[MDK_BC_OPCODE_COUNT] = {\n")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "renderShape")) (EVar "opcodeRows"))) (ELit (LString "  };\n  return opcode < MDK_BC_OPCODE_COUNT ? &shapes[opcode] : 0;\n}\n#endif\n")))))
(DTypeSig false "flowName" (TyFun (TyCon "Flow") (TyCon "String")))
(DFunDef false "flowName" ((PCon "Next")) (ELit (LString "NEXT")))
(DFunDef false "flowName" ((PCon "Jump")) (ELit (LString "JUMP")))
(DFunDef false "flowName" ((PCon "Branch")) (ELit (LString "BRANCH")))
(DFunDef false "flowName" ((PCon "Return")) (ELit (LString "RETURN")))
(DFunDef false "flowName" ((PCon "Tail")) (ELit (LString "TAIL")))
(DFunDef false "flowName" ((PCon "Trap")) (ELit (LString "TRAP")))
(DFunDef false "flowName" ((PCon "Dispatch")) (ELit (LString "DISPATCH")))
(DTypeSig false "renderShape" (TyFun (TyCon "OpcodeRow") (TyCon "String")))
(DFunDef false "renderShape" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "operand") (PVar "fixed")) (EMatch (EFieldAccess (EVar "row") "consumes") (arm (PCon "Fixed" (PVar "count")) () (ETuple (EUnOp "-" (ELit (LInt 1))) (EDictApp "count"))) (arm (PCon "Counted" (PVar "index") (PVar "extra")) () (ETuple (EMethodRef "index") (EVar "extra"))))) (DoLet false false (PVar "implemented") (EIf (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "row") "name")) (EVar "runtimeOpcodeNames")) (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    {")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "row") "operands")))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "operand"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "fixed"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "produces"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "implemented"))) (ELit (LString ", MDK_BC_FLOW_"))) (EApp (EVar "$core.display") (EApp (EVar "flowName") (EFieldAccess (EVar "row") "flow")))) (ELit (LString "},\n"))))))
