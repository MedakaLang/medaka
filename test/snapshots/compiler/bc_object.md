# META
source_lines=557
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import byte_builder as BB
import byte_parser as BP
import list.{reverse}

-- Numeric payloads are source-value bits, never tagged runtime words. Float
-- payloads retain NaN payloads and signed zero; signed integers use two's complement.
public export data NumberKind =
  | IntBits
  | FloatBits
  | U8Bits
  | U16Bits
  | U32Bits
  | U64Bits
  | I32Bits
  | I64Bits
  deriving (Eq, Debug)

public export data SwitchArm = SwitchArm Int Int deriving (Eq, Debug)
public export data Constant =
  | NumberConstant NumberKind U64
  | TextConstant String
  | CharConstant Int
  | BoolConstant Bool
  | UnitConstant
  | ConstructorConstant Int
  | SwitchConstant (List SwitchArm) Int
  deriving (Eq, Debug)

-- Indices name this object's tables. Symbolic identities survive serialization;
-- the linker supplies addresses, constructor headers and dictionary witnesses.
public export data Reference =
  | BytecodeFunction Int
  | NativeFunction String String Int
  | RuntimeExtern String
  | TypeReference String String
  | TypeDefinition String String Int
  | ConstructorReference Int String Int Int
  | DictionaryReference String String Int Int Int
  | GlobalDefinition String
  | GlobalImport String String
  | DictionaryDefinition String String (List Int) (List Int) (List Int)
  | DictionaryTemplate String String (List Int) Int Int
  deriving (Eq, Debug)

public export data SourceSite =
  | NoSourceSite
  | SourceSite String Int Int Int Int
  deriving (Eq, Debug)
-- A file of the program's site table: the id a native trap's packed site names
-- it by, and its path.
public export data SiteFile = SiteFile Int String deriving (Eq, Debug)

public export data FunctionCode = FunctionCode {
  name : String,
  argumentCount : Int,
  slotCount : Int,
  captureCount : Int,
  code : B.Bytes,
} deriving (Eq, Debug)

public export data BytecodeObject = BytecodeObject {
  isaVersion : Int,
  nativeAbiVersion : Int,
  moduleName : String,
  package : Option String,
  needs : List String,
  -- Meaningful only when the object names a package, which it is loaded
  -- against: the files the program's native traps name, joined to the binary's
  -- own table at load time. Empty for a closed object, whose sites carry paths.
  siteFiles : List SiteFile,
  constants : List Constant,
  references : List Reference,
  functions : List FunctionCode,
  sites : List SourceSite,
  initializer : Option Int,
} deriving (Eq, Debug)

public export data ObjectFault =
  ObjectFault Int String
  deriving (Eq, Debug, Display)

export
formatVersion : Int
formatVersion = 7

numberTag : NumberKind -> Int
numberTag IntBits = 0
numberTag FloatBits = 1
numberTag U8Bits = 2
numberTag U16Bits = 3
numberTag U32Bits = 4
numberTag U64Bits = 5
numberTag I32Bits = 6
numberTag I64Bits = 7

readNumberKind : BP.ByteParser NumberKind
readNumberKind = defer
  tag <- BP.anyByte
  match u8ToInt tag
    0 => deferPure IntBits
    1 => deferPure FloatBits
    2 => deferPure U8Bits
    3 => deferPure U16Bits
    4 => deferPure U32Bits
    5 => deferPure U64Bits
    6 => deferPure I32Bits
    7 => deferPure I64Bits
    _ => BP.failWith "unknown numeric kind"

readWord : BP.ByteParser Int
readWord = deferMap u32ToInt BP.leU32

readBlob : BP.ByteParser B.Bytes
readBlob = defer
  size <- readWord
  BP.takeBytes size

readText : BP.ByteParser String
readText = defer
  bytes <- readBlob
  match B.decodeUtf8 bytes
    Some text => deferPure text
    None => BP.failWith "invalid UTF-8"

-- Each element consumes at least minimum bytes. Reject impossible counts before
-- constructing a list, and never allocate storage from an unchecked input count.
readList : Int -> BP.ByteParser a -> BP.ByteParser (List a)
readList minimum parser = BP.ByteParserE
  (input at end => BP.onOk (BP.runFrom readWord input at end) (count next =>
    if count > (end - next) / minimum then
      BP.BErr "element count exceeds remaining bytes" at
    else
      readItems parser input end count next []))

readItems : BP.ByteParser a ->
  B.Bytes ->
  Int ->
  Int ->
  Int ->
  List a ->
  BP.BResult (List a)
readItems parser input end count at acc = go count at acc
  where
    go count at acc =
      if count == 0 then
        BP.BOk (reverse acc) at
      else
        BP.onOk (BP.runFrom parser input at end) (value next =>
          go (count - 1) next (value :: acc))

readSwitchArm : BP.ByteParser SwitchArm
readSwitchArm = defer
  key <- readWord
  target <- readWord
  deferPure (SwitchArm key target)

readConstant : BP.ByteParser Constant
readConstant = defer
  tag <- BP.anyByte
  match u8ToInt tag
    0 => defer
      kind <- readNumberKind
      bits <- BP.leU64
      deferPure (NumberConstant kind bits)
    1 => deferMap TextConstant readText
    2 => defer
      scalar <- readWord
      if scalar > 0x10ffff || scalar >= 0xd800 && scalar <= 0xdfff then
        BP.failWith "invalid Unicode scalar"
      else
        deferPure (CharConstant scalar)
    3 => defer
      value <- BP.anyByte
      match u8ToInt value
        0 => deferPure (BoolConstant False)
        1 => deferPure (BoolConstant True)
        _ => BP.failWith "invalid boolean"
    4 => deferPure UnitConstant
    5 => deferMap ConstructorConstant readWord
    6 => defer
      arms <- readList 8 readSwitchArm
      fallback <- readWord
      deferPure (SwitchConstant arms fallback)
    _ => BP.failWith "unknown constant tag"

readReference : BP.ByteParser Reference
readReference = defer
  tag <- BP.anyByte
  match u8ToInt tag
    0 => deferMap BytecodeFunction readWord
    1 => defer
      moduleName <- readText
      name <- readText
      arity <- readWord
      deferPure (NativeFunction moduleName name arity)
    2 => deferMap RuntimeExtern readText
    3 => defer
      moduleName <- readText
      name <- readText
      deferPure (TypeReference moduleName name)
    4 => defer
      typeRef <- readWord
      name <- readText
      ordinal <- readWord
      arity <- readWord
      deferPure (ConstructorReference typeRef name ordinal arity)
    5 => defer
      interfaceKey <- readText
      instance <- readText
      supers <- readWord
      requirements <- readWord
      slots <- readWord
      deferPure
        (DictionaryReference interfaceKey instance supers requirements slots)
    6 => deferMap GlobalDefinition readText
    7 => defer
      moduleName <- readText
      name <- readText
      deferPure (GlobalImport moduleName name)
    8 => defer
      interfaceKey <- readText
      instance <- readText
      methods <- readList 4 readWord
      supers <- readList 4 readWord
      prerequisites <- readList 4 readWord
      deferPure
        (DictionaryDefinition
          interfaceKey
          instance
          methods
          supers
          prerequisites)
    9 => defer
      interfaceKey <- readText
      instance <- readText
      methods <- readList 4 readWord
      supers <- readWord
      prerequisites <- readWord
      deferPure
        (DictionaryTemplate interfaceKey instance methods supers prerequisites)
    10 => defer
      moduleName <- readText
      name <- readText
      identity <- readWord
      deferPure (TypeDefinition moduleName name identity)
    _ => BP.failWith "unknown reference tag"

readFunction : BP.ByteParser FunctionCode
readFunction = defer
  name <- readText
  arguments <- readWord
  slots <- readWord
  captures <- readWord
  code <- readBlob
  if arguments > slots then
    BP.failWith "argument prefix exceeds frame slots"
  else
    deferPure (FunctionCode name arguments slots captures code)

readSite : BP.ByteParser SourceSite
readSite = defer
  tag <- BP.anyByte
  match u8ToInt tag
    0 => deferPure NoSourceSite
    1 => defer
      file <- readText
      line <- readWord
      column <- readWord
      endLine <- readWord
      endColumn <- readWord
      if file == ""
        || line == 0
        || endLine < line
        || endLine == line && endColumn < column then
        BP.failWith "source site needs a file and ordered positive range"
      else
        deferPure (SourceSite file line column endLine endColumn)
    _ => BP.failWith "unknown source site tag"

-- An optional field: tag 0 for none, tag 1 then the [payload]; [fault] is the
-- failure for any other tag.
readTagged : BP.ByteParser a -> String -> BP.ByteParser (Option a)
readTagged payload fault = defer
  tag <- BP.anyByte
  match u8ToInt tag
    0 => deferPure None
    1 => deferMap Some payload
    _ => BP.failWith fault

readInitializer : BP.ByteParser (Option Int)
readInitializer = readTagged readWord "invalid initializer tag"

readPackage : BP.ByteParser (Option String)
readPackage = readTagged readText "invalid package tag"

readSiteFile : BP.ByteParser SiteFile
readSiteFile = defer
  id <- readWord
  path <- readText
  if id == 0 || id >= 65536 || path == "" then
    BP.failWith "site file needs a 16-bit id and a path"
  else
    deferPure (SiteFile id path)

-- The site files follow the object's needs, and only an object that names a
-- package has them.
readSiteFiles : Option String -> BP.ByteParser (List SiteFile)
readSiteFiles None = deferPure []
readSiteFiles (Some _) = readList 8 readSiteFile

readObject : BP.ByteParser BytecodeObject
readObject = defer
  _ <- BP.byte 0x4d
  _ <- BP.byte 0x44
  _ <- BP.byte 0x4b
  _ <- BP.byte 0x42
  version <- readWord
  if version /= formatVersion then
    BP.failWith "unsupported bytecode object format"
  else defer
    isa <- readWord
    abi <- readWord
    moduleName <- readText
    package <- readPackage
    needs <- readList 4 readText
    siteFiles <- readSiteFiles package
    constants <- readList 1 readConstant
    references <- readList 5 readReference
    functions <- readList 20 readFunction
    sites <- readList 1 readSite
    initializer <- readInitializer
    deferPure
      (BytecodeObject
        isa
        abi
        moduleName
        package
        needs
        siteFiles
        constants
        references
        functions
        sites
        initializer)

-- Decoding proves the binary structure, not executability. Instruction/table
-- validation and symbol resolution belong to the validator and linker consumers.
export
decodeObject : B.Bytes -> Result ObjectFault BytecodeObject
decodeObject bytes = match BP.runFrom readObject bytes 0 (B.length bytes)
  BP.BErr message at => Err (ObjectFault at message)
  BP.BOk object end =>
    if end == B.length bytes then
      Ok object
    else
      Err (ObjectFault end "trailing bytes")

writeWord : BB.Builder -> Int -> Result ObjectFault Unit
writeWord builder value =
  if value < 0 || value > 4294967295 then
    Err (ObjectFault 0 "field does not fit u32")
  else
    let _ = BB.emitU32LE (u32Truncate value) builder
    Ok ()

writeBlob : BB.Builder -> B.Bytes -> Result ObjectFault Unit
writeBlob builder bytes = do
  writeWord builder (B.length bytes)
  let _ = BB.emitBytes bytes builder
  Ok ()

writeText : BB.Builder -> String -> Result ObjectFault Unit
writeText builder text = writeBlob builder (B.encodeUtf8 text)

writeList : BB.Builder ->
  (a -> Result ObjectFault Unit) ->
  List a ->
  Result ObjectFault Unit
writeList builder write values = do
  writeWord builder (length values)
  writeItems write values

writeItems : (a -> Result ObjectFault Unit) -> List a -> Result ObjectFault Unit
writeItems _ [] = Ok ()
writeItems write (value :: rest) = do
  write value
  writeItems write rest

writeTag : BB.Builder -> Int -> Unit
writeTag builder tag = BB.emitU8 (u8Truncate tag) builder

writeSwitchArm : BB.Builder -> SwitchArm -> Result ObjectFault Unit
writeSwitchArm builder (SwitchArm key target) = do
  writeWord builder key
  writeWord builder target

writeConstant : BB.Builder -> Constant -> Result ObjectFault Unit
writeConstant builder (NumberConstant kind bits) =
  writeTag builder 0
  writeTag builder (numberTag kind)
  let _ = BB.emitU64LE bits builder
  Ok ()
writeConstant builder (TextConstant text) =
  writeTag builder 1
  writeText builder text
writeConstant builder (CharConstant scalar) =
  writeTag builder 2
  writeWord builder scalar
writeConstant builder (BoolConstant value) =
  writeTag builder 3
  writeTag builder (if value then 1 else 0)
  Ok ()
writeConstant builder UnitConstant =
  writeTag builder 4
  Ok ()
writeConstant builder (ConstructorConstant reference) =
  writeTag builder 5
  writeWord builder reference
writeConstant builder (SwitchConstant arms fallback) = do
  let _ = writeTag builder 6
  writeList builder (writeSwitchArm builder) arms
  writeWord builder fallback

writeReference : BB.Builder -> Reference -> Result ObjectFault Unit
writeReference builder (BytecodeFunction index) =
  writeTag builder 0
  writeWord builder index
writeReference builder (NativeFunction moduleName name arity) = do
  let _ = writeTag builder 1
  writeText builder moduleName
  writeText builder name
  writeWord builder arity
writeReference builder (RuntimeExtern name) =
  writeTag builder 2
  writeText builder name
writeReference builder (TypeReference moduleName name) = do
  let _ = writeTag builder 3
  writeText builder moduleName
  writeText builder name
writeReference builder (TypeDefinition moduleName name identity) = do
  let _ = writeTag builder 10
  writeText builder moduleName
  writeText builder name
  writeWord builder identity

writeReference builder (ConstructorReference typeRef name ordinal arity) = do
  let _ = writeTag builder 4
  writeWord builder typeRef
  writeText builder name
  writeWord builder ordinal
  writeWord builder arity
writeReference builder (DictionaryReference interfaceKey instance supers requirements slots) =
  do
    let _ = writeTag builder 5
    let _ = writeText builder interfaceKey
    let _ = writeText builder instance
    let _ = writeWord builder supers
    let _ = writeWord builder requirements
    writeWord builder slots
writeReference builder (GlobalDefinition name) =
  writeTag builder 6
  writeText builder name
writeReference builder (GlobalImport moduleName name) = do
  let _ = writeTag builder 7
  writeText builder moduleName
  writeText builder name

writeReference builder (DictionaryDefinition interfaceKey instance methods supers prerequisites) =
  do
    let _ = writeTag builder 8
    writeText builder interfaceKey
    writeText builder instance
    writeList builder (writeWord builder) methods
    writeList builder (writeWord builder) supers
    writeList builder (writeWord builder) prerequisites

writeReference builder (DictionaryTemplate interfaceKey instance methods supers prerequisites) =
  do
    let _ = writeTag builder 9
    writeText builder interfaceKey
    writeText builder instance
    writeList builder (writeWord builder) methods
    writeWord builder supers
    writeWord builder prerequisites

writeFunction : BB.Builder -> FunctionCode -> Result ObjectFault Unit
writeFunction builder entry = do
  writeText builder entry.name
  writeWord builder entry.argumentCount
  writeWord builder entry.slotCount
  writeWord builder entry.captureCount
  writeBlob builder entry.code

writeSite : BB.Builder -> SourceSite -> Result ObjectFault Unit
writeSite builder NoSourceSite =
  writeTag builder 0
  Ok ()
writeSite builder (SourceSite file line column endLine endColumn) = do
  let _ = writeTag builder 1
  writeText builder file
  writeWord builder line
  writeWord builder column
  writeWord builder endLine
  writeWord builder endColumn

writeSiteFile : BB.Builder -> SiteFile -> Result ObjectFault Unit
writeSiteFile builder (SiteFile id path) = do
  writeWord builder id
  writeText builder path

writeSiteFiles : BB.Builder ->
  Option String ->
  List SiteFile ->
  Result ObjectFault Unit
writeSiteFiles _ None [] = Ok ()
writeSiteFiles _ None _ = Err (ObjectFault 0 "site files without a package")
writeSiteFiles builder (Some _) files =
  writeList builder (writeSiteFile builder) files

writeTagged : (BB.Builder -> a -> Result ObjectFault Unit) ->
  BB.Builder ->
  Option a ->
  Result ObjectFault Unit
writeTagged _ builder None =
  writeTag builder 0
  Ok ()
writeTagged write builder (Some value) =
  writeTag builder 1
  write builder value

writeInitializer : BB.Builder -> Option Int -> Result ObjectFault Unit
writeInitializer = writeTagged writeWord

writePackage : BB.Builder -> Option String -> Result ObjectFault Unit
writePackage = writeTagged writeText

export
encodeObject : BytecodeObject -> Result ObjectFault B.Bytes
encodeObject object = do
  let builder = BB.new ()
  let _ = BB.emitBytes (B.encodeUtf8 "MDKB") builder
  writeWord builder formatVersion
  writeWord builder object.isaVersion
  writeWord builder object.nativeAbiVersion
  writeText builder object.moduleName
  writePackage builder object.package
  writeList builder (writeText builder) object.needs
  writeSiteFiles builder object.package object.siteFiles
  writeList builder (writeConstant builder) object.constants
  writeList builder (writeReference builder) object.references
  writeList builder (writeFunction builder) object.functions
  writeList builder (writeSite builder) object.sites
  writeInitializer builder object.initializer
  let bytes = BB.buildBytes builder
  _ <- decodeObject bytes
  Ok bytes
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "NumberKind" () ((variant "IntBits" (ConPos)) (variant "FloatBits" (ConPos)) (variant "U8Bits" (ConPos)) (variant "U16Bits" (ConPos)) (variant "U32Bits" (ConPos)) (variant "U64Bits" (ConPos)) (variant "I32Bits" (ConPos)) (variant "I64Bits" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumberKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IntBits") (PCon "IntBits")) () (EVar "True")) (arm (PTuple (PCon "FloatBits") (PCon "FloatBits")) () (EVar "True")) (arm (PTuple (PCon "U8Bits") (PCon "U8Bits")) () (EVar "True")) (arm (PTuple (PCon "U16Bits") (PCon "U16Bits")) () (EVar "True")) (arm (PTuple (PCon "U32Bits") (PCon "U32Bits")) () (EVar "True")) (arm (PTuple (PCon "U64Bits") (PCon "U64Bits")) () (EVar "True")) (arm (PTuple (PCon "I32Bits") (PCon "I32Bits")) () (EVar "True")) (arm (PTuple (PCon "I64Bits") (PCon "I64Bits")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumberKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IntBits") () (ELit (LString "IntBits"))) (arm (PCon "FloatBits") () (ELit (LString "FloatBits"))) (arm (PCon "U8Bits") () (ELit (LString "U8Bits"))) (arm (PCon "U16Bits") () (ELit (LString "U16Bits"))) (arm (PCon "U32Bits") () (ELit (LString "U32Bits"))) (arm (PCon "U64Bits") () (ELit (LString "U64Bits"))) (arm (PCon "I32Bits") () (ELit (LString "I32Bits"))) (arm (PCon "I64Bits") () (ELit (LString "I64Bits")))))))
(DData Public "SwitchArm" () ((variant "SwitchArm" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchArm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SwitchArm" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SwitchArm" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchArm")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SwitchArm" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchArm ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Constant" () ((variant "NumberConstant" (ConPos (TyCon "NumberKind") (TyCon "U64"))) (variant "TextConstant" (ConPos (TyCon "String"))) (variant "CharConstant" (ConPos (TyCon "Int"))) (variant "BoolConstant" (ConPos (TyCon "Bool"))) (variant "UnitConstant" (ConPos)) (variant "ConstructorConstant" (ConPos (TyCon "Int"))) (variant "SwitchConstant" (ConPos (TyApp (TyCon "List") (TyCon "SwitchArm")) (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Constant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NumberConstant" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NumberConstant" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "TextConstant" (PVar "$der$a0")) (PCon "TextConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CharConstant" (PVar "$der$a0")) (PCon "CharConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BoolConstant" (PVar "$der$a0")) (PCon "BoolConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnitConstant") (PCon "UnitConstant")) () (EVar "True")) (arm (PTuple (PCon "ConstructorConstant" (PVar "$der$a0")) (PCon "ConstructorConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SwitchConstant" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SwitchConstant" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Constant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NumberConstant" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NumberConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "TextConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TextConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CharConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CharConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BoolConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BoolConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnitConstant") () (ELit (LString "UnitConstant"))) (arm (PCon "ConstructorConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ConstructorConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SwitchConstant" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Reference" () ((variant "BytecodeFunction" (ConPos (TyCon "Int"))) (variant "NativeFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "RuntimeExtern" (ConPos (TyCon "String"))) (variant "TypeReference" (ConPos (TyCon "String") (TyCon "String"))) (variant "TypeDefinition" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "ConstructorReference" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Int") (TyCon "Int"))) (variant "DictionaryReference" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "GlobalDefinition" (ConPos (TyCon "String"))) (variant "GlobalImport" (ConPos (TyCon "String") (TyCon "String"))) (variant "DictionaryDefinition" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (variant "DictionaryTemplate" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Reference")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BytecodeFunction" (PVar "$der$a0")) (PCon "BytecodeFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NativeFunction" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "NativeFunction" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "RuntimeExtern" (PVar "$der$a0")) (PCon "RuntimeExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TypeReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TypeReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "TypeDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "TypeDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ConstructorReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "ConstructorReference" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DictionaryReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryReference" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "GlobalDefinition" (PVar "$der$a0")) (PCon "GlobalDefinition" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GlobalImport" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GlobalImport" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DictionaryDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "DictionaryTemplate" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryTemplate" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Reference")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BytecodeFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BytecodeFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NativeFunction" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "RuntimeExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RuntimeExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TypeReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "TypeDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ConstructorReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ConstructorReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DictionaryReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "GlobalDefinition" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GlobalDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GlobalImport" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GlobalImport ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DictionaryDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "DictionaryTemplate" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryTemplate ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4")))))))))
(DData Public "SourceSite" () ((variant "NoSourceSite" (ConPos)) (variant "SourceSite" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SourceSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoSourceSite") (PCon "NoSourceSite")) () (EVar "True")) (arm (PTuple (PCon "SourceSite" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "SourceSite" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SourceSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoSourceSite") () (ELit (LString "NoSourceSite"))) (arm (PCon "SourceSite" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SourceSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4")))))))))
(DData Public "SiteFile" () ((variant "SiteFile" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "SiteFile")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SiteFile" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SiteFile" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "SiteFile")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SiteFile" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SiteFile ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "FunctionCode" () ((variant "FunctionCode" (ConNamed (field "name" (TyCon "String")) (field "argumentCount" (TyCon "Int")) (field "slotCount" (TyCon "Int")) (field "captureCount" (TyCon "Int")) (field "code" (TyCon "B.Bytes"))))) ())
(DImpl true "Eq" ((TyCon "FunctionCode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FunctionCode" ((rf "name" (PVar "$der$a0")) (rf "argumentCount" (PVar "$der$a1")) (rf "slotCount" (PVar "$der$a2")) (rf "captureCount" (PVar "$der$a3")) (rf "code" (PVar "$der$a4"))) false) (PRec "FunctionCode" ((rf "name" (PVar "$der$b0")) (rf "argumentCount" (PVar "$der$b1")) (rf "slotCount" (PVar "$der$b2")) (rf "captureCount" (PVar "$der$b3")) (rf "code" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "FunctionCode")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FunctionCode" ((rf "name" (PVar "$der$a0")) (rf "argumentCount" (PVar "$der$a1")) (rf "slotCount" (PVar "$der$a2")) (rf "captureCount" (PVar "$der$a3")) (rf "code" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FunctionCode {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", argumentCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", slotCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", captureCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "BytecodeObject" () ((variant "BytecodeObject" (ConNamed (field "isaVersion" (TyCon "Int")) (field "nativeAbiVersion" (TyCon "Int")) (field "moduleName" (TyCon "String")) (field "package" (TyApp (TyCon "Option") (TyCon "String"))) (field "needs" (TyApp (TyCon "List") (TyCon "String"))) (field "siteFiles" (TyApp (TyCon "List") (TyCon "SiteFile"))) (field "constants" (TyApp (TyCon "List") (TyCon "Constant"))) (field "references" (TyApp (TyCon "List") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "List") (TyCon "FunctionCode"))) (field "sites" (TyApp (TyCon "List") (TyCon "SourceSite"))) (field "initializer" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "BytecodeObject")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$a0")) (rf "nativeAbiVersion" (PVar "$der$a1")) (rf "moduleName" (PVar "$der$a2")) (rf "package" (PVar "$der$a3")) (rf "needs" (PVar "$der$a4")) (rf "siteFiles" (PVar "$der$a5")) (rf "constants" (PVar "$der$a6")) (rf "references" (PVar "$der$a7")) (rf "functions" (PVar "$der$a8")) (rf "sites" (PVar "$der$a9")) (rf "initializer" (PVar "$der$a10"))) false) (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$b0")) (rf "nativeAbiVersion" (PVar "$der$b1")) (rf "moduleName" (PVar "$der$b2")) (rf "package" (PVar "$der$b3")) (rf "needs" (PVar "$der$b4")) (rf "siteFiles" (PVar "$der$b5")) (rf "constants" (PVar "$der$b6")) (rf "references" (PVar "$der$b7")) (rf "functions" (PVar "$der$b8")) (rf "sites" (PVar "$der$b9")) (rf "initializer" (PVar "$der$b10"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))))))))
(DImpl true "Debug" ((TyCon "BytecodeObject")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$a0")) (rf "nativeAbiVersion" (PVar "$der$a1")) (rf "moduleName" (PVar "$der$a2")) (rf "package" (PVar "$der$a3")) (rf "needs" (PVar "$der$a4")) (rf "siteFiles" (PVar "$der$a5")) (rf "constants" (PVar "$der$a6")) (rf "references" (PVar "$der$a7")) (rf "functions" (PVar "$der$a8")) (rf "sites" (PVar "$der$a9")) (rf "initializer" (PVar "$der$a10"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BytecodeObject {")) (ELit (LString " isaVersion = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", nativeAbiVersion = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", moduleName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", package = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", needs = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", siteFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", constants = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", references = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", functions = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", sites = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", initializer = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString " }"))))))))
(DData Public "ObjectFault" () ((variant "ObjectFault" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ObjectFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ObjectFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "ObjectFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ObjectFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "ObjectFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ObjectFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig true "formatVersion" (TyCon "Int"))
(DFunDef false "formatVersion" () (ELit (LInt 7)))
(DTypeSig false "numberTag" (TyFun (TyCon "NumberKind") (TyCon "Int")))
(DFunDef false "numberTag" ((PCon "IntBits")) (ELit (LInt 0)))
(DFunDef false "numberTag" ((PCon "FloatBits")) (ELit (LInt 1)))
(DFunDef false "numberTag" ((PCon "U8Bits")) (ELit (LInt 2)))
(DFunDef false "numberTag" ((PCon "U16Bits")) (ELit (LInt 3)))
(DFunDef false "numberTag" ((PCon "U32Bits")) (ELit (LInt 4)))
(DFunDef false "numberTag" ((PCon "U64Bits")) (ELit (LInt 5)))
(DFunDef false "numberTag" ((PCon "I32Bits")) (ELit (LInt 6)))
(DFunDef false "numberTag" ((PCon "I64Bits")) (ELit (LInt 7)))
(DTypeSig false "readNumberKind" (TyApp (TyCon "BP.ByteParser") (TyCon "NumberKind")))
(DFunDef false "readNumberKind" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EVar "deferPure") (EVar "IntBits"))) (arm (PLit (LInt 1)) () (EApp (EVar "deferPure") (EVar "FloatBits"))) (arm (PLit (LInt 2)) () (EApp (EVar "deferPure") (EVar "U8Bits"))) (arm (PLit (LInt 3)) () (EApp (EVar "deferPure") (EVar "U16Bits"))) (arm (PLit (LInt 4)) () (EApp (EVar "deferPure") (EVar "U32Bits"))) (arm (PLit (LInt 5)) () (EApp (EVar "deferPure") (EVar "U64Bits"))) (arm (PLit (LInt 6)) () (EApp (EVar "deferPure") (EVar "I32Bits"))) (arm (PLit (LInt 7)) () (EApp (EVar "deferPure") (EVar "I64Bits"))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown numeric kind"))))))))
(DTypeSig false "readWord" (TyApp (TyCon "BP.ByteParser") (TyCon "Int")))
(DFunDef false "readWord" () (EApp (EApp (EVar "deferMap") (EVar "u32ToInt")) (EVar "BP.leU32")))
(DTypeSig false "readBlob" (TyApp (TyCon "BP.ByteParser") (TyCon "B.Bytes")))
(DFunDef false "readBlob" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "size")) (EApp (EVar "BP.takeBytes") (EVar "size")))))
(DTypeSig false "readText" (TyApp (TyCon "BP.ByteParser") (TyCon "String")))
(DFunDef false "readText" () (EApp (EApp (EVar "$core.deferThen") (EVar "readBlob")) (ELam ((PVar "bytes")) (EMatch (EApp (EVar "B.decodeUtf8") (EVar "bytes")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "deferPure") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "BP.failWith") (ELit (LString "invalid UTF-8"))))))))
(DTypeSig false "readList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "minimum") (PVar "parser")) (EApp (EVar "BP.ByteParserE") (ELam ((PVar "input") (PVar "at") (PVar "end")) (EApp (EApp (EVar "BP.onOk") (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "readWord")) (EVar "input")) (EVar "at")) (EVar "end"))) (ELam ((PVar "count") (PVar "next")) (EIf (EBinOp ">" (EVar "count") (EBinOp "/" (EBinOp "-" (EVar "end") (EVar "next")) (EVar "minimum"))) (EApp (EApp (EVar "BP.BErr") (ELit (LString "element count exceeds remaining bytes"))) (EVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readItems") (EVar "parser")) (EVar "input")) (EVar "end")) (EVar "count")) (EVar "next")) (EListLit))))))))
(DTypeSig false "readItems" (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "BP.BResult") (TyApp (TyCon "List") (TyVar "a"))))))))))
(DFunDef false "readItems" ((PVar "parser") (PVar "input") (PVar "end") (PVar "count") (PVar "at") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "count") (PVar "at") (PVar "acc")) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EApp (EApp (EVar "BP.BOk") (EApp (EVar "reverse") (EVar "acc"))) (EVar "at")) (EApp (EApp (EVar "BP.onOk") (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "parser")) (EVar "input")) (EVar "at")) (EVar "end"))) (ELam ((PVar "value") (PVar "next")) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "next")) (EBinOp "::" (EVar "value") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "count")) (EVar "at")) (EVar "acc"))))
(DTypeSig false "readSwitchArm" (TyApp (TyCon "BP.ByteParser") (TyCon "SwitchArm")))
(DFunDef false "readSwitchArm" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "target")) (EApp (EVar "deferPure") (EApp (EApp (EVar "SwitchArm") (EVar "key")) (EVar "target"))))))))
(DTypeSig false "readConstant" (TyApp (TyCon "BP.ByteParser") (TyCon "Constant")))
(DFunDef false "readConstant" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readNumberKind")) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.deferThen") (EVar "BP.leU64")) (ELam ((PVar "bits")) (EApp (EVar "deferPure") (EApp (EApp (EVar "NumberConstant") (EVar "kind")) (EVar "bits")))))))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "deferMap") (EVar "TextConstant")) (EVar "readText"))) (arm (PLit (LInt 2)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "scalar")) (EIf (EBinOp "||" (EBinOp ">" (EVar "scalar") (ELit (LInt 1114111))) (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 55296))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 57343))))) (EApp (EVar "BP.failWith") (ELit (LString "invalid Unicode scalar"))) (EApp (EVar "deferPure") (EApp (EVar "CharConstant") (EVar "scalar"))))))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "value")) (EMatch (EApp (EVar "u8ToInt") (EVar "value")) (arm (PLit (LInt 0)) () (EApp (EVar "deferPure") (EApp (EVar "BoolConstant") (EVar "False")))) (arm (PLit (LInt 1)) () (EApp (EVar "deferPure") (EApp (EVar "BoolConstant") (EVar "True")))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "invalid boolean")))))))) (arm (PLit (LInt 4)) () (EApp (EVar "deferPure") (EVar "UnitConstant"))) (arm (PLit (LInt 5)) () (EApp (EApp (EVar "deferMap") (EVar "ConstructorConstant")) (EVar "readWord"))) (arm (PLit (LInt 6)) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 8))) (EVar "readSwitchArm"))) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "fallback")) (EApp (EVar "deferPure") (EApp (EApp (EVar "SwitchConstant") (EVar "arms")) (EVar "fallback")))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown constant tag"))))))))
(DTypeSig false "readReference" (TyApp (TyCon "BP.ByteParser") (TyCon "Reference")))
(DFunDef false "readReference" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EApp (EVar "deferMap") (EVar "BytecodeFunction")) (EVar "readWord"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arity")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "NativeFunction") (EVar "moduleName")) (EVar "name")) (EVar "arity")))))))))) (arm (PLit (LInt 2)) () (EApp (EApp (EVar "deferMap") (EVar "RuntimeExtern")) (EVar "readText"))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EVar "deferPure") (EApp (EApp (EVar "TypeReference") (EVar "moduleName")) (EVar "name")))))))) (arm (PLit (LInt 4)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "typeRef")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "ordinal")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arity")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "name")) (EVar "ordinal")) (EVar "arity")))))))))))) (arm (PLit (LInt 5)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "requirements")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "slots")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EVar "interfaceKey")) (EVar "instance")) (EVar "supers")) (EVar "requirements")) (EVar "slots")))))))))))))) (arm (PLit (LInt 6)) () (EApp (EApp (EVar "deferMap") (EVar "GlobalDefinition")) (EVar "readText"))) (arm (PLit (LInt 7)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EVar "deferPure") (EApp (EApp (EVar "GlobalImport") (EVar "moduleName")) (EVar "name")))))))) (arm (PLit (LInt 8)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "prerequisites")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryDefinition") (EVar "interfaceKey")) (EVar "instance")) (EVar "methods")) (EVar "supers")) (EVar "prerequisites")))))))))))))) (arm (PLit (LInt 9)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "prerequisites")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryTemplate") (EVar "interfaceKey")) (EVar "instance")) (EVar "methods")) (EVar "supers")) (EVar "prerequisites")))))))))))))) (arm (PLit (LInt 10)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "identity")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EVar "TypeDefinition") (EVar "moduleName")) (EVar "name")) (EVar "identity")))))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown reference tag"))))))))
(DTypeSig false "readFunction" (TyApp (TyCon "BP.ByteParser") (TyCon "FunctionCode")))
(DFunDef false "readFunction" () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arguments")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "slots")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "captures")) (EApp (EApp (EVar "$core.deferThen") (EVar "readBlob")) (ELam ((PVar "code")) (EIf (EBinOp ">" (EVar "arguments") (EVar "slots")) (EApp (EVar "BP.failWith") (ELit (LString "argument prefix exceeds frame slots"))) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EVar "name")) (EVar "arguments")) (EVar "slots")) (EVar "captures")) (EVar "code")))))))))))))))
(DTypeSig false "readSite" (TyApp (TyCon "BP.ByteParser") (TyCon "SourceSite")))
(DFunDef false "readSite" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EVar "deferPure") (EVar "NoSourceSite"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "column")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "endLine")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "endColumn")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "==" (EVar "line") (ELit (LInt 0)))) (EBinOp "<" (EVar "endLine") (EVar "line"))) (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp "<" (EVar "endColumn") (EVar "column")))) (EApp (EVar "BP.failWith") (ELit (LString "source site needs a file and ordered positive range"))) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "SourceSite") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn"))))))))))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown source site tag"))))))))
(DTypeSig false "readTagged" (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "readTagged" ((PVar "payload") (PVar "fault")) (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EVar "deferPure") (EVar "None"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "deferMap") (EVar "Some")) (EVar "payload"))) (arm PWild () (EApp (EVar "BP.failWith") (EVar "fault")))))))
(DTypeSig false "readInitializer" (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "readInitializer" () (EApp (EApp (EVar "readTagged") (EVar "readWord")) (ELit (LString "invalid initializer tag"))))
(DTypeSig false "readPackage" (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readPackage" () (EApp (EApp (EVar "readTagged") (EVar "readText")) (ELit (LString "invalid package tag"))))
(DTypeSig false "readSiteFile" (TyApp (TyCon "BP.ByteParser") (TyCon "SiteFile")))
(DFunDef false "readSiteFile" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "id")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "id") (ELit (LInt 0))) (EBinOp ">=" (EVar "id") (ELit (LInt 65536)))) (EBinOp "==" (EVar "path") (ELit (LString "")))) (EApp (EVar "BP.failWith") (ELit (LString "site file needs a 16-bit id and a path"))) (EApp (EVar "deferPure") (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "path")))))))))
(DTypeSig false "readSiteFiles" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "List") (TyCon "SiteFile")))))
(DFunDef false "readSiteFiles" ((PCon "None")) (EApp (EVar "deferPure") (EListLit)))
(DFunDef false "readSiteFiles" ((PCon "Some" PWild)) (EApp (EApp (EVar "readList") (ELit (LInt 8))) (EVar "readSiteFile")))
(DTypeSig false "readObject" (TyApp (TyCon "BP.ByteParser") (TyCon "BytecodeObject")))
(DFunDef false "readObject" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 77)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 68)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 75)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 66)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "version")) (EIf (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EApp (EVar "BP.failWith") (ELit (LString "unsupported bytecode object format"))) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "isa")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "abi")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readPackage")) (ELam ((PVar "package")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readText"))) (ELam ((PVar "needs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "readSiteFiles") (EVar "package"))) (ELam ((PVar "siteFiles")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 1))) (EVar "readConstant"))) (ELam ((PVar "constants")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 5))) (EVar "readReference"))) (ELam ((PVar "references")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 20))) (EVar "readFunction"))) (ELam ((PVar "functions")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 1))) (EVar "readSite"))) (ELam ((PVar "sites")) (EApp (EApp (EVar "$core.deferThen") (EVar "readInitializer")) (ELam ((PVar "initializer")) (EApp (EVar "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "BytecodeObject") (EVar "isa")) (EVar "abi")) (EVar "moduleName")) (EVar "package")) (EVar "needs")) (EVar "siteFiles")) (EVar "constants")) (EVar "references")) (EVar "functions")) (EVar "sites")) (EVar "initializer")))))))))))))))))))))))))))))))))))))
(DTypeSig true "decodeObject" (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "BytecodeObject"))))
(DFunDef false "decodeObject" ((PVar "bytes")) (EMatch (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "readObject")) (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (arm (PCon "BP.BErr" (PVar "message") (PVar "at")) () (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (EVar "at")) (EVar "message")))) (arm (PCon "BP.BOk" (PVar "object") (PVar "end")) () (EIf (EBinOp "==" (EVar "end") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "Ok") (EVar "object")) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (EVar "end")) (ELit (LString "trailing bytes"))))))))
(DTypeSig false "writeWord" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeWord" ((PVar "builder") (PVar "value")) (EIf (EBinOp "||" (EBinOp "<" (EVar "value") (ELit (LInt 0))) (EBinOp ">" (EVar "value") (ELit (LInt 4294967295)))) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (ELit (LInt 0))) (ELit (LString "field does not fit u32")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "BB.emitU32LE") (EApp (EVar "u32Truncate") (EVar "value"))) (EVar "builder"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "writeBlob" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeBlob" ((PVar "builder") (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "BB.emitBytes") (EVar "bytes")) (EVar "builder")) (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "writeText" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeText" ((PVar "builder") (PVar "text")) (EApp (EApp (EVar "writeBlob") (EVar "builder")) (EApp (EVar "B.encodeUtf8") (EVar "text"))))
(DTypeSig false "writeList" (TyFun (TyCon "BB.Builder") (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeList" ((PVar "builder") (PVar "write") (PVar "values")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EApp (EVar "length") (EVar "values")))) (ELam (PWild) (EApp (EApp (EVar "writeItems") (EVar "write")) (EVar "values")))))
(DTypeSig false "writeItems" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeItems" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeItems" ((PVar "write") (PCons (PVar "value") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "write") (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "writeItems") (EVar "write")) (EVar "rest")))))
(DTypeSig false "writeTag" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "writeTag" ((PVar "builder") (PVar "tag")) (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "u8Truncate") (EVar "tag"))) (EVar "builder")))
(DTypeSig false "writeSwitchArm" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SwitchArm") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSwitchArm" ((PVar "builder") (PCon "SwitchArm" (PVar "key") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "key"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "target")))))
(DTypeSig false "writeConstant" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Constant") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "NumberConstant" (PVar "kind") (PVar "bits"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (EApp (EVar "numberTag") (EVar "kind")))) (DoLet false false PWild (EApp (EApp (EVar "BB.emitU64LE") (EVar "bits")) (EVar "builder"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "TextConstant" (PVar "text"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "text")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "CharConstant" (PVar "scalar"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "scalar")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "BoolConstant" (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (EIf (EVar "value") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "UnitConstant")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 4)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "ConstructorConstant" (PVar "reference"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "reference")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 6))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSwitchArm") (EVar "builder"))) (EVar "arms"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "fallback"))))))
(DTypeSig false "writeReference" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Reference") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "BytecodeFunction" (PVar "index"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "index")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "NativeFunction" (PVar "moduleName") (PVar "name") (PVar "arity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "arity"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "RuntimeExtern" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "TypeReference" (PVar "moduleName") (PVar "name"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 3))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 10))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "identity"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "ConstructorReference" (PVar "typeRef") (PVar "name") (PVar "ordinal") (PVar "arity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 4))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "typeRef"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "ordinal"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "arity"))))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryReference" (PVar "interfaceKey") (PVar "instance") (PVar "supers") (PVar "requirements") (PVar "slots"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 5))) (ELet false PWild (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey")) (ELet false PWild (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance")) (ELet false PWild (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "supers")) (ELet false PWild (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "requirements")) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "slots"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "GlobalDefinition" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "GlobalImport" (PVar "moduleName") (PVar "name"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 7))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryDefinition" (PVar "interfaceKey") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 8))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "prerequisites"))))))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryTemplate" (PVar "interfaceKey") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 9))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "prerequisites"))))))))))))
(DTypeSig false "writeFunction" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "FunctionCode") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeFunction" ((PVar "builder") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EFieldAccess (EVar "entry") "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "argumentCount"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "slotCount"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "captureCount"))) (ELam (PWild) (EApp (EApp (EVar "writeBlob") (EVar "builder")) (EFieldAccess (EVar "entry") "code")))))))))))
(DTypeSig false "writeSite" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SourceSite") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSite" ((PVar "builder") (PCon "NoSourceSite")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeSite" ((PVar "builder") (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "file"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "line"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "column"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "endLine"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "endColumn"))))))))))))
(DTypeSig false "writeSiteFile" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SiteFile") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSiteFile" ((PVar "builder") (PCon "SiteFile" (PVar "id") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "id"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "path")))))
(DTypeSig false "writeSiteFiles" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "SiteFile")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeSiteFiles" (PWild (PCon "None") (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeSiteFiles" (PWild (PCon "None") PWild) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (ELit (LInt 0))) (ELit (LString "site files without a package")))))
(DFunDef false "writeSiteFiles" ((PVar "builder") (PCon "Some" PWild) (PVar "files")) (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSiteFile") (EVar "builder"))) (EVar "files")))
(DTypeSig false "writeTagged" (TyFun (TyFun (TyCon "BB.Builder") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))) (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeTagged" (PWild (PVar "builder") (PCon "None")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeTagged" ((PVar "write") (PVar "builder") (PCon "Some" (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "write") (EVar "builder")) (EVar "value")))))
(DTypeSig false "writeInitializer" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeInitializer" () (EApp (EVar "writeTagged") (EVar "writeWord")))
(DTypeSig false "writePackage" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writePackage" () (EApp (EVar "writeTagged") (EVar "writeText")))
(DTypeSig true "encodeObject" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "B.Bytes"))))
(DFunDef false "encodeObject" ((PVar "object")) (ELet false (PVar "builder") (EApp (EVar "BB.new") (ELit LUnit)) (ELet false PWild (EApp (EApp (EVar "BB.emitBytes") (EApp (EVar "B.encodeUtf8") (ELit (LString "MDKB")))) (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "formatVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "object") "isaVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "object") "nativeAbiVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EFieldAccess (EVar "object") "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writePackage") (EVar "builder")) (EFieldAccess (EVar "object") "package"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeText") (EVar "builder"))) (EFieldAccess (EVar "object") "needs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeSiteFiles") (EVar "builder")) (EFieldAccess (EVar "object") "package")) (EFieldAccess (EVar "object") "siteFiles"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeConstant") (EVar "builder"))) (EFieldAccess (EVar "object") "constants"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeReference") (EVar "builder"))) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeFunction") (EVar "builder"))) (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSite") (EVar "builder"))) (EFieldAccess (EVar "object") "sites"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeInitializer") (EVar "builder")) (EFieldAccess (EVar "object") "initializer"))) (ELam (PWild) (ELet false (PVar "bytes") (EApp (EVar "BB.buildBytes") (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeObject") (EVar "bytes"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "bytes"))))))))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseAlias ("byte_parser") "BP"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "NumberKind" () ((variant "IntBits" (ConPos)) (variant "FloatBits" (ConPos)) (variant "U8Bits" (ConPos)) (variant "U16Bits" (ConPos)) (variant "U32Bits" (ConPos)) (variant "U64Bits" (ConPos)) (variant "I32Bits" (ConPos)) (variant "I64Bits" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumberKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "IntBits") (PCon "IntBits")) () (EVar "True")) (arm (PTuple (PCon "FloatBits") (PCon "FloatBits")) () (EVar "True")) (arm (PTuple (PCon "U8Bits") (PCon "U8Bits")) () (EVar "True")) (arm (PTuple (PCon "U16Bits") (PCon "U16Bits")) () (EVar "True")) (arm (PTuple (PCon "U32Bits") (PCon "U32Bits")) () (EVar "True")) (arm (PTuple (PCon "U64Bits") (PCon "U64Bits")) () (EVar "True")) (arm (PTuple (PCon "I32Bits") (PCon "I32Bits")) () (EVar "True")) (arm (PTuple (PCon "I64Bits") (PCon "I64Bits")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumberKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "IntBits") () (ELit (LString "IntBits"))) (arm (PCon "FloatBits") () (ELit (LString "FloatBits"))) (arm (PCon "U8Bits") () (ELit (LString "U8Bits"))) (arm (PCon "U16Bits") () (ELit (LString "U16Bits"))) (arm (PCon "U32Bits") () (ELit (LString "U32Bits"))) (arm (PCon "U64Bits") () (ELit (LString "U64Bits"))) (arm (PCon "I32Bits") () (ELit (LString "I32Bits"))) (arm (PCon "I64Bits") () (ELit (LString "I64Bits")))))))
(DData Public "SwitchArm" () ((variant "SwitchArm" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchArm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SwitchArm" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SwitchArm" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchArm")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SwitchArm" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchArm ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Constant" () ((variant "NumberConstant" (ConPos (TyCon "NumberKind") (TyCon "U64"))) (variant "TextConstant" (ConPos (TyCon "String"))) (variant "CharConstant" (ConPos (TyCon "Int"))) (variant "BoolConstant" (ConPos (TyCon "Bool"))) (variant "UnitConstant" (ConPos)) (variant "ConstructorConstant" (ConPos (TyCon "Int"))) (variant "SwitchConstant" (ConPos (TyApp (TyCon "List") (TyCon "SwitchArm")) (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Constant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NumberConstant" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NumberConstant" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "TextConstant" (PVar "$der$a0")) (PCon "TextConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CharConstant" (PVar "$der$a0")) (PCon "CharConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BoolConstant" (PVar "$der$a0")) (PCon "BoolConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UnitConstant") (PCon "UnitConstant")) () (EVar "True")) (arm (PTuple (PCon "ConstructorConstant" (PVar "$der$a0")) (PCon "ConstructorConstant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SwitchConstant" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SwitchConstant" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Constant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NumberConstant" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NumberConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "TextConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TextConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CharConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CharConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BoolConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BoolConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "UnitConstant") () (ELit (LString "UnitConstant"))) (arm (PCon "ConstructorConstant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ConstructorConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SwitchConstant" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchConstant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Reference" () ((variant "BytecodeFunction" (ConPos (TyCon "Int"))) (variant "NativeFunction" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "RuntimeExtern" (ConPos (TyCon "String"))) (variant "TypeReference" (ConPos (TyCon "String") (TyCon "String"))) (variant "TypeDefinition" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "ConstructorReference" (ConPos (TyCon "Int") (TyCon "String") (TyCon "Int") (TyCon "Int"))) (variant "DictionaryReference" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "GlobalDefinition" (ConPos (TyCon "String"))) (variant "GlobalImport" (ConPos (TyCon "String") (TyCon "String"))) (variant "DictionaryDefinition" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))) (variant "DictionaryTemplate" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Reference")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "BytecodeFunction" (PVar "$der$a0")) (PCon "BytecodeFunction" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NativeFunction" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "NativeFunction" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "RuntimeExtern" (PVar "$der$a0")) (PCon "RuntimeExtern" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TypeReference" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TypeReference" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "TypeDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "TypeDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ConstructorReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) (PCon "ConstructorReference" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3")))) (arm (PTuple (PCon "DictionaryReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryReference" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "GlobalDefinition" (PVar "$der$a0")) (PCon "GlobalDefinition" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "GlobalImport" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GlobalImport" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "DictionaryDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryDefinition" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple (PCon "DictionaryTemplate" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "DictionaryTemplate" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Reference")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "BytecodeFunction" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BytecodeFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NativeFunction" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NativeFunction ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "RuntimeExtern" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RuntimeExtern ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TypeReference" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "TypeDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ConstructorReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ConstructorReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3"))))) (arm (PCon "DictionaryReference" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryReference ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "GlobalDefinition" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "GlobalDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "GlobalImport" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GlobalImport ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "DictionaryDefinition" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryDefinition ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4"))))) (arm (PCon "DictionaryTemplate" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DictionaryTemplate ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4")))))))))
(DData Public "SourceSite" () ((variant "NoSourceSite" (ConPos)) (variant "SourceSite" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SourceSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoSourceSite") (PCon "NoSourceSite")) () (EVar "True")) (arm (PTuple (PCon "SourceSite" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) (PCon "SourceSite" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2") (PVar "$der$b3") (PVar "$der$b4"))) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SourceSite")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoSourceSite") () (ELit (LString "NoSourceSite"))) (arm (PCon "SourceSite" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2") (PVar "$der$a3") (PVar "$der$a4")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SourceSite ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a3")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a4")))))))))
(DData Public "SiteFile" () ((variant "SiteFile" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "SiteFile")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SiteFile" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SiteFile" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "SiteFile")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SiteFile" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SiteFile ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "FunctionCode" () ((variant "FunctionCode" (ConNamed (field "name" (TyCon "String")) (field "argumentCount" (TyCon "Int")) (field "slotCount" (TyCon "Int")) (field "captureCount" (TyCon "Int")) (field "code" (TyCon "B.Bytes"))))) ())
(DImpl true "Eq" ((TyCon "FunctionCode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FunctionCode" ((rf "name" (PVar "$der$a0")) (rf "argumentCount" (PVar "$der$a1")) (rf "slotCount" (PVar "$der$a2")) (rf "captureCount" (PVar "$der$a3")) (rf "code" (PVar "$der$a4"))) false) (PRec "FunctionCode" ((rf "name" (PVar "$der$b0")) (rf "argumentCount" (PVar "$der$b1")) (rf "slotCount" (PVar "$der$b2")) (rf "captureCount" (PVar "$der$b3")) (rf "code" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "FunctionCode")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FunctionCode" ((rf "name" (PVar "$der$a0")) (rf "argumentCount" (PVar "$der$a1")) (rf "slotCount" (PVar "$der$a2")) (rf "captureCount" (PVar "$der$a3")) (rf "code" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FunctionCode {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", argumentCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", slotCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", captureCount = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "BytecodeObject" () ((variant "BytecodeObject" (ConNamed (field "isaVersion" (TyCon "Int")) (field "nativeAbiVersion" (TyCon "Int")) (field "moduleName" (TyCon "String")) (field "package" (TyApp (TyCon "Option") (TyCon "String"))) (field "needs" (TyApp (TyCon "List") (TyCon "String"))) (field "siteFiles" (TyApp (TyCon "List") (TyCon "SiteFile"))) (field "constants" (TyApp (TyCon "List") (TyCon "Constant"))) (field "references" (TyApp (TyCon "List") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "List") (TyCon "FunctionCode"))) (field "sites" (TyApp (TyCon "List") (TyCon "SourceSite"))) (field "initializer" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DImpl true "Eq" ((TyCon "BytecodeObject")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$a0")) (rf "nativeAbiVersion" (PVar "$der$a1")) (rf "moduleName" (PVar "$der$a2")) (rf "package" (PVar "$der$a3")) (rf "needs" (PVar "$der$a4")) (rf "siteFiles" (PVar "$der$a5")) (rf "constants" (PVar "$der$a6")) (rf "references" (PVar "$der$a7")) (rf "functions" (PVar "$der$a8")) (rf "sites" (PVar "$der$a9")) (rf "initializer" (PVar "$der$a10"))) false) (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$b0")) (rf "nativeAbiVersion" (PVar "$der$b1")) (rf "moduleName" (PVar "$der$b2")) (rf "package" (PVar "$der$b3")) (rf "needs" (PVar "$der$b4")) (rf "siteFiles" (PVar "$der$b5")) (rf "constants" (PVar "$der$b6")) (rf "references" (PVar "$der$b7")) (rf "functions" (PVar "$der$b8")) (rf "sites" (PVar "$der$b9")) (rf "initializer" (PVar "$der$b10"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))))))))
(DImpl true "Debug" ((TyCon "BytecodeObject")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "BytecodeObject" ((rf "isaVersion" (PVar "$der$a0")) (rf "nativeAbiVersion" (PVar "$der$a1")) (rf "moduleName" (PVar "$der$a2")) (rf "package" (PVar "$der$a3")) (rf "needs" (PVar "$der$a4")) (rf "siteFiles" (PVar "$der$a5")) (rf "constants" (PVar "$der$a6")) (rf "references" (PVar "$der$a7")) (rf "functions" (PVar "$der$a8")) (rf "sites" (PVar "$der$a9")) (rf "initializer" (PVar "$der$a10"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BytecodeObject {")) (ELit (LString " isaVersion = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", nativeAbiVersion = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", moduleName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", package = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", needs = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", siteFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", constants = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", references = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", functions = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", sites = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", initializer = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString " }"))))))))
(DData Public "ObjectFault" () ((variant "ObjectFault" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "ObjectFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ObjectFault" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "ObjectFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ObjectFault ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DImpl true "Display" ((TyCon "ObjectFault")) () ((im "display" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ObjectFault" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ObjectFault ")) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDisplayWrap") (EApp (EVar "$core.display") (EVar "$der$a1")))))))))
(DTypeSig true "formatVersion" (TyCon "Int"))
(DFunDef false "formatVersion" () (ELit (LInt 7)))
(DTypeSig false "numberTag" (TyFun (TyCon "NumberKind") (TyCon "Int")))
(DFunDef false "numberTag" ((PCon "IntBits")) (ELit (LInt 0)))
(DFunDef false "numberTag" ((PCon "FloatBits")) (ELit (LInt 1)))
(DFunDef false "numberTag" ((PCon "U8Bits")) (ELit (LInt 2)))
(DFunDef false "numberTag" ((PCon "U16Bits")) (ELit (LInt 3)))
(DFunDef false "numberTag" ((PCon "U32Bits")) (ELit (LInt 4)))
(DFunDef false "numberTag" ((PCon "U64Bits")) (ELit (LInt 5)))
(DFunDef false "numberTag" ((PCon "I32Bits")) (ELit (LInt 6)))
(DFunDef false "numberTag" ((PCon "I64Bits")) (ELit (LInt 7)))
(DTypeSig false "readNumberKind" (TyApp (TyCon "BP.ByteParser") (TyCon "NumberKind")))
(DFunDef false "readNumberKind" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EMethodRef "deferPure") (EVar "IntBits"))) (arm (PLit (LInt 1)) () (EApp (EMethodRef "deferPure") (EVar "FloatBits"))) (arm (PLit (LInt 2)) () (EApp (EMethodRef "deferPure") (EVar "U8Bits"))) (arm (PLit (LInt 3)) () (EApp (EMethodRef "deferPure") (EVar "U16Bits"))) (arm (PLit (LInt 4)) () (EApp (EMethodRef "deferPure") (EVar "U32Bits"))) (arm (PLit (LInt 5)) () (EApp (EMethodRef "deferPure") (EVar "U64Bits"))) (arm (PLit (LInt 6)) () (EApp (EMethodRef "deferPure") (EVar "I32Bits"))) (arm (PLit (LInt 7)) () (EApp (EMethodRef "deferPure") (EVar "I64Bits"))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown numeric kind"))))))))
(DTypeSig false "readWord" (TyApp (TyCon "BP.ByteParser") (TyCon "Int")))
(DFunDef false "readWord" () (EApp (EApp (EMethodRef "deferMap") (EVar "u32ToInt")) (EVar "BP.leU32")))
(DTypeSig false "readBlob" (TyApp (TyCon "BP.ByteParser") (TyCon "B.Bytes")))
(DFunDef false "readBlob" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "size")) (EApp (EVar "BP.takeBytes") (EVar "size")))))
(DTypeSig false "readText" (TyApp (TyCon "BP.ByteParser") (TyCon "String")))
(DFunDef false "readText" () (EApp (EApp (EVar "$core.deferThen") (EVar "readBlob")) (ELam ((PVar "bytes")) (EMatch (EApp (EVar "B.decodeUtf8") (EVar "bytes")) (arm (PCon "Some" (PVar "text")) () (EApp (EMethodRef "deferPure") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "BP.failWith") (ELit (LString "invalid UTF-8"))))))))
(DTypeSig false "readList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "readList" ((PVar "minimum") (PVar "parser")) (EApp (EVar "BP.ByteParserE") (ELam ((PVar "input") (PVar "at") (PVar "end")) (EApp (EApp (EVar "BP.onOk") (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "readWord")) (EVar "input")) (EVar "at")) (EVar "end"))) (ELam ((PVar "count") (PVar "next")) (EIf (EBinOp ">" (EDictApp "count") (EBinOp "/" (EBinOp "-" (EVar "end") (EVar "next")) (EDictApp "minimum"))) (EApp (EApp (EVar "BP.BErr") (ELit (LString "element count exceeds remaining bytes"))) (EVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "readItems") (EVar "parser")) (EVar "input")) (EVar "end")) (EDictApp "count")) (EVar "next")) (EListLit))))))))
(DTypeSig false "readItems" (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "BP.BResult") (TyApp (TyCon "List") (TyVar "a"))))))))))
(DFunDef false "readItems" ((PVar "parser") (PVar "input") (PVar "end") (PVar "count") (PVar "at") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PVar "count") (PVar "at") (PVar "acc")) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EApp (EApp (EVar "BP.BOk") (EApp (EVar "reverse") (EVar "acc"))) (EVar "at")) (EApp (EApp (EVar "BP.onOk") (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "parser")) (EVar "input")) (EVar "at")) (EVar "end"))) (ELam ((PVar "value") (PVar "next")) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "next")) (EBinOp "::" (EVar "value") (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EDictApp "count")) (EVar "at")) (EVar "acc"))))
(DTypeSig false "readSwitchArm" (TyApp (TyCon "BP.ByteParser") (TyCon "SwitchArm")))
(DFunDef false "readSwitchArm" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "key")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "target")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "SwitchArm") (EVar "key")) (EVar "target"))))))))
(DTypeSig false "readConstant" (TyApp (TyCon "BP.ByteParser") (TyCon "Constant")))
(DFunDef false "readConstant" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readNumberKind")) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.deferThen") (EVar "BP.leU64")) (ELam ((PVar "bits")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "NumberConstant") (EVar "kind")) (EVar "bits")))))))) (arm (PLit (LInt 1)) () (EApp (EApp (EMethodRef "deferMap") (EVar "TextConstant")) (EVar "readText"))) (arm (PLit (LInt 2)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "scalar")) (EIf (EBinOp "||" (EBinOp ">" (EVar "scalar") (ELit (LInt 1114111))) (EBinOp "&&" (EBinOp ">=" (EVar "scalar") (ELit (LInt 55296))) (EBinOp "<=" (EVar "scalar") (ELit (LInt 57343))))) (EApp (EVar "BP.failWith") (ELit (LString "invalid Unicode scalar"))) (EApp (EMethodRef "deferPure") (EApp (EVar "CharConstant") (EVar "scalar"))))))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "value")) (EMatch (EApp (EVar "u8ToInt") (EVar "value")) (arm (PLit (LInt 0)) () (EApp (EMethodRef "deferPure") (EApp (EVar "BoolConstant") (EVar "False")))) (arm (PLit (LInt 1)) () (EApp (EMethodRef "deferPure") (EApp (EVar "BoolConstant") (EVar "True")))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "invalid boolean")))))))) (arm (PLit (LInt 4)) () (EApp (EMethodRef "deferPure") (EVar "UnitConstant"))) (arm (PLit (LInt 5)) () (EApp (EApp (EMethodRef "deferMap") (EVar "ConstructorConstant")) (EVar "readWord"))) (arm (PLit (LInt 6)) () (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 8))) (EVar "readSwitchArm"))) (ELam ((PVar "arms")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "fallback")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "SwitchConstant") (EVar "arms")) (EVar "fallback")))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown constant tag"))))))))
(DTypeSig false "readReference" (TyApp (TyCon "BP.ByteParser") (TyCon "Reference")))
(DFunDef false "readReference" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EApp (EMethodRef "deferMap") (EVar "BytecodeFunction")) (EVar "readWord"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arity")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "NativeFunction") (EVar "moduleName")) (EVar "name")) (EVar "arity")))))))))) (arm (PLit (LInt 2)) () (EApp (EApp (EMethodRef "deferMap") (EVar "RuntimeExtern")) (EVar "readText"))) (arm (PLit (LInt 3)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "TypeReference") (EVar "moduleName")) (EVar "name")))))))) (arm (PLit (LInt 4)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "typeRef")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "ordinal")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arity")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EVar "ConstructorReference") (EVar "typeRef")) (EVar "name")) (EVar "ordinal")) (EVar "arity")))))))))))) (arm (PLit (LInt 5)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "requirements")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "slots")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryReference") (EVar "interfaceKey")) (EVar "instance")) (EVar "supers")) (EVar "requirements")) (EVar "slots")))))))))))))) (arm (PLit (LInt 6)) () (EApp (EApp (EMethodRef "deferMap") (EVar "GlobalDefinition")) (EVar "readText"))) (arm (PLit (LInt 7)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "GlobalImport") (EVar "moduleName")) (EVar "name")))))))) (arm (PLit (LInt 8)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "prerequisites")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryDefinition") (EVar "interfaceKey")) (EVar "instance")) (EVar "methods")) (EVar "supers")) (EVar "prerequisites")))))))))))))) (arm (PLit (LInt 9)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "interfaceKey")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "instance")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readWord"))) (ELam ((PVar "methods")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "supers")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "prerequisites")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "DictionaryTemplate") (EVar "interfaceKey")) (EVar "instance")) (EVar "methods")) (EVar "supers")) (EVar "prerequisites")))))))))))))) (arm (PLit (LInt 10)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "identity")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EVar "TypeDefinition") (EVar "moduleName")) (EVar "name")) (EVar "identity")))))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown reference tag"))))))))
(DTypeSig false "readFunction" (TyApp (TyCon "BP.ByteParser") (TyCon "FunctionCode")))
(DFunDef false "readFunction" () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "arguments")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "slots")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "captures")) (EApp (EApp (EVar "$core.deferThen") (EVar "readBlob")) (ELam ((PVar "code")) (EIf (EBinOp ">" (EVar "arguments") (EVar "slots")) (EApp (EVar "BP.failWith") (ELit (LString "argument prefix exceeds frame slots"))) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EVar "name")) (EVar "arguments")) (EVar "slots")) (EVar "captures")) (EVar "code")))))))))))))))
(DTypeSig false "readSite" (TyApp (TyCon "BP.ByteParser") (TyCon "SourceSite")))
(DFunDef false "readSite" () (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EMethodRef "deferPure") (EVar "NoSourceSite"))) (arm (PLit (LInt 1)) () (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "column")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "endLine")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "endColumn")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "file") (ELit (LString ""))) (EBinOp "==" (EVar "line") (ELit (LInt 0)))) (EBinOp "<" (EVar "endLine") (EVar "line"))) (EBinOp "&&" (EBinOp "==" (EVar "endLine") (EVar "line")) (EBinOp "<" (EVar "endColumn") (EVar "column")))) (EApp (EVar "BP.failWith") (ELit (LString "source site needs a file and ordered positive range"))) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EVar "SourceSite") (EVar "file")) (EVar "line")) (EVar "column")) (EVar "endLine")) (EVar "endColumn"))))))))))))))) (arm PWild () (EApp (EVar "BP.failWith") (ELit (LString "unknown source site tag"))))))))
(DTypeSig false "readTagged" (TyFun (TyApp (TyCon "BP.ByteParser") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "readTagged" ((PVar "payload") (PVar "fault")) (EApp (EApp (EVar "$core.deferThen") (EVar "BP.anyByte")) (ELam ((PVar "tag")) (EMatch (EApp (EVar "u8ToInt") (EVar "tag")) (arm (PLit (LInt 0)) () (EApp (EMethodRef "deferPure") (EVar "None"))) (arm (PLit (LInt 1)) () (EApp (EApp (EMethodRef "deferMap") (EVar "Some")) (EVar "payload"))) (arm PWild () (EApp (EVar "BP.failWith") (EVar "fault")))))))
(DTypeSig false "readInitializer" (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "readInitializer" () (EApp (EApp (EVar "readTagged") (EVar "readWord")) (ELit (LString "invalid initializer tag"))))
(DTypeSig false "readPackage" (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readPackage" () (EApp (EApp (EVar "readTagged") (EVar "readText")) (ELit (LString "invalid package tag"))))
(DTypeSig false "readSiteFile" (TyApp (TyCon "BP.ByteParser") (TyCon "SiteFile")))
(DFunDef false "readSiteFile" () (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "id")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "id") (ELit (LInt 0))) (EBinOp ">=" (EVar "id") (ELit (LInt 65536)))) (EBinOp "==" (EVar "path") (ELit (LString "")))) (EApp (EVar "BP.failWith") (ELit (LString "site file needs a 16-bit id and a path"))) (EApp (EMethodRef "deferPure") (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "path")))))))))
(DTypeSig false "readSiteFiles" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "BP.ByteParser") (TyApp (TyCon "List") (TyCon "SiteFile")))))
(DFunDef false "readSiteFiles" ((PCon "None")) (EApp (EMethodRef "deferPure") (EListLit)))
(DFunDef false "readSiteFiles" ((PCon "Some" PWild)) (EApp (EApp (EVar "readList") (ELit (LInt 8))) (EVar "readSiteFile")))
(DTypeSig false "readObject" (TyApp (TyCon "BP.ByteParser") (TyCon "BytecodeObject")))
(DFunDef false "readObject" () (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 77)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 68)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 75)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "BP.byte") (ELit (LInt 66)))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "version")) (EIf (EBinOp "/=" (EVar "version") (EVar "formatVersion")) (EApp (EVar "BP.failWith") (ELit (LString "unsupported bytecode object format"))) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "isa")) (EApp (EApp (EVar "$core.deferThen") (EVar "readWord")) (ELam ((PVar "abi")) (EApp (EApp (EVar "$core.deferThen") (EVar "readText")) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.deferThen") (EVar "readPackage")) (ELam ((PVar "package")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 4))) (EVar "readText"))) (ELam ((PVar "needs")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "readSiteFiles") (EVar "package"))) (ELam ((PVar "siteFiles")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 1))) (EVar "readConstant"))) (ELam ((PVar "constants")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 5))) (EVar "readReference"))) (ELam ((PVar "references")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 20))) (EVar "readFunction"))) (ELam ((PVar "functions")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "readList") (ELit (LInt 1))) (EVar "readSite"))) (ELam ((PVar "sites")) (EApp (EApp (EVar "$core.deferThen") (EVar "readInitializer")) (ELam ((PVar "initializer")) (EApp (EMethodRef "deferPure") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "BytecodeObject") (EVar "isa")) (EVar "abi")) (EVar "moduleName")) (EVar "package")) (EVar "needs")) (EVar "siteFiles")) (EVar "constants")) (EVar "references")) (EVar "functions")) (EVar "sites")) (EVar "initializer")))))))))))))))))))))))))))))))))))))
(DTypeSig true "decodeObject" (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "BytecodeObject"))))
(DFunDef false "decodeObject" ((PVar "bytes")) (EMatch (EApp (EApp (EApp (EApp (EVar "BP.runFrom") (EVar "readObject")) (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "bytes"))) (arm (PCon "BP.BErr" (PVar "message") (PVar "at")) () (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (EVar "at")) (EVar "message")))) (arm (PCon "BP.BOk" (PVar "object") (PVar "end")) () (EIf (EBinOp "==" (EVar "end") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "Ok") (EVar "object")) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (EVar "end")) (ELit (LString "trailing bytes"))))))))
(DTypeSig false "writeWord" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeWord" ((PVar "builder") (PVar "value")) (EIf (EBinOp "||" (EBinOp "<" (EVar "value") (ELit (LInt 0))) (EBinOp ">" (EVar "value") (ELit (LInt 4294967295)))) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (ELit (LInt 0))) (ELit (LString "field does not fit u32")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "BB.emitU32LE") (EApp (EVar "u32Truncate") (EVar "value"))) (EVar "builder"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "writeBlob" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "B.Bytes") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeBlob" ((PVar "builder") (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "BB.emitBytes") (EVar "bytes")) (EVar "builder")) (EApp (EVar "Ok") (ELit LUnit))))))
(DTypeSig false "writeText" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeText" ((PVar "builder") (PVar "text")) (EApp (EApp (EVar "writeBlob") (EVar "builder")) (EApp (EVar "B.encodeUtf8") (EVar "text"))))
(DTypeSig false "writeList" (TyFun (TyCon "BB.Builder") (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeList" ((PVar "builder") (PVar "write") (PVar "values")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EApp (EMethodRef "length") (EVar "values")))) (ELam (PWild) (EApp (EApp (EVar "writeItems") (EVar "write")) (EVar "values")))))
(DTypeSig false "writeItems" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeItems" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeItems" ((PVar "write") (PCons (PVar "value") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "write") (EVar "value"))) (ELam (PWild) (EApp (EApp (EVar "writeItems") (EVar "write")) (EVar "rest")))))
(DTypeSig false "writeTag" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "writeTag" ((PVar "builder") (PVar "tag")) (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "u8Truncate") (EVar "tag"))) (EVar "builder")))
(DTypeSig false "writeSwitchArm" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SwitchArm") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSwitchArm" ((PVar "builder") (PCon "SwitchArm" (PVar "key") (PVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "key"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "target")))))
(DTypeSig false "writeConstant" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Constant") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "NumberConstant" (PVar "kind") (PVar "bits"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (EApp (EVar "numberTag") (EVar "kind")))) (DoLet false false PWild (EApp (EApp (EVar "BB.emitU64LE") (EVar "bits")) (EVar "builder"))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "TextConstant" (PVar "text"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "text")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "CharConstant" (PVar "scalar"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "scalar")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "BoolConstant" (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (EIf (EVar "value") (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "UnitConstant")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 4)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "ConstructorConstant" (PVar "reference"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "reference")))))
(DFunDef false "writeConstant" ((PVar "builder") (PCon "SwitchConstant" (PVar "arms") (PVar "fallback"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 6))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSwitchArm") (EVar "builder"))) (EVar "arms"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "fallback"))))))
(DTypeSig false "writeReference" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Reference") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "BytecodeFunction" (PVar "index"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "writeWord") (EVar "builder")) (EMethodRef "index")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "NativeFunction" (PVar "moduleName") (PVar "name") (PVar "arity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "arity"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "RuntimeExtern" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "TypeReference" (PVar "moduleName") (PVar "name"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 3))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "TypeDefinition" (PVar "moduleName") (PVar "name") (PVar "identity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 10))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "identity"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "ConstructorReference" (PVar "typeRef") (PVar "name") (PVar "ordinal") (PVar "arity"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 4))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "typeRef"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "ordinal"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "arity"))))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryReference" (PVar "interfaceKey") (PVar "instance") (PVar "supers") (PVar "requirements") (PVar "slots"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 5))) (ELet false PWild (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey")) (ELet false PWild (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance")) (ELet false PWild (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "supers")) (ELet false PWild (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "requirements")) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "slots"))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "GlobalDefinition" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name")))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "GlobalImport" (PVar "moduleName") (PVar "name"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 7))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "name"))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryDefinition" (PVar "interfaceKey") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 8))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "prerequisites"))))))))))))
(DFunDef false "writeReference" ((PVar "builder") (PCon "DictionaryTemplate" (PVar "interfaceKey") (PVar "instance") (PVar "methods") (PVar "supers") (PVar "prerequisites"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 9))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "interfaceKey"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "instance"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeWord") (EVar "builder"))) (EVar "methods"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "prerequisites"))))))))))))
(DTypeSig false "writeFunction" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "FunctionCode") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeFunction" ((PVar "builder") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EFieldAccess (EVar "entry") "name"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "argumentCount"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "slotCount"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "entry") "captureCount"))) (ELam (PWild) (EApp (EApp (EVar "writeBlob") (EVar "builder")) (EFieldAccess (EVar "entry") "code")))))))))))
(DTypeSig false "writeSite" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SourceSite") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSite" ((PVar "builder") (PCon "NoSourceSite")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeSite" ((PVar "builder") (PCon "SourceSite" (PVar "file") (PVar "line") (PVar "column") (PVar "endLine") (PVar "endColumn"))) (ELet false PWild (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "file"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "line"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "column"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "endLine"))) (ELam (PWild) (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "endColumn"))))))))))))
(DTypeSig false "writeSiteFile" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "SiteFile") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeSiteFile" ((PVar "builder") (PCon "SiteFile" (PVar "id") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "id"))) (ELam (PWild) (EApp (EApp (EVar "writeText") (EVar "builder")) (EVar "path")))))
(DTypeSig false "writeSiteFiles" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "SiteFile")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeSiteFiles" (PWild (PCon "None") (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeSiteFiles" (PWild (PCon "None") PWild) (EApp (EVar "Err") (EApp (EApp (EVar "ObjectFault") (ELit (LInt 0))) (ELit (LString "site files without a package")))))
(DFunDef false "writeSiteFiles" ((PVar "builder") (PCon "Some" PWild) (PVar "files")) (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSiteFile") (EVar "builder"))) (EVar "files")))
(DTypeSig false "writeTagged" (TyFun (TyFun (TyCon "BB.Builder") (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))) (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit"))))))
(DFunDef false "writeTagged" (PWild (PVar "builder") (PCon "None")) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))
(DFunDef false "writeTagged" ((PVar "write") (PVar "builder") (PCon "Some" (PVar "value"))) (EBlock (DoExpr (EApp (EApp (EVar "writeTag") (EVar "builder")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "write") (EVar "builder")) (EVar "value")))))
(DTypeSig false "writeInitializer" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writeInitializer" () (EApp (EVar "writeTagged") (EVar "writeWord")))
(DTypeSig false "writePackage" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "Unit")))))
(DFunDef false "writePackage" () (EApp (EVar "writeTagged") (EVar "writeText")))
(DTypeSig true "encodeObject" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "ObjectFault")) (TyCon "B.Bytes"))))
(DFunDef false "encodeObject" ((PVar "object")) (ELet false (PVar "builder") (EApp (EVar "BB.new") (ELit LUnit)) (ELet false PWild (EApp (EApp (EVar "BB.emitBytes") (EApp (EVar "B.encodeUtf8") (ELit (LString "MDKB")))) (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EVar "formatVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "object") "isaVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeWord") (EVar "builder")) (EFieldAccess (EVar "object") "nativeAbiVersion"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeText") (EVar "builder")) (EFieldAccess (EVar "object") "moduleName"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writePackage") (EVar "builder")) (EFieldAccess (EVar "object") "package"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeText") (EVar "builder"))) (EFieldAccess (EVar "object") "needs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeSiteFiles") (EVar "builder")) (EFieldAccess (EVar "object") "package")) (EFieldAccess (EVar "object") "siteFiles"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeConstant") (EVar "builder"))) (EFieldAccess (EVar "object") "constants"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeReference") (EVar "builder"))) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeFunction") (EVar "builder"))) (EFieldAccess (EVar "object") "functions"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeList") (EVar "builder")) (EApp (EVar "writeSite") (EVar "builder"))) (EFieldAccess (EVar "object") "sites"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeInitializer") (EVar "builder")) (EFieldAccess (EVar "object") "initializer"))) (ELam (PWild) (ELet false (PVar "bytes") (EApp (EVar "BB.buildBytes") (EVar "builder")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeObject") (EVar "bytes"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "bytes"))))))))))))))))))))))))))))))))
