# META
source_lines=1574
stages=DESUGAR,MARK
# SOURCE
-- Receipts are reusable values: their presence in a buffer, rather than the
-- history of writes to that buffer, determines which calls are authorized.
import backend.llvm_symbols.{
  CallConvention(..),
  callConventionText,
  LlvmSymbol(..),
  ModuleScope(..),
  registryScope,
  LlvmParam(..),
  Prototype(..),
  CallShape(..),
  SymbolRegistry,
  SymbolDefect(..),
  SymbolDeclaration(..),
  SymbolLinkage(..),
  checkCall,
  symbolName,
  declarations,
  isExcused,
  isReferenced,
}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omLookup, omHasKey, omKeys, omFromNames,
  omFromPairs, omMapValues
}
import list.{indexed}
import map.{foldWithKey, values}
import support.symbol_origin.{SymbolOrigin(..)}
import support.util.{joinWith, reverseL}
import support.scc.{tarjanSCCs}
import string.{splitOnce, startsWith}

public export data CallModifier =
  | OrdinaryCall
  | TailCall
  | MustTailCall
  | NoTailCall
  deriving (Eq, Debug)

-- Closed output and previously justified gaps are distinct audit obligations.
-- lint-disable-next-line rule-clone-type
public export data CoveragePolicy =
  | ClosedOutput
  | RecordedGaps (List LlvmSymbol)

data Token = Token String Bool SymbolOrigin

-- What `scan` reads: an instruction's own text (no receipts), a module in full,
-- or a module for the verdict alone, which omits tokens the audit cannot fail
-- on: an inert line's, and every token of a receipt but its global names.
data ScanMode = Instruction | Module | Verdict deriving (Eq)
-- `text` is the instruction as emitted and as its marker encloses it; `output` is
-- what the module's text carries in its place, which differs from `text` only
-- for a call of a function `fastDefines` chose. `caller` is the define the call
-- sits in.
data Receipt = Receipt {
  text : String,
  output : String,
  sym : Option LlvmSymbol,
  shape : CallShape,
  modifier : CallModifier,
  origin : SymbolOrigin,
  brief : List Token,
  caller : String,
}

-- The receipts written so far, and the define being written now.
export data CallCoverage = CallCoverage Int (OrdMap Receipt) String

export
emptyCoverage : CallCoverage
-- Empty ledgers have distinct nominal receipt types on the two targets.
-- lint-disable-next-line rule-duplicate-body
emptyCoverage = CallCoverage 0 omEmpty ""

-- The coverage with [name] as the define that later calls sit in.
export
enterDefine : String -> CallCoverage -> CallCoverage
enterDefine name (CallCoverage next entries _) = CallCoverage next entries name

export
currentDefine : CallCoverage -> String
currentDefine (CallCoverage _ _ name) = name

moduleOrigin : SymbolOrigin
-- The no-binding origin keeps the documented physical diagnostic sentinel.
-- lint-disable-next-line rule-duplicate-body
moduleOrigin = SymbolOrigin "module" "" 0 0

modifierText : CallModifier -> String
modifierText OrdinaryCall = ""
modifierText TailCall = "tail "
modifierText MustTailCall = "musttail "
modifierText NoTailCall = "notail "

export
checkedCall : SymbolRegistry ->
  CallModifier ->
  LlvmSymbol ->
  String ->
  List (String, String) ->
  SymbolOrigin ->
  CallCoverage ->
  Result SymbolDefect (SymbolRegistry, CallCoverage, String)
checkedCall reg modifier = checkedCallWithConvention reg modifier CCall

export
checkedCallWithConvention : SymbolRegistry ->
  CallModifier ->
  CallConvention ->
  LlvmSymbol ->
  String ->
  List (String, String) ->
  SymbolOrigin ->
  CallCoverage ->
  Result SymbolDefect (SymbolRegistry, CallCoverage, String)
checkedCallWithConvention reg modifier convention sym ret ops origin (CallCoverage next entries caller) =
  do
    let shape = CallShape convention ret (map fst ops)
    reg2 <- checkCall sym shape origin reg
    let arguments =
      joinWith ", " (map ((ty, operand) => "\{ty} \{operand}") ops)
    let text =
      "\{modifierText modifier}call \{callConventionText convention}\{ret} @\{symbolName sym}(\{arguments})"
    tokens <- match rawTokens text
      Err (UncheckedText reason _) => Err (UncheckedText reason origin)
      result => result
    if callFacts tokens
      /= [
        CallFact
          modifier
          (Some convention)
          (canonicalName ("@" ++ symbolName sym)),
      ] then
      Err
        (UncheckedText
          "checked instruction must contain exactly one matching named call"
          origin)
    else
      let key = intToString next
      let receipt = Receipt {
        text = text,
        output = text,
        sym = Some sym,
        shape = shape,
        modifier = modifier,
        origin = origin,
        brief = briefTokens tokens,
        caller = caller,
      }
      Ok (
        reg2,
        CallCoverage (next + 1) (omInsert key receipt entries) caller,
        "\u{1e}L\{key}:\{text}\u{1f}",
      )

-- A closure code pointer has the native word ABI. Its dynamic target cannot
-- enter the symbol registry, but its call and modifier still need a receipt.
export
checkedClosureCall : CallModifier ->
  String ->
  List String ->
  SymbolOrigin ->
  CallCoverage ->
  Result SymbolDefect (CallCoverage, String)
checkedClosureCall modifier pointer words =
  checkedNativeIndirectCall
    modifier
    pointer
    "i64"
    (map (word => ("i64", word)) words)

export
checkedNativeIndirectCall : CallModifier ->
  String ->
  String ->
  List (String, String) ->
  SymbolOrigin ->
  CallCoverage ->
  Result SymbolDefect (CallCoverage, String)
checkedNativeIndirectCall modifier pointer ret ops origin (CallCoverage next entries caller) =
  do
    let arguments = joinWith ", " (map ((ty, value) => "\{ty} \{value}") ops)
    let text =
      "\{modifierText modifier}call tailcc \{ret} \{pointer}(\{arguments})"
    tokens <- rawTokens text
    pointerTokens <- rawTokens pointer
    if map tokenText pointerTokens /= [pointer]
      || not (isLocal pointer)
      || not (isEmpty (callFacts tokens))
      || count
          (token =>
            let text = tokenText token
            text == "call" || text == "invoke" || text == "callbr")
          tokens
        /= 1 then
      Err
        (UncheckedText
          "native indirect call requires one local code pointer"
          origin)
    else
      let key = intToString next
      let receipt = Receipt {
        text = text,
        output = text,
        sym = None,
        shape = CallShape TailCC ret (map fst ops),
        modifier = modifier,
        origin = origin,
        brief = briefTokens tokens,
        caller = caller,
      }
      Ok (
        CallCoverage (next + 1) (omInsert key receipt entries) caller,
        "\u{1e}L\{key}:\{text}\u{1f}",
      )

byte : ByteBlock -> Int -> Int
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
byte bytes i =
  if i < 0 || i >= byteBlockLength bytes then -1 else byteBlockGetUnsafe i bytes

space : Int -> Bool
space c = c == 0 || c == 32 || c == 9 || c == 10 || c == 13

punct : Int -> Bool
punct c =
  c == 40
    || c == 41
    || c == 91
    || c == 93
    || c == 123
    || c == 125
    || c == 60
    || c == 62
    || c == 44
    || c == 61
    || c == 58
    || c == 42

boundary : Int -> Bool
boundary c = c == -1 || space c || punct c || c == 59

tokenSlice : Int -> Int -> Int -> String -> String
tokenSlice 40 _ _ _ = "("
tokenSlice 41 _ _ _ = ")"
tokenSlice 91 _ _ _ = "["
tokenSlice 93 _ _ _ = "]"
tokenSlice 123 _ _ _ = "{"
tokenSlice 125 _ _ _ = "}"
tokenSlice 60 _ _ _ = "<"
tokenSlice 62 _ _ _ = ">"
tokenSlice 44 _ _ _ = ","
tokenSlice 61 _ _ _ = "="
tokenSlice 58 _ _ _ = ":"
tokenSlice 42 _ _ _ = "*"
tokenSlice _ start end text = stringSliceBytes start end text

wordEnd : ByteBlock -> Int -> Int
wordEnd bytes i =
  let c = byte bytes i
  if c >= 97 && c <= 122
    || c >= 65 && c <= 90
    || c >= 48 && c <= 57
    || c == 95 then
    wordEnd bytes (i + 1)
  else if c == -1
    || space c
    || punct c
    || c == 59
    || c == 34
    || c == 30
    || c == 31 then
    i
  else
    wordEnd bytes (i + 1)

quotedEnd : ByteBlock -> Int -> Result SymbolDefect Int
quotedEnd bytes i = match byte bytes i
  c if c == -1 => Err (UncheckedText "unterminated quoted text" moduleOrigin)
  34 => Ok (i + 1)
  92 =>
    if byte bytes (i + 1) == -1 then
      Err (UncheckedText "unterminated escape" moduleOrigin)
    else
      quotedEnd bytes (i + 2)
  _ => quotedEnd bytes (i + 1)

lineEnd : ByteBlock -> Int -> Int
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
lineEnd bytes i =
  let c = byte bytes i
  if c == -1 || c == 10 || c == 13 then i else lineEnd bytes (i + 1)

keyEnd : ByteBlock -> Int -> Int
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
keyEnd bytes i =
  let c = byte bytes i
  if c >= 48 && c <= 57 then keyEnd bytes (i + 1) else i

prependChecked : List Token -> SymbolOrigin -> List Token -> List Token
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
prependChecked [] _ acc = acc
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
prependChecked ((Token text _ _) :: rest) origin acc =
  prependChecked rest origin (Token text True origin :: acc)

rawTokens : String -> Result SymbolDefect (List Token)
-- Target-local scanners retain independent token and receipt operations.
-- lint-disable-next-line rule-duplicate-body
rawTokens text = do
  (tokens, _) <- scan
    text
    (byteBlockFromString text)
    omEmpty
    Instruction
    None
    0
    0
    []
    []
  Ok tokens

-- Byte offsets avoid a Unicode prefix walk at every token. Each copied slice
-- is disjoint; receipt comparison reads only that occurrence's exact bytes.
scan : String ->
  ByteBlock ->
  OrdMap Receipt ->
  ScanMode ->
  Option (SymbolRegistry, OrdMap Expected) ->
  Int ->
  Int ->
  List Token ->
  List String ->
  Result SymbolDefect (List Token, String)
-- Bound: a where-local go would take 9 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
scan text bytes entries mode registry i copied tokens chunks =
  let c = byte bytes i
  if c == -1 then
    Ok (
      reverseL tokens,
      joinWith "" (reverseL (stringSliceBytes copied i text :: chunks)),
    )
  else if c == 30 then
    if mode == Instruction
      || byte bytes (i + 1) /= 76
      || not (boundary (byte bytes (i - 1))) then
      Err (UncheckedText "malformed or nested receipt" moduleOrigin)
    else
      let endKey = keyEnd bytes (i + 2)
      let key = stringSliceBytes (i + 2) endKey text
      if key == "" || byte bytes endKey /= 58 then
        Err (UncheckedText "malformed receipt key" moduleOrigin)
      else match omLookup key entries
        None => Err (UncheckedText "unknown receipt" moduleOrigin)
        Some receipt =>
          let start = endKey + 1
          let end = start + stringByteLength receipt.text
          if end >= byteBlockLength bytes
            || byte bytes end /= 31
            || not (boundary (byte bytes (end + 1))) then
            Err (UncheckedText "changed or unterminated receipt" receipt.origin)
          else if stringSliceBytes start end text /= receipt.text then
            Err (UncheckedText "changed receipt text" receipt.origin)
          else match recheck registry receipt
            Err d => Err d
            Ok _ => match receiptTokens mode receipt
              Err d => Err d
              Ok written =>
                scan
                  text
                  bytes
                  entries
                  mode
                  registry
                  (end + 1)
                  (end + 1)
                  (prependChecked written receipt.origin tokens)
                  (receipt.output :: stringSliceBytes copied i text :: chunks)
  else if c == 31 then
    Err (UncheckedText "unmatched receipt end" moduleOrigin)
  else if space c then
    let next =
      if c == 10 && mode == Verdict then inertLineEnd bytes (i + 1) else i + 1
    scan text bytes entries mode registry next copied tokens chunks
  else if c == 59 then
    let end = lineEnd bytes i
    if mode == Instruction && end == byteBlockLength bytes then
      Err (UncheckedText "receipt ends inside a line comment" moduleOrigin)
    else
      scan text bytes entries mode registry end copied tokens chunks
  else if c == 34 then do
    end <- quotedEnd bytes (i + 1)
    scan
      text
      bytes
      entries
      mode
      registry
      end
      copied
      (Token "\"\"" False moduleOrigin :: tokens)
      chunks
  else if (c == 64 || c == 37) && byte bytes (i + 1) == 34 then do
    end <- quotedEnd bytes (i + 2)
    if c == 64 && end == i + 3 then
      Err
        (UncheckedText
          "empty global name requests implicit LLVM numbering"
          moduleOrigin)
    else
      scan
        text
        bytes
        entries
        mode
        registry
        end
        copied
        (Token (canonicalName (stringSliceBytes i end text)) False moduleOrigin
          :: tokens)
        chunks
  else
    let end = if punct c then i + 1 else wordEnd bytes i
    scan
      text
      bytes
      entries
      mode
      registry
      end
      copied
      (Token
          (if c == 64 then
            canonicalName (stringSliceBytes i end text)
          else
            tokenSlice c i end text)
          False
          moduleOrigin
        :: tokens)
      chunks

receiptTokens : ScanMode -> Receipt -> Result SymbolDefect (List Token)
receiptTokens Verdict receipt = Ok receipt.brief
receiptTokens _ receipt = rawTokens receipt.output

-- An instruction's share of a verdict: that it is a call, and the globals it
-- names.
briefTokens : List Token -> List Token
briefTokens tokens =
  Token "call" False moduleOrigin
    :: filter (token => isGlobal (tokenText token)) tokens

-- [start] unless an inert line begins there, else that line's newline. An inert
-- line is indented, balances its parentheses, and holds no global name, quote,
-- receipt, call or header word, so no verdict can turn on its tokens.
inertLineEnd : ByteBlock -> Int -> Int
inertLineEnd bytes start =
  if byte bytes start == 32 && byte bytes (start + 1) == 32 then
    let end = inertEnd bytes start 0
    if end < 0 then start else end
  else
    start

-- The newline ending an inert line, or -1 when the line is not inert.
inertEnd : ByteBlock -> Int -> Int -> Int
inertEnd bytes i depth =
  let c = byte bytes i
  if c == -1 || c == 10 then
    if depth == 0 then i else -1
  else if c == 64 || c == 33 || c == 34 || c == 30 || c == 31 then
    -1
  else if c == 40 then
    inertEnd bytes (i + 1) (depth + 1)
  else if c == 41 then
    if depth == 0 then -1 else inertEnd bytes (i + 1) (depth - 1)
  else if opensAuditedWord bytes i c then
    -1
  else
    inertEnd bytes (i + 1) depth

-- Whether `call`, `callbr`, `invoke`, `tail`, `define` or `declare` may start
-- at [i], judged by its first bytes.
opensAuditedWord : ByteBlock -> Int -> Int -> Bool
opensAuditedWord bytes i 99 =
  byte bytes (i + 1) == 97
    && byte bytes (i + 2) == 108
    && byte bytes (i + 3) == 108
opensAuditedWord bytes i 105 =
  byte bytes (i + 1) == 110 && byte bytes (i + 2) == 118
opensAuditedWord bytes i 116 =
  byte bytes (i + 1) == 97
    && byte bytes (i + 2) == 105
    && byte bytes (i + 3) == 108
opensAuditedWord bytes i 100 = byte bytes (i + 1) == 101
opensAuditedWord _ _ _ = False

recheck : Option (SymbolRegistry, OrdMap Expected) ->
  Receipt ->
  Result SymbolDefect Unit
recheck None _ = Ok ()
recheck (Some (reg, expected)) receipt = match receipt.sym
  None => Ok ()
  Some sym =>
    let actual = match omLookup (canonicalName ("@" ++ symbolName sym)) expected
      Some (Expected actual _ _ _) => actual
      None => sym
    map (_ => ()) (checkCall actual receipt.shape receipt.origin reg)

tokenText : Token -> String
tokenText (Token text _ _) = text

hex : Int -> Int
hex c
  | c >= 48 && c <= 57 = c - 48
  | c >= 65 && c <= 70 = c - 55
  | c >= 97 && c <= 102 = c - 87
  | otherwise = -1

nameBytes : ByteBlock -> Int -> List Int -> List Int
nameBytes bytes i acc =
  if i >= byteBlockLength bytes - 1 then
    reverseL acc
  else if byte bytes i == 92
    && hex (byte bytes (i + 1)) >= 0
    && hex (byte bytes (i + 2)) >= 0 then
    nameBytes
      bytes
      (i + 3)
      (hex (byte bytes (i + 1)) * 16 + hex (byte bytes (i + 2)) :: acc)
  else
    nameBytes bytes (i + 1) (byte bytes i :: acc)

sameBytes : ByteBlock -> List Int -> Int -> Bool
sameBytes bytes [] i = i == byteBlockLength bytes
sameBytes bytes (c :: rest) i =
  byte bytes i == c && sameBytes bytes rest (i + 1)

escapedNameBytes : ByteBlock -> Int -> List String -> String
escapedNameBytes bytes i acc =
  if i >= byteBlockLength bytes then
    joinWith "" (reverseL acc)
  else
    let c = byte bytes i
    let digits = "0123456789abcdef"
    let hi = stringSlice (c / 16) (c / 16 + 1) digits
    let lo = stringSlice (c % 16) (c % 16 + 1) digits
    escapedNameBytes bytes (i + 1) ("\\\{hi}\{lo}" :: acc)

decimalTail : ByteBlock -> Int -> Bool
decimalTail bytes i =
  if i >= byteBlockLength bytes then
    True
  else
    byte bytes i >= 48 && byte bytes i <= 57 && decimalTail bytes (i + 1)

zeroEnd : ByteBlock -> Int -> Int
zeroEnd bytes i =
  if i < byteBlockLength bytes - 1 && byte bytes i == 48 then
    zeroEnd bytes (i + 1)
  else
    i

-- Quoted names are byte strings; numeric slots and invalid UTF-8 need disjoint
-- keys. The private colon-bearing tags cannot be lexical global identifiers.
canonicalName : String -> String
canonicalName name =
  if startsWith "@\"" name then
    let decoded = nameBytes (byteBlockFromString name) 2 []
    let bytes = byteBlockFromIntArray (arrayFromList decoded)
    let value = byteBlockToString bytes
    if sameBytes (byteBlockFromString value) decoded 0 then
      "@" ++ value
    else
      "!llvm-id:" ++ escapedNameBytes bytes 0 []
  else if startsWith "@" name then
    let first = stringSlice 1 2 name
    if first >= "0" && first <= "9" then
      let bytes = byteBlockFromString name
      if decimalTail bytes 1 then
        "!llvm-slot:"
          ++ stringSliceBytes (zeroEnd bytes 1) (byteBlockLength bytes) name
      else
        name
    else
      name
  else
    name

isGlobal : String -> Bool
isGlobal s =
  startsWith "@" s
    || startsWith "!" s
      && (startsWith "!llvm-id:" s || startsWith "!llvm-slot:" s)

needsQuotes : ByteBlock -> Int -> Bool
needsQuotes bytes i =
  if i >= byteBlockLength bytes then
    byteBlockLength bytes == 0
  else
    let c = byte bytes i
    let digit = c >= 48 && c <= 57
    let letter = c >= 65 && c <= 90 || c >= 97 && c <= 122
    if i == 0 && digit
      || not (digit || letter || c == 36 || c == 45 || c == 46 || c == 95) then
      True
    else
      needsQuotes bytes (i + 1)

needsEscape : ByteBlock -> Int -> Bool
needsEscape bytes i =
  if i >= byteBlockLength bytes then
    False
  else
    let c = byte bytes i
    c < 32 || c == 127 || c == 34 || c == 92 || needsEscape bytes (i + 1)

-- Render a real LLVM spelling, escaping controls rather than leaking receipt
-- bytes from a quoted identifier into a diagnostic.
errorName : String -> String
errorName name =
  if startsWith "!llvm-id:" name then
    "\"" ++ stringSlice 9 (stringLength name) name ++ "\""
  else if startsWith "!llvm-slot:" name then
    stringSlice 11 (stringLength name) name
  else
    let value = stringSlice 1 (stringLength name) name
    let bytes = byteBlockFromString value
    if needsEscape bytes 0 then
      "\"" ++ escapedNameBytes bytes 0 [] ++ "\""
    else if needsQuotes bytes 0 then
      "\"" ++ value ++ "\""
    else
      value

isLocal : String -> Bool
isLocal s = startsWith "%" s

modifierOf : String -> CallModifier
modifierOf "tail" = TailCall
modifierOf "musttail" = MustTailCall
modifierOf "notail" = NoTailCall
modifierOf _ = OrdinaryCall

-- Only conventions supported by the native ABI are admitted. An explicit
-- unsupported convention must not be mistaken for the implicit C convention.
conventionOf : List String -> Option CallConvention
conventionOf [] = Some CCall
conventionOf ("tailcc" :: _) = Some TailCC
conventionOf ("fastcc" :: _) = Some FastCC
conventionOf ("ccc" :: _) = Some CCall
conventionOf (token :: rest)
  | token == "cc" || stringEndsWith "cc" token && not (startsWith "%" token) =
    None
  | token == "(" || startsWith "@" token = Some CCall
  | otherwise = conventionOf rest

callConventionOf : List Token -> Option CallConvention
callConventionOf [] = Some CCall
callConventionOf ((Token text _ _) :: rest)
  | text == "tailcc" = Some TailCC
  | text == "fastcc" = Some FastCC
  | text == "ccc" = Some CCall
  | text == "cc" || stringEndsWith "cc" text && not (isLocal text) = None
  | isGlobal text || isLocal text || text == "(" = Some CCall
  | otherwise = callConventionOf rest

namedCallee : List Token -> Option String
namedCallee [] = None
namedCallee ((Token text _ _) :: (Token "(" _ _) :: rest)
  | isLocal text = match afterParens rest 0
    after@((Token name _ _) :: (Token "(" _ _) :: _) if isGlobal name
      || isLocal name => namedCallee after
    _ => None
namedCallee ((Token text _ _) :: rest)
  | isGlobal text = Some text
  | text == "="
    || text == ";"
    || text == "call"
    || text == "invoke"
    || text == "callbr"
    || text == "ret"
    || text == "define"
    || text == "declare" = None
  | otherwise = namedCallee rest

-- `%T (...)` may be an explicit function type returning the named type `%T`.
-- A callee register's argument list ends the call instead; its global operands
-- must not become the apparent named callee.
afterParens : List Token -> Int -> List Token
afterParens [] _ = []
afterParens ((Token text _ _) :: rest) depth =
  if text == "call" || text == "invoke" || text == "callbr" then
    []
  else if text == ")" && depth == 0 then
    rest
  else
    afterParens
      rest
      (depth + (if text == "(" then 1 else if text == ")" then -1 else 0))

-- What a call instruction's text says of its call.
data CallFact = CallFact {
  modifier : CallModifier,
  convention : Option CallConvention,
  callee : String,
} deriving (Eq)

callFacts : List Token -> List CallFact
callFacts tokens = reverseL (callFactsGo tokens "" [])

callFactsGo : List Token -> String -> List CallFact -> List CallFact
callFactsGo [] _ acc = acc
callFactsGo ((Token text _ _) :: rest) previous acc =
  if text == "call"
    || text == "invoke"
    || text == "callbr" then match namedCallee rest
    Some name =>
      callFactsGo
        rest
        text
        (CallFact (modifierOf previous) (callConventionOf rest) name :: acc)
    None => callFactsGo rest text acc
  else
    callFactsGo rest text acc

data Expected = Expected LlvmSymbol Prototype SymbolLinkage SymbolOrigin

expectedMap : List SymbolDeclaration ->
  OrdMap Expected ->
  Result SymbolDefect (OrdMap Expected)
expectedMap [] acc = Ok acc
expectedMap ((SymbolDeclaration sym proto linkage origin) :: rest) acc =
  let key = canonicalName ("@" ++ symbolName sym)
  if omHasKey key acc then
    Err (DuplicateDefinition (symbolName sym) origin origin)
  else
    expectedMap rest (omInsert key (Expected sym proto linkage origin) acc)

texts : List Token -> List String
texts ts = map tokenText ts

typeWords : String -> List String
-- LLVM type punctuation is significant; whitespace splitting loses array and function types.
-- lint-disable-next-line rule-stdlib-reimpl
typeWords s = match rawTokens s
  Ok ts => texts ts
  Err _ => [s]

suffix : List String -> List String -> Bool
suffix wanted actual = starts (reverseL wanted) (reverseL actual)

starts : List String -> List String -> Bool
starts [] _ = True
starts _ [] = False
starts (x :: xs) (y :: ys) = x == y && starts xs ys

-- A parameter name is optional and follows its type; a named type by itself
-- is not a parameter name.
paramWords : List String -> List String
paramWords words = match reverseL words
  last :: earlier =>
    if not (isEmpty earlier) && isLocal last then reverseL earlier else words
  _ => words

paramShape : LlvmParam -> List String
paramShape (LlvmParam ty suffix) = paramWords (typeWords "\{ty} \{suffix}")

params : List Token ->
  Int ->
  List String ->
  List (List String) ->
  Result SymbolDefect (List (List String), List Token)
params [] _ _ _ =
  Err (UncheckedText "unterminated function parameter list" moduleOrigin)
params ((Token text _ _) :: rest) depth current acc =
  if text == ")" && depth == 0 then
    Ok (
      reverseL (if isEmpty current then
        acc
      else
        paramWords (reverseL current) :: acc),
      rest,
    )
  else if text == "," && depth == 0 then
    params rest depth [] (paramWords (reverseL current) :: acc)
  else
    let delta =
      if text == "(" || text == "[" || text == "{" || text == "<" then
        1
      else if text == ")" || text == "]" || text == "}" || text == ">" then
        -1
      else
        0
    params rest (depth + delta) (text :: current) acc

functionHead : List Token ->
  List String ->
  Result SymbolDefect (String, List String, List (List String), List Token)
functionHead [] _ =
  Err (UncheckedText "function header without a name" moduleOrigin)
functionHead ((Token name _ _) :: (Token "(" _ _) :: rest) before
  | isGlobal name = do
    (ps, after) <- params rest 0 [] []
    Ok (name, reverseL before, ps, after)
functionHead ((Token text _ _) :: rest) before =
  if text == "define" || text == "declare" then
    Err (UncheckedText "nested function header" moduleOrigin)
  else
    functionHead rest (text :: before)

shapeDefect : String -> Prototype -> SymbolOrigin -> SymbolDefect
shapeDefect name proto at =
  PrototypeConflict
    (errorName name)
    (DataProto "incompatible materialized declaration")
    proto
    at
    at

admitFunction : String ->
  List String ->
  List (List String) ->
  SymbolLinkage ->
  OrdMap Expected ->
  OrdMap Unit ->
  Result SymbolDefect (OrdMap Unit)
admitFunction name ret ps linkage expected seen =
  if omHasKey name seen then
    Err (DuplicateDefinition (errorName name) moduleOrigin moduleOrigin)
  else match omLookup name expected
    None => Err (UndefinedReference (errorName name) moduleOrigin)
    Some (Expected _ proto registered at) => match proto
      FuncProto convention r parameters _ =>
        if conventionOf ret /= Some convention
          || not (suffix (typeWords r) ret)
          || ps /= map paramShape parameters then
          Err (shapeDefect name proto at)
        else if linkage /= registered then
          Err (UndefinedReference (errorName name) at)
        else
          Ok (omInsert name () seen)
      _ => Err (shapeDefect name proto at)

prefixTokens : List String -> List Token -> Bool
prefixTokens [] _ = True
prefixTokens _ [] = False
prefixTokens (word :: rest) ((Token found _ _) :: after) =
  word == found && prefixTokens rest after

dataHead : List Token -> Bool -> Option (Bool, List Token)
dataHead [] _ = None
dataHead ((Token text _ _) :: rest) external
  | text == "external" = dataHead rest True
  | text == "global" || text == "constant" = Some (external, rest)
  | text == "define" || text == "declare" || isGlobal text = None
  | otherwise = dataHead rest external

inventory : List Token ->
  OrdMap Expected ->
  OrdMap Unit ->
  Result SymbolDefect (OrdMap Unit)
inventory [] _ seen = Ok seen
inventory ((Token keyword _ _) :: rest) expected seen
  | keyword == "define" || keyword == "declare" = do
    (name, ret, ps, after) <- functionHead rest []
    next <- admitFunction
      name
      ret
      ps
      (if keyword == "define" then SymbolDefined else SymbolDeclared)
      expected
      seen
    inventory after expected next
inventory ((Token name _ _) :: (Token "=" _ _) :: rest) expected seen
  | isGlobal name =
    if omHasKey name seen then
      Err (DuplicateDefinition (errorName name) moduleOrigin moduleOrigin)
    else match (omLookup name expected, dataHead rest False)
      (Some (Expected _ (proto@(DataProto ty)) linkage at), Some (external, after)) =>
        if not (prefixTokens (typeWords ty) after) then
          Err (shapeDefect name proto at)
        else if external /= (linkage == SymbolDeclared) then
          Err (UndefinedReference (errorName name) at)
        else
          inventory rest expected (omInsert name () seen)
      (Some (Expected _ proto _ at), _) => Err (shapeDefect name proto at)
      _ => Err (UndefinedReference (errorName name) moduleOrigin)
inventory (_ :: rest) expected seen = inventory rest expected seen

gapNames : CoveragePolicy -> SymbolRegistry -> OrdMap Unit
gapNames ClosedOutput _ = omEmpty
gapNames (RecordedGaps syms) reg =
  omFromNames
    (map
      (s => canonicalName ("@" ++ symbolName s))
      (filter (s => isExcused s reg) syms))
    omEmpty

missingDeclarations : OrdMap Expected ->
  OrdMap Unit ->
  OrdMap Unit ->
  List SymbolDefect
missingDeclarations expected seen gaps =
  flatMap
    (name =>
      if omHasKey name seen || omHasKey name gaps then
        []
      else match omLookup name expected
        Some (Expected sym _ _ at) => [UndefinedReference (symbolName sym) at]
        None => [])
    (omKeys expected)

wholeDeclarations : ModuleScope ->
  List SymbolDeclaration ->
  OrdMap Unit ->
  List SymbolDefect
wholeDeclarations ModuleHalf _ _ = []
wholeDeclarations WholeModule entries gaps =
  flatMap
    (entry => match entry
      SymbolDeclaration (sym@(Generated _)) _ SymbolDeclared at =>
        if omHasKey (canonicalName ("@" ++ symbolName sym)) gaps then
          []
        else
          [UndefinedReference (symbolName sym) at]
      _ => [])
    entries

-- `named` holds the `fastcc` names met outside a receipt, `define`s included.
data UseDefects = UseDefects {
  uncovered : List SymbolDefect,
  undefined : List SymbolDefect,
  named : OrdMap Unit,
}

useOrigin : String ->
  List Token ->
  OrdMap Expected ->
  SymbolOrigin ->
  SymbolOrigin
useOrigin "define" rest expected current = match functionHead rest []
  Ok (name, _, _, _) => match omLookup name expected
    Some (Expected _ _ _ at) => at
    None => moduleOrigin
  Err _ => current
useOrigin name ((Token "=" _ _) :: _) expected current
  | isGlobal name = match omLookup name expected
    Some (Expected _ _ _ at) => at
    None => moduleOrigin
  | otherwise = current
useOrigin _ _ _ current = current

-- Keep the two defect streams separate: coverage precedes missing declarations,
-- while undefined uses follow them. Receipt origins override enclosing origins.
useDefects : List Token ->
  OrdMap Expected ->
  OrdMap Unit ->
  OrdMap Unit ->
  OrdMap Unit ->
  SymbolOrigin ->
  List SymbolDefect ->
  List SymbolDefect ->
  UseDefects
-- Bound: a where-local go would take 8 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
useDefects [] _ _ _ fastNamed _ uncovered undefined =
  UseDefects (reverseL uncovered) (reverseL undefined) fastNamed
useDefects ((Token text checked receiptOrigin) :: rest) expected seen gaps fastNamed current uncovered undefined =
  let next = useOrigin text rest expected current
  let origin = if checked then receiptOrigin else next
  let direct =
    (text == "call" || text == "invoke" || text == "callbr")
      && isSome (namedCallee rest)
  let modifier = text == "tail" || text == "musttail" || text == "notail"
  -- A `fastcc` function's name stands outside a receipt once, in its own
  -- `define`; any other such use passes its address to code that would call
  -- it as `tailcc`.
  let fast = not checked && isFastFunction text expected
  let escaped = fast && omHasKey text fastNamed
  let fastNext = if fast then omInsert text () fastNamed else fastNamed
  let uncoveredFast =
    if escaped then
      UncheckedText
          "a fastcc function used other than as a direct callee"
          origin
        :: uncovered
    else
      uncovered
  let uncoveredNext =
    if (direct || modifier) && not checked then
      UncheckedText "uncovered named call or call modifier" origin
        :: uncoveredFast
    else
      uncoveredFast
  let undefinedNext =
    if isGlobal text && not (omHasKey text seen || omHasKey text gaps) then
      UndefinedReference (errorName text) origin :: undefined
    else
      undefined
  useDefects rest expected seen gaps fastNext next uncoveredNext undefinedNext

isFastFunction : String -> OrdMap Expected -> Bool
isFastFunction name expected = match omLookup name expected
  Some (Expected _ (FuncProto FastCC _ _ _) _ _) => True
  _ => False

export
finishCheckedText : CoveragePolicy ->
  SymbolRegistry ->
  CallCoverage ->
  String ->
  Result (List SymbolDefect) String
finishCheckedText policy reg (CallCoverage _ entries _) text =
  match expectedMap (declarations reg) omEmpty
    Err d => Err [d]
    Ok expected =>
      let audit = Audit {
        moduleText = text,
        moduleBytes = byteBlockFromString text,
        entries = entries,
        registry = reg,
        expected = expected,
        declared = omMapValues (_ => ()) expected,
        gaps = gapNames policy reg,
      }
      match auditChunks audit 0 omEmpty omEmpty []
        Some stripped => Ok stripped
        None => finishWholeText audit

data Audit = Audit {
  moduleText : String,
  moduleBytes : ByteBlock,
  entries : OrdMap Receipt,
  registry : SymbolRegistry,
  expected : OrdMap Expected,
  declared : OrdMap Unit,
  gaps : OrdMap Unit,
}

-- Tokens cost many times the text they come from, so an accepted module is
-- audited a chunk at a time. A chunk ends before a `define` or `declare` line,
-- where no lookahead of a balanced chunk can cross. Any doubt answers None, and
-- `finishWholeText` then produces the diagnostics.
auditChunks : Audit ->
  Int ->
  OrdMap Unit ->
  OrdMap Unit ->
  List String ->
  Option String
auditChunks audit start seen named done =
  if start >= byteBlockLength audit.moduleBytes then
    if isEmpty (missingDeclarations audit.expected seen audit.gaps)
      && isEmpty
        (wholeDeclarations
          (registryScope audit.registry)
          (declarations audit.registry)
          audit.gaps) then
      Some (joinWith "" (reverseL done))
    else
      None
  else
    let end = chunkEnd audit.moduleBytes (start + 65536)
    let chunk = stringSliceBytes start end audit.moduleText
    match (scan
      chunk
      (byteBlockFromString chunk)
      audit.entries
      Verdict
      (Some (audit.registry, audit.expected))
      0
      0
      []
      [])
      Err _ => None
      Ok (raw, stripped) => match inventory raw audit.expected seen
        Err _ => None
        Ok seen2 =>
          -- Every declared name counts as present: one that no chunk
          -- materializes is a missing declaration at the end.
          let uses =
            useDefects
              raw
              audit.expected
              audit.declared
              audit.gaps
              named
              moduleOrigin
              []
              []
          if balanced raw 0
            && isEmpty uses.uncovered
            && isEmpty uses.undefined then
            auditChunks audit end seen2 uses.named (stripped :: done)
          else
            None

-- The offset of the first `define` or `declare` line after [i], else the end.
chunkEnd : ByteBlock -> Int -> Int
chunkEnd bytes i =
  if i >= byteBlockLength bytes then
    byteBlockLength bytes
  else if byte bytes i == 10
    && byte bytes (i + 1) == 100
    && byte bytes (i + 2) == 101
    && (byte bytes (i + 3) == 102 || byte bytes (i + 3) == 99) then
    i + 1
  else
    chunkEnd bytes (i + 1)

balanced : List Token -> Int -> Bool
balanced [] depth = depth == 0
balanced ((Token text _ _) :: rest) depth
  | text == "(" = balanced rest (depth + 1)
  | text == ")" = depth > 0 && balanced rest (depth - 1)
  | otherwise = balanced rest depth

finishWholeText : Audit -> Result (List SymbolDefect) String
finishWholeText audit =
  let expected = audit.expected
  let gaps = audit.gaps
  match (scan
    audit.moduleText
    audit.moduleBytes
    audit.entries
    Module
    (Some (audit.registry, expected))
    0
    0
    []
    [])
    Err d => Err [d]
    Ok (raw, stripped) => match inventory raw expected omEmpty
      Err d => Err [d]
      Ok seen =>
        let uses = useDefects raw expected seen gaps omEmpty moduleOrigin [] []
        let defects =
          uses.uncovered
            ++ missingDeclarations expected seen gaps
            ++ uses.undefined
            ++ wholeDeclarations
              (registryScope audit.registry)
              (declarations audit.registry)
              gaps
        if isEmpty defects then Ok stripped else Err defects

-- ── the text with no audit ──────────────────────────────────────────────────

-- [finishCheckedText] without its audit: for a module that one accepts, the
-- same text. A marker that is not exactly a receipt's, or a quote left open,
-- goes to the audit, which says what is wrong with it.
export
finishUncheckedText : CoveragePolicy ->
  SymbolRegistry ->
  CallCoverage ->
  String ->
  Result (List SymbolDefect) String
finishUncheckedText policy reg coverage text = match stripReceipts coverage text
  Some stripped => Ok stripped
  None => finishCheckedText policy reg coverage text

-- [text] with each receipt's marker replaced by its output, or None when the
-- markers cannot be read.
stripReceipts : CallCoverage -> String -> Option String
stripReceipts (CallCoverage _ entries _) text =
  stripGo text (byteBlockFromString text) entries 0 0 []

-- Reads quotes and comments as `scan` does, so a marker byte inside either
-- stays as it is. Every byte that opens one of them ends a word there too.
stripGo : String ->
  ByteBlock ->
  OrdMap Receipt ->
  Int ->
  Int ->
  List String ->
  Option String
-- Bound: a where-local go would take 6 parameters and captures on a loop that runs once per byte of the module.
-- lint-disable-next-line rule-threaded-invariant
stripGo text bytes entries i copied chunks =
  let c = byte bytes i
  if c > 59 then
    stripGo text bytes entries (i + 1) copied chunks
  else if c == -1 then
    Some (joinWith "" (reverseL (stringSliceBytes copied i text :: chunks)))
  else if c == 30 then match receiptAt text bytes entries i
    None => None
    Some (receipt, end) =>
      stripGo
        text
        bytes
        entries
        (end + 1)
        (end + 1)
        (receipt.output :: stringSliceBytes copied i text :: chunks)
  else if c == 31 then
    None
  else if c == 59 then
    stripGo text bytes entries (lineEnd bytes i) copied chunks
  else if c == 34 then match quotedEnd bytes (i + 1)
    Err _ => None
    Ok end => stripGo text bytes entries end copied chunks
  else
    stripGo text bytes entries (i + 1) copied chunks

-- The receipt whose marker opens at [i] and the offset of the byte that closes
-- it, under the conditions `scan` sets on a marker.
receiptAt : String ->
  ByteBlock ->
  OrdMap Receipt ->
  Int ->
  Option (Receipt, Int)
receiptAt text bytes entries i =
  if byte bytes (i + 1) /= 76 || not (boundary (byte bytes (i - 1))) then
    None
  else
    let endKey = keyEnd bytes (i + 2)
    let key = stringSliceBytes (i + 2) endKey text
    if key == "" || byte bytes endKey /= 58 then
      None
    else do
      receipt <- omLookup key entries
      let start = endKey + 1
      let end = start + stringByteLength receipt.text
      if end >= byteBlockLength bytes
        || byte bytes end /= 31
        || not (boundary (byte bytes (end + 1)))
        || stringSliceBytes start end text /= receipt.text then
        None
      else
        Some (receipt, end)

-- ── fastcc for functions only this module calls ─────────────────────────────

-- A `tailcc` callee pops its own argument area, and x86-64 pads that area to 8
-- bytes when it is empty: the callee returns with `ret $8` and every caller
-- follows the call with `sub $8, %rsp`. `fastcc` has no such padding. A
-- function may take it when every caller is a direct call in this module and
-- its `musttail` transfers survive: LLVM requires one convention on both sides
-- of a `musttail` call and, outside `tailcc`, one prototype.
--
-- The functions chosen from [internal], the module's `define internal` names.
-- A candidate is defined here as `tailcc`, its address is never used, and it
-- makes no `musttail` call through a pointer. Functions joined by `musttail`
-- calls are chosen together, when all are candidates with one signature.
export
fastDefines : SymbolRegistry -> List String -> CallCoverage -> List String
fastDefines reg internal (CallCoverage _ entries _) =
  let receipts = values entries
  let pointerTails =
    omFromNames (map (r => r.caller) (filter isPointerTail receipts)) omEmpty
  let signatures =
    fastSignatures
      reg
      (omFromNames internal omEmpty)
      pointerTails
      (declarations reg)
  chooseFast (tailGraph receipts omEmpty) signatures (omKeys signatures)

isPointerTail : Receipt -> Bool
isPointerTail r = r.modifier == MustTailCall && isNone r.sym

-- Each candidate's signature: its return type and parameter types.
fastSignatures : SymbolRegistry ->
  OrdMap Unit ->
  OrdMap Unit ->
  List SymbolDeclaration ->
  OrdMap String
fastSignatures reg internal pointerTails declared = omFromPairs (flatMap candidate declared) omEmpty
  where
    candidate (SymbolDeclaration (Generated name) (FuncProto TailCC ret ps _) SymbolDefined _) =
      if omHasKey name internal
        && not (omHasKey name pointerTails)
        && not (isReferenced name reg) then
        [(name, "\{ret} (\{joinWith ", " (map ((LlvmParam t _) => t) ps)})")]
      else
        []
    candidate _ = []

-- The `musttail` edges between named functions, in both directions.
tailGraph : List Receipt -> OrdMap (List String) -> OrdMap (List String)
tailGraph [] graph = graph
tailGraph (r :: rest) graph = match (r.modifier, r.sym)
  (MustTailCall, Some sym) =>
    let callee = symbolName sym
    tailGraph rest (linkTo callee r.caller (linkTo r.caller callee graph))
  _ => tailGraph rest graph

linkTo : String -> String -> OrdMap (List String) -> OrdMap (List String)
linkTo from to graph =
  omInsert from (to :: optionOr [] (omLookup from graph)) graph

-- Each function in [names] whose `musttail` component has one signature.
chooseFast : OrdMap (List String) -> OrdMap String -> List String -> List String
chooseFast graph signatures names = go names omEmpty []
  where
    go [] _ acc = acc
    go (name :: rest) seen acc =
      if omHasKey name seen then
        go rest seen acc
      else
        let (seen2, members) = tailComponent graph [name] seen []
        let signature = omLookup name signatures
        if all (m => omLookup m signatures == signature) members then
          go rest seen2 (members ++ acc)
        else
          go rest seen2 acc

-- The functions reachable from [stack] over `musttail` edges.
tailComponent : OrdMap (List String) ->
  List String ->
  OrdMap Unit ->
  List String ->
  (OrdMap Unit, List String)
tailComponent _ [] seen acc = (seen, acc)
tailComponent graph (name :: stack) seen acc =
  if omHasKey name seen then
    tailComponent graph stack seen acc
  else
    tailComponent
      graph
      (optionOr [] (omLookup name graph) ++ stack)
      (omInsert name () seen)
      (name :: acc)

-- The coverage with every direct call of a function in [fast] written as a
-- `fastcc` call; the receipt's `text`, which its marker encloses, is unchanged.
export
retuneCoverage : OrdMap Unit -> CallCoverage -> CallCoverage
retuneCoverage fast (CallCoverage next entries caller) =
  CallCoverage next (omMapValues (retuneReceipt fast) entries) caller

retuneReceipt : OrdMap Unit -> Receipt -> Receipt
retuneReceipt fast r = match (r.sym, r.shape)
  (Some (Generated name), CallShape TailCC ret operands) if omHasKey
    name
    fast =>
    let before = "\{modifierText r.modifier}call tailcc "
    { r |
      output =
        "\{modifierText r.modifier}call fastcc "
          ++ stringSliceBytes
            (stringByteLength before)
            (stringByteLength r.text)
            r.text,
      shape = CallShape FastCC ret operands,
    }
  _ => r

-- ── functions LLVM may not shrink-wrap ──────────────────────────────────────

-- LLVM may move a function's prologue off the exits that need no frame ("shrink
-- wrapping"). Two backends then adjust the stack wrongly under `tailcc`:
--
--   * X86ExpandPseudo adds the function's `TCReturnAddrDelta` to the stack pointer
--     at every tail call, whether or not the prologue subtracted it there. The
--     delta is not zero when some tail call passes more stack words than the
--     function was given.
--   * AArch64FrameLowering pops the function's own stack arguments in its epilogue
--     only, so an exit without one leaves them.
--
-- The names of the `tailcc` functions defined here that either may reach. They
-- take `unwrappedAttribute`, which turns shrink wrapping off and, with no
-- ThreadSanitizer pass, does nothing else to the code. LLVM never inlines a
-- function that has it into one that does not, so a function left out of this
-- list gains no such tail call by inlining. `fastcc` functions pop nothing and
-- make no tail call that needs more stack than they were given.
export
unwrappedDefines : SymbolRegistry -> CallCoverage -> List String
unwrappedDefines reg (CallCoverage _ entries _) =
  let wide =
    omFromNames
      (map (r => r.caller) (filter isWideTail (values entries)))
      omEmpty
  flatMap (unwrapped wide) (declarations reg)
  where
    unwrapped wide (SymbolDeclaration (Generated name) (FuncProto TailCC _ ps _) SymbolDefined _) =
      if omHasKey name wide
        || stackWords 8 (map ((LlvmParam t _) => t) ps) > 0 then
        [name]
      else
        []
    unwrapped _ _ = []

-- Whether LLVM may make [r] a tail call that passes arguments on the stack. One
-- word takes the padding every `tailcc` callee pops on x86-64, so only a second
-- one makes the area larger.
isWideTail : Receipt -> Bool
isWideTail r = match r.shape
  CallShape TailCC _ operands =>
    r.modifier /= NoTailCall
      && (stackWords 6 operands > 1 || stackWords 8 operands > 0)
  _ => False

-- The arguments of these LLVM types past [words] integer registers and the eight
-- floating-point ones, which x86-64 and AArch64 both have.
stackWords : Int -> List String -> Int
stackWords words operands =
  let doubles = count (== "double") operands
  max 0 (doubles - 8) + max 0 (length operands - doubles - words)

-- ── self-calls LLVM may not turn into a loop ────────────────────────────────

-- LLVM's tail recursion elimination turns `r = f(…); ret (r + x)` in `f` into a
-- loop and then inserts the pending `+` before every `ret` of `f`, also before one
-- that must follow a `musttail` call, which its verifier refuses. The emitter's
-- own self-calls outside tail position are `notail` and are left alone. A
-- `musttail` one becomes an ordinary call when the function it is in is inlined,
-- so after inlining `f` may hold one with work after it.
--
-- `llvm.sideeffect` generates no code, and the pass moves nothing across it. It
-- goes after each call that is no `musttail` one and:
--
--   * may lead back to its caller, on a cycle of this module's call graph with a
--     function that has a `musttail` call of another, and
--   * is in a function that a call which is not `notail` leads to on that cycle. A
--     `notail` call stays one when it is inlined, so `f` has no such self-call if
--     every call of it there is `notail`. Nor does `f` get the `ret` of a function
--     it does not itself reach by tail calls.
--
-- In the graph every indirect call, every call that leaves the module and every
-- runtime function [callsBack] picks leads to the one node `anywhere`, and that
-- leads to each function whose address is used or that another module may call.
-- [internal] names the functions no other module calls. A call that is directly
-- followed by its `ret` in [lines] stays a tail call: nothing is pending there.
--
-- The coverage with those calls written so, and whether there was one.
export
anchorCalls : (String -> Bool) ->
  SymbolRegistry ->
  List String ->
  List String ->
  CallCoverage ->
  (CallCoverage, Bool)
anchorCalls callsBack reg internal lines (CallCoverage next entries caller) =
  let defined = omFromNames (flatMap definedName (declarations reg)) omEmpty
  let calls = graphCalls callsBack defined entries
  let graph = callGraph reg internal defined calls
  let candidates =
    filterMap
      (call =>
        if onCycle graph call then Some (call.key, call.receipt) else None)
      calls
  let strict =
    if any ((_, r) => r.modifier /= NoTailCall) candidates then
      returnedReceipts lines omEmpty
    else
      omEmpty
  let chosen =
    filter
      ((key, r) => r.modifier == NoTailCall || not (omHasKey key strict))
      candidates
  (
    CallCoverage
      next
      (fold (acc (key, r) => omInsert key (anchored r) acc) entries chosen)
      caller,
    not (isEmpty chosen),
  )

anchored : Receipt -> Receipt
anchored r = { r | output = "\{r.output}\n  \{anchorText}" }

anchorText : String
anchorText = "call void @llvm.sideeffect()"

-- What `anchorCalls` reads: the functions defined here, the cycle each node of
-- the graph is on, the cycles with a function that has a `musttail` call of
-- another, and the functions that a call which is not `notail` leads to on their own
-- cycle.
data CallGraph = CallGraph {
  cycles : OrdMap String,
  transferring : OrdMap Unit,
  tailCalled : OrdMap Unit,
}

anywhere : String
anywhere = "*"

-- The receipt at `key`, whose call leads to the node `to`.
data GraphCall = GraphCall { key : String, receipt : Receipt, to : String }

-- The calls that lead to a node; one of a runtime function that calls nothing
-- back does not.
graphCalls : (String -> Bool) -> OrdMap Unit -> OrdMap Receipt -> List GraphCall
graphCalls callsBack defined entries = foldWithKey add [] entries
  where
    add acc key r = match r.sym
      Some (Foreign name) if not (callsBack name) => acc
      Some (Generated name) if omHasKey name defined =>
        GraphCall { key = key, receipt = r, to = name } :: acc
      _ => GraphCall { key = key, receipt = r, to = anywhere } :: acc

callGraph : SymbolRegistry ->
  List String ->
  OrdMap Unit ->
  List GraphCall ->
  CallGraph
callGraph reg internal defined calls =
  let private = omFromNames internal omEmpty
  let half = registryScope reg == ModuleHalf
  let open =
    filter
      (name => isReferenced name reg || half && not (omHasKey name private))
      (omKeys defined)
  let edges =
    fold
      (acc call => linkTo call.receipt.caller call.to acc)
      (omInsert anywhere open omEmpty)
      calls
  let cycles =
    fold
      (acc (i, names) =>
        fold (seen name => omInsert name (intToString i) seen) acc names)
      omEmpty
      (indexed (tarjanSCCs (anywhere :: omKeys defined) edges))
  let transfers =
    filter
      (call =>
        call.receipt.modifier == MustTailCall && call.to /= call.receipt.caller)
      calls
  let outside = if half then [anywhere] else []
  let tails =
    filter
      (call =>
        call.receipt.modifier /= NoTailCall
          && omLookup call.receipt.caller cycles == omLookup call.to cycles)
      calls
  CallGraph {
    cycles = cycles,
    transferring =
      omFromNames
        (filterMap
          (name => omLookup name cycles)
          (outside ++ map (call => call.receipt.caller) transfers))
        omEmpty,
    tailCalled = omFromNames (open ++ map (call => call.to) tails) omEmpty,
  }

definedName : SymbolDeclaration -> List String
definedName (SymbolDeclaration (Generated name) (FuncProto _ _ _ _) SymbolDefined _) =
  [name]
definedName _ = []

-- Whether `anchorCalls` puts a side effect after this call, but for its `ret`.
onCycle : CallGraph -> GraphCall -> Bool
onCycle graph call =
  let r = call.receipt
  r.modifier /= MustTailCall
    && omHasKey r.caller graph.tailCalled
    && (match (omLookup r.caller graph.cycles, omLookup call.to graph.cycles)
      (Some from, Some to) => from == to && omHasKey from graph.transferring
      _ => False)

-- The keys of the receipts whose line in [lines] is directly followed by a `ret`.
returnedReceipts : List String -> OrdMap Unit -> OrdMap Unit
returnedReceipts (line :: rest) acc = match rest
  after :: _ if startsWith "  ret " after => match receiptKey line
    Some key => returnedReceipts rest (omInsert key () acc)
    None => returnedReceipts rest acc
  _ => returnedReceipts rest acc
returnedReceipts [] acc = acc

-- The key of the receipt whose marker is in [line].
receiptKey : String -> Option String
receiptKey line = do
  (_, marked) <- splitOnce "\u{1e}L" line
  (key, _) <- splitOnce ":" marked
  Some key
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "callConventionText" false) (mem "LlvmSymbol" true) (mem "ModuleScope" true) (mem "registryScope" false) (mem "LlvmParam" true) (mem "Prototype" true) (mem "CallShape" true) (mem "SymbolRegistry" false) (mem "SymbolDefect" true) (mem "SymbolDeclaration" true) (mem "SymbolLinkage" true) (mem "checkCall" false) (mem "symbolName" false) (mem "declarations" false) (mem "isExcused" false) (mem "isReferenced" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("map") ((mem "foldWithKey" false) (mem "values" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "startsWith" false))))
(DData Public "CallModifier" () ((variant "OrdinaryCall" (ConPos)) (variant "TailCall" (ConPos)) (variant "MustTailCall" (ConPos)) (variant "NoTailCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallModifier")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OrdinaryCall") (PCon "OrdinaryCall")) () (EVar "True")) (arm (PTuple (PCon "TailCall") (PCon "TailCall")) () (EVar "True")) (arm (PTuple (PCon "MustTailCall") (PCon "MustTailCall")) () (EVar "True")) (arm (PTuple (PCon "NoTailCall") (PCon "NoTailCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "CallModifier")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OrdinaryCall") () (ELit (LString "OrdinaryCall"))) (arm (PCon "TailCall") () (ELit (LString "TailCall"))) (arm (PCon "MustTailCall") () (ELit (LString "MustTailCall"))) (arm (PCon "NoTailCall") () (ELit (LString "NoTailCall")))))))
(DData Public "CoveragePolicy" () ((variant "ClosedOutput" (ConPos)) (variant "RecordedGaps" (ConPos (TyApp (TyCon "List") (TyCon "LlvmSymbol"))))) ())
(DData Private "Token" () ((variant "Token" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "SymbolOrigin")))) ())
(DData Private "ScanMode" () ((variant "Instruction" (ConPos)) (variant "Module" (ConPos)) (variant "Verdict" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScanMode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instruction") (PCon "Instruction")) () (EVar "True")) (arm (PTuple (PCon "Module") (PCon "Module")) () (EVar "True")) (arm (PTuple (PCon "Verdict") (PCon "Verdict")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "Receipt" () ((variant "Receipt" (ConNamed (field "text" (TyCon "String")) (field "output" (TyCon "String")) (field "sym" (TyApp (TyCon "Option") (TyCon "LlvmSymbol"))) (field "shape" (TyCon "CallShape")) (field "modifier" (TyCon "CallModifier")) (field "origin" (TyCon "SymbolOrigin")) (field "brief" (TyApp (TyCon "List") (TyCon "Token"))) (field "caller" (TyCon "String"))))) ())
(DData Abstract "CallCoverage" () ((variant "CallCoverage" (ConPos (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyCon "String")))) ())
(DTypeSig true "emptyCoverage" (TyCon "CallCoverage"))
(DFunDef false "emptyCoverage" () (EApp (EApp (EApp (EVar "CallCoverage") (ELit (LInt 0))) (EVar "omEmpty")) (ELit (LString ""))))
(DTypeSig true "enterDefine" (TyFun (TyCon "String") (TyFun (TyCon "CallCoverage") (TyCon "CallCoverage"))))
(DFunDef false "enterDefine" ((PVar "name") (PCon "CallCoverage" (PVar "next") (PVar "entries") PWild)) (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EVar "entries")) (EVar "name")))
(DTypeSig true "currentDefine" (TyFun (TyCon "CallCoverage") (TyCon "String")))
(DFunDef false "currentDefine" ((PCon "CallCoverage" PWild PWild (PVar "name"))) (EVar "name"))
(DTypeSig false "moduleOrigin" (TyCon "SymbolOrigin"))
(DFunDef false "moduleOrigin" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "modifierText" (TyFun (TyCon "CallModifier") (TyCon "String")))
(DFunDef false "modifierText" ((PCon "OrdinaryCall")) (ELit (LString "")))
(DFunDef false "modifierText" ((PCon "TailCall")) (ELit (LString "tail ")))
(DFunDef false "modifierText" ((PCon "MustTailCall")) (ELit (LString "musttail ")))
(DFunDef false "modifierText" ((PCon "NoTailCall")) (ELit (LString "notail ")))
(DTypeSig true "checkedCall" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallModifier") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "SymbolRegistry") (TyCon "CallCoverage") (TyCon "String")))))))))))
(DFunDef false "checkedCall" ((PVar "reg") (PVar "modifier")) (EApp (EApp (EApp (EVar "checkedCallWithConvention") (EVar "reg")) (EVar "modifier")) (EVar "CCall")))
(DTypeSig true "checkedCallWithConvention" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallModifier") (TyFun (TyCon "CallConvention") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "SymbolRegistry") (TyCon "CallCoverage") (TyCon "String"))))))))))))
(DFunDef false "checkedCallWithConvention" ((PVar "reg") (PVar "modifier") (PVar "convention") (PVar "sym") (PVar "ret") (PVar "ops") (PVar "origin") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (ELet false (PVar "shape") (EApp (EApp (EApp (EVar "CallShape") (EVar "convention")) (EVar "ret")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ops"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkCall") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg"))) (ELam ((PVar "reg2")) (ELet false (PVar "arguments") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ty") (PVar "operand"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "operand"))) (ELit (LString ""))))) (EVar "ops"))) (ELet false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EVar "modifier")))) (ELit (LString "call "))) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EApp (EVar "symbolName") (EVar "sym")))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "arguments"))) (ELit (LString ")"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "rawTokens") (EVar "text")) (arm (PCon "Err" (PCon "UncheckedText" (PVar "reason") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (EVar "reason")) (EVar "origin")))) (arm (PVar "result") () (EVar "result")))) (ELam ((PVar "tokens")) (EIf (EBinOp "/=" (EApp (EVar "callFacts") (EVar "tokens")) (EListLit (EApp (EApp (EApp (EVar "CallFact") (EVar "modifier")) (EApp (EVar "Some") (EVar "convention"))) (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "checked instruction must contain exactly one matching named call"))) (EVar "origin"))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "next"))) (DoLet false false (PVar "receipt") (ERecordCreate "Receipt" ((fa "text" (EVar "text")) (fa "output" (EVar "text")) (fa "sym" (EApp (EVar "Some") (EVar "sym"))) (fa "shape" (EVar "shape")) (fa "modifier" (EVar "modifier")) (fa "origin" (EVar "origin")) (fa "brief" (EApp (EVar "briefTokens") (EVar "tokens"))) (fa "caller" (EVar "caller"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "reg2") (EApp (EApp (EApp (EVar "CallCoverage") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "receipt")) (EVar "entries"))) (EVar "caller")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1e}L")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\u{1f}"))))))))))))))))
(DTypeSig true "checkedClosureCall" (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "CallCoverage") (TyCon "String")))))))))
(DFunDef false "checkedClosureCall" ((PVar "modifier") (PVar "pointer") (PVar "words")) (EApp (EApp (EApp (EApp (EVar "checkedNativeIndirectCall") (EVar "modifier")) (EVar "pointer")) (ELit (LString "i64"))) (EApp (EApp (EVar "map") (ELam ((PVar "word")) (ETuple (ELit (LString "i64")) (EVar "word")))) (EVar "words"))))
(DTypeSig true "checkedNativeIndirectCall" (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "CallCoverage") (TyCon "String"))))))))))
(DFunDef false "checkedNativeIndirectCall" ((PVar "modifier") (PVar "pointer") (PVar "ret") (PVar "ops") (PVar "origin") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (ELet false (PVar "arguments") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ty") (PVar "value"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString ""))))) (EVar "ops"))) (ELet false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EVar "modifier")))) (ELit (LString "call tailcc "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "arguments"))) (ELit (LString ")"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rawTokens") (EVar "text"))) (ELam ((PVar "tokens")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rawTokens") (EVar "pointer"))) (ELam ((PVar "pointerTokens")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "map") (EVar "tokenText")) (EVar "pointerTokens")) (EListLit (EVar "pointer"))) (EApp (EVar "not") (EApp (EVar "isLocal") (EVar "pointer")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "callFacts") (EVar "tokens"))))) (EBinOp "/=" (EApp (EApp (EVar "count") (ELam ((PVar "token")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "tokenText") (EVar "token"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))))))) (EVar "tokens")) (ELit (LInt 1)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "native indirect call requires one local code pointer"))) (EVar "origin"))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "next"))) (DoLet false false (PVar "receipt") (ERecordCreate "Receipt" ((fa "text" (EVar "text")) (fa "output" (EVar "text")) (fa "sym" (EVar "None")) (fa "shape" (EApp (EApp (EApp (EVar "CallShape") (EVar "TailCC")) (EVar "ret")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ops")))) (fa "modifier" (EVar "modifier")) (fa "origin" (EVar "origin")) (fa "brief" (EApp (EVar "briefTokens") (EVar "tokens"))) (fa "caller" (EVar "caller"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "CallCoverage") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "receipt")) (EVar "entries"))) (EVar "caller")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1e}L")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\u{1f}")))))))))))))))
(DTypeSig false "byte" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "byte" ((PVar "bytes") (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes")))) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes"))))
(DTypeSig false "space" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "space" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 0))) (EBinOp "==" (EVar "c") (ELit (LInt 32)))) (EBinOp "==" (EVar "c") (ELit (LInt 9)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EBinOp "==" (EVar "c") (ELit (LInt 13)))))
(DTypeSig false "punct" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "punct" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 40))) (EBinOp "==" (EVar "c") (ELit (LInt 41)))) (EBinOp "==" (EVar "c") (ELit (LInt 91)))) (EBinOp "==" (EVar "c") (ELit (LInt 93)))) (EBinOp "==" (EVar "c") (ELit (LInt 123)))) (EBinOp "==" (EVar "c") (ELit (LInt 125)))) (EBinOp "==" (EVar "c") (ELit (LInt 60)))) (EBinOp "==" (EVar "c") (ELit (LInt 62)))) (EBinOp "==" (EVar "c") (ELit (LInt 44)))) (EBinOp "==" (EVar "c") (ELit (LInt 61)))) (EBinOp "==" (EVar "c") (ELit (LInt 58)))) (EBinOp "==" (EVar "c") (ELit (LInt 42)))))
(DTypeSig false "boundary" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "boundary" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "space") (EVar "c"))) (EApp (EVar "punct") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LInt 59)))))
(DTypeSig false "tokenSlice" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "tokenSlice" ((PLit (LInt 40)) PWild PWild PWild) (ELit (LString "(")))
(DFunDef false "tokenSlice" ((PLit (LInt 41)) PWild PWild PWild) (ELit (LString ")")))
(DFunDef false "tokenSlice" ((PLit (LInt 91)) PWild PWild PWild) (ELit (LString "[")))
(DFunDef false "tokenSlice" ((PLit (LInt 93)) PWild PWild PWild) (ELit (LString "]")))
(DFunDef false "tokenSlice" ((PLit (LInt 123)) PWild PWild PWild) (ELit (LString "{")))
(DFunDef false "tokenSlice" ((PLit (LInt 125)) PWild PWild PWild) (ELit (LString "}")))
(DFunDef false "tokenSlice" ((PLit (LInt 60)) PWild PWild PWild) (ELit (LString "<")))
(DFunDef false "tokenSlice" ((PLit (LInt 62)) PWild PWild PWild) (ELit (LString ">")))
(DFunDef false "tokenSlice" ((PLit (LInt 44)) PWild PWild PWild) (ELit (LString ",")))
(DFunDef false "tokenSlice" ((PLit (LInt 61)) PWild PWild PWild) (ELit (LString "=")))
(DFunDef false "tokenSlice" ((PLit (LInt 58)) PWild PWild PWild) (ELit (LString ":")))
(DFunDef false "tokenSlice" ((PLit (LInt 42)) PWild PWild PWild) (ELit (LString "*")))
(DFunDef false "tokenSlice" (PWild (PVar "start") (PVar "end") (PVar "text")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")))
(DTypeSig false "wordEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wordEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57))))) (EBinOp "==" (EVar "c") (ELit (LInt 95)))) (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "space") (EVar "c"))) (EApp (EVar "punct") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LInt 59)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 30)))) (EBinOp "==" (EVar "c") (ELit (LInt 31)))) (EVar "i") (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "quotedEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "Int")))))
(DFunDef false "quotedEnd" ((PVar "bytes") (PVar "i")) (EMatch (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (arm (PVar "c") ((GBool (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated quoted text"))) (EVar "moduleOrigin")))) (arm (PLit (LInt 34)) () (EApp (EVar "Ok") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LInt 92)) () (EIf (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated escape"))) (EVar "moduleOrigin"))) (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (arm PWild () (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "lineEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EBinOp "==" (EVar "c") (ELit (LInt 13)))) (EVar "i") (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "keyEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "keyEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))
(DTypeSig false "prependChecked" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "prependChecked" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "prependChecked" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "origin") (PVar "acc")) (EApp (EApp (EApp (EVar "prependChecked") (EVar "rest")) (EVar "origin")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EVar "text")) (EVar "True")) (EVar "origin")) (EVar "acc"))))
(DTypeSig false "rawTokens" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "rawTokens" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EApp (EVar "byteBlockFromString") (EVar "text"))) (EVar "omEmpty")) (EVar "Instruction")) (EVar "None")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "tokens") PWild) () (EApp (EVar "Ok") (EVar "tokens")))))))
(DTypeSig false "scan" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "ScanMode") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Expected")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyCon "String")))))))))))))
(DFunDef false "scan" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "mode") (PVar "registry") (PVar "i") (PVar "copied") (PVar "tokens") (PVar "chunks")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "tokens")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 30))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mode") (EVar "Instruction")) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 76)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "malformed or nested receipt"))) (EVar "moduleOrigin"))) (EBlock (DoLet false false (PVar "endKey") (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "endKey")) (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "endKey")) (ELit (LInt 58)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "malformed receipt key"))) (EVar "moduleOrigin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "entries")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unknown receipt"))) (EVar "moduleOrigin")))) (arm (PCon "Some" (PVar "receipt")) () (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "endKey") (ELit (LInt 1)))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EVar "stringByteLength") (EFieldAccess (EVar "receipt") "text")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "end")) (ELit (LInt 31)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "end") (ELit (LInt 1))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "changed or unterminated receipt"))) (EFieldAccess (EVar "receipt") "origin"))) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EFieldAccess (EVar "receipt") "text")) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "changed receipt text"))) (EFieldAccess (EVar "receipt") "origin"))) (EMatch (EApp (EApp (EVar "recheck") (EVar "registry")) (EVar "receipt")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "receiptTokens") (EVar "mode")) (EVar "receipt")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "Ok" (PVar "written")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "prependChecked") (EVar "written")) (EFieldAccess (EVar "receipt") "origin")) (EVar "tokens"))) (EBinOp "::" (EFieldAccess (EVar "receipt") "output") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))))))))))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 31))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unmatched receipt end"))) (EVar "moduleOrigin"))) (EIf (EApp (EVar "space") (EVar "c")) (EBlock (DoLet false false (PVar "next") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EBinOp "==" (EVar "mode") (EVar "Verdict"))) (EApp (EApp (EVar "inertLineEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "next")) (EVar "copied")) (EVar "tokens")) (EVar "chunks")))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 59))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (EVar "Instruction")) (EBinOp "==" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes")))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "receipt ends inside a line comment"))) (EVar "moduleOrigin"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EVar "tokens")) (EVar "chunks"))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 34))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "end")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (ELit (LString "\"\""))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks")))) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "c") (ELit (LInt 37)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 34)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (ELam ((PVar "end")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "end") (EBinOp "+" (EVar "i") (ELit (LInt 3))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "empty global name requests implicit LLVM numbering"))) (EVar "moduleOrigin"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EApp (EVar "canonicalName") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "end")) (EVar "text")))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks"))))) (EBlock (DoLet false false (PVar "end") (EIf (EApp (EVar "punct") (EVar "c")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EVar "i")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EApp (EVar "canonicalName") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "end")) (EVar "text"))) (EApp (EApp (EApp (EApp (EVar "tokenSlice") (EVar "c")) (EVar "i")) (EVar "end")) (EVar "text")))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks"))))))))))))))
(DTypeSig false "receiptTokens" (TyFun (TyCon "ScanMode") (TyFun (TyCon "Receipt") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "receiptTokens" ((PCon "Verdict") (PVar "receipt")) (EApp (EVar "Ok") (EFieldAccess (EVar "receipt") "brief")))
(DFunDef false "receiptTokens" (PWild (PVar "receipt")) (EApp (EVar "rawTokens") (EFieldAccess (EVar "receipt") "output")))
(DTypeSig false "briefTokens" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "briefTokens" ((PVar "tokens")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (ELit (LString "call"))) (EVar "False")) (EVar "moduleOrigin")) (EApp (EApp (EVar "filter") (ELam ((PVar "token")) (EApp (EVar "isGlobal") (EApp (EVar "tokenText") (EVar "token"))))) (EVar "tokens"))))
(DTypeSig false "inertLineEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "inertLineEnd" ((PVar "bytes") (PVar "start")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "start")) (ELit (LInt 32))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "start") (ELit (LInt 1)))) (ELit (LInt 32)))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EVar "start")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "<" (EVar "end") (ELit (LInt 0))) (EVar "start") (EVar "end")))) (EVar "start")))
(DTypeSig false "inertEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "inertEnd" ((PVar "bytes") (PVar "i") (PVar "depth")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "i") (EUnOp "-" (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "c") (ELit (LInt 33)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 30)))) (EBinOp "==" (EVar "c") (ELit (LInt 31)))) (EUnOp "-" (ELit (LInt 1))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 40))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 41))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EApp (EApp (EApp (EVar "opensAuditedWord") (EVar "bytes")) (EVar "i")) (EVar "c")) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth"))))))))))
(DTypeSig false "opensAuditedWord" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 99))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 97))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 108)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 108)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 105))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 110))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 118)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 116))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 97))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 105)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 108)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 100))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 101))))
(DFunDef false "opensAuditedWord" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "recheck" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Expected")))) (TyFun (TyCon "Receipt") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "Unit")))))
(DFunDef false "recheck" ((PCon "None") PWild) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "recheck" ((PCon "Some" (PTuple (PVar "reg") (PVar "expected"))) (PVar "receipt")) (EMatch (EFieldAccess (EVar "receipt") "sym") (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "sym")) () (EBlock (DoLet false false (PVar "actual") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" (PVar "actual") PWild PWild PWild)) () (EVar "actual")) (arm (PCon "None") () (EVar "sym")))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "checkCall") (EVar "actual")) (EFieldAccess (EVar "receipt") "shape")) (EFieldAccess (EVar "receipt") "origin")) (EVar "reg"))))))))
(DTypeSig false "tokenText" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "tokenText" ((PCon "Token" (PVar "text") PWild PWild)) (EVar "text"))
(DTypeSig false "hex" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "hex" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 70)))) (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 102)))) (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EIf (EVar "otherwise") (EUnOp "-" (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "nameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "nameBytes" ((PVar "bytes") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 1)))) (EApp (EVar "reverseL") (EVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 92))) (EBinOp ">=" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 0)))) (EBinOp ">=" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "nameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 16))) (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EVar "acc"))) (EApp (EApp (EApp (EVar "nameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (EVar "acc"))))))
(DTypeSig false "sameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "sameBytes" ((PVar "bytes") (PList) (PVar "i")) (EBinOp "==" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))))
(DFunDef false "sameBytes" ((PVar "bytes") (PCons (PVar "c") (PVar "rest")) (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (EVar "c")) (EApp (EApp (EApp (EVar "sameBytes") (EVar "bytes")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "escapedNameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "escapedNameBytes" ((PVar "bytes") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EVar "acc"))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "digits") (ELit (LString "0123456789abcdef"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "/" (EVar "c") (ELit (LInt 16)))) (EBinOp "+" (EBinOp "/" (EVar "c") (ELit (LInt 16))) (ELit (LInt 1)))) (EVar "digits"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "%" (EVar "c") (ELit (LInt 16)))) (EBinOp "+" (EBinOp "%" (EVar "c") (ELit (LInt 16))) (ELit (LInt 1)))) (EVar "digits"))) (DoExpr (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ""))) (EVar "acc")))))))
(DTypeSig false "decimalTail" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "decimalTail" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "True") (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 57)))) (EApp (EApp (EVar "decimalTail") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "zeroEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "zeroEnd" ((PVar "bytes") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 1)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 48)))) (EApp (EApp (EVar "zeroEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "canonicalName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "canonicalName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@\""))) (EVar "name")) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "nameBytes") (EApp (EVar "byteBlockFromString") (EVar "name"))) (ELit (LInt 2))) (EListLit))) (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromIntArray") (EApp (EVar "arrayFromList") (EVar "decoded")))) (DoLet false false (PVar "value") (EApp (EVar "byteBlockToString") (EVar "bytes"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "sameBytes") (EApp (EVar "byteBlockFromString") (EVar "value"))) (EVar "decoded")) (ELit (LInt 0))) (EBinOp "++" (ELit (LString "@")) (EVar "value")) (EBinOp "++" (ELit (LString "!llvm-id:")) (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (ELit (LInt 0))) (EListLit)))))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "name"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "0"))) (EBinOp "<=" (EVar "first") (ELit (LString "9")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "decimalTail") (EVar "bytes")) (ELit (LInt 1))) (EBinOp "++" (ELit (LString "!llvm-slot:")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "zeroEnd") (EVar "bytes")) (ELit (LInt 1)))) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "name"))) (EVar "name")))) (EVar "name")))) (EVar "name"))))
(DTypeSig false "isGlobal" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isGlobal" ((PVar "s")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "s")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "!"))) (EVar "s")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-id:"))) (EVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-slot:"))) (EVar "s"))))))
(DTypeSig false "needsQuotes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "needsQuotes" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "==" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "digit") (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57))))) (DoLet false false (PVar "letter") (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "digit")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "digit") (EVar "letter")) (EBinOp "==" (EVar "c") (ELit (LInt 36)))) (EBinOp "==" (EVar "c") (ELit (LInt 45)))) (EBinOp "==" (EVar "c") (ELit (LInt 46)))) (EBinOp "==" (EVar "c") (ELit (LInt 95)))))) (EVar "True") (EApp (EApp (EVar "needsQuotes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "needsEscape" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "needsEscape" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 32))) (EBinOp "==" (EVar "c") (ELit (LInt 127)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 92)))) (EApp (EApp (EVar "needsEscape") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "errorName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errorName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-id:"))) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (ELit (LString "\""))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-slot:"))) (EVar "name")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 11))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "value"))) (DoExpr (EIf (EApp (EApp (EVar "needsEscape") (EVar "bytes")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (ELit (LInt 0))) (EListLit))) (ELit (LString "\""))) (EIf (EApp (EApp (EVar "needsQuotes") (EVar "bytes")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "value")) (ELit (LString "\""))) (EVar "value"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLocal" ((PVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "s")))
(DTypeSig false "modifierOf" (TyFun (TyCon "String") (TyCon "CallModifier")))
(DFunDef false "modifierOf" ((PLit (LString "tail"))) (EVar "TailCall"))
(DFunDef false "modifierOf" ((PLit (LString "musttail"))) (EVar "MustTailCall"))
(DFunDef false "modifierOf" ((PLit (LString "notail"))) (EVar "NoTailCall"))
(DFunDef false "modifierOf" (PWild) (EVar "OrdinaryCall"))
(DTypeSig false "conventionOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "CallConvention"))))
(DFunDef false "conventionOf" ((PList)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "tailcc")) PWild)) (EApp (EVar "Some") (EVar "TailCC")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "fastcc")) PWild)) (EApp (EVar "Some") (EVar "FastCC")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "ccc")) PWild)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "conventionOf" ((PCons (PVar "token") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "cc"))) (EBinOp "&&" (EApp (EApp (EVar "stringEndsWith") (ELit (LString "cc"))) (EVar "token")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "token"))))) (EVar "None") (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "("))) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "token"))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EVar "otherwise") (EApp (EVar "conventionOf") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "callConventionOf" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "CallConvention"))))
(DFunDef false "callConventionOf" ((PList)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "callConventionOf" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "text") (ELit (LString "tailcc"))) (EApp (EVar "Some") (EVar "TailCC")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "fastcc"))) (EApp (EVar "Some") (EVar "FastCC")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "ccc"))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "cc"))) (EBinOp "&&" (EApp (EApp (EVar "stringEndsWith") (ELit (LString "cc"))) (EVar "text")) (EApp (EVar "not") (EApp (EVar "isLocal") (EVar "text"))))) (EVar "None") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "isLocal") (EVar "text"))) (EBinOp "==" (EVar "text") (ELit (LString "(")))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EVar "otherwise") (EApp (EVar "callConventionOf") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "namedCallee" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "namedCallee" ((PList)) (EVar "None"))
(DFunDef false "namedCallee" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) (PVar "rest")))) (EIf (EApp (EVar "isLocal") (EVar "text")) (EMatch (EApp (EApp (EVar "afterParens") (EVar "rest")) (ELit (LInt 0))) (arm (PAs "after" (PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) PWild))) ((GBool (EBinOp "||" (EApp (EVar "isGlobal") (EVar "name")) (EApp (EVar "isLocal") (EVar "name"))))) (EApp (EVar "namedCallee") (EVar "after"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "namedCallee" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "Some") (EVar "text")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "="))) (EBinOp "==" (EVar "text") (ELit (LString ";")))) (EBinOp "==" (EVar "text") (ELit (LString "call")))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EBinOp "==" (EVar "text") (ELit (LString "ret")))) (EBinOp "==" (EVar "text") (ELit (LString "define")))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "namedCallee") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "afterParens" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "afterParens" ((PList) PWild) (EListLit))
(DFunDef false "afterParens" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EListLit) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "rest") (EApp (EApp (EVar "afterParens") (EVar "rest")) (EBinOp "+" (EVar "depth") (EIf (EBinOp "==" (EVar "text") (ELit (LString "("))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))))))))
(DData Private "CallFact" () ((variant "CallFact" (ConNamed (field "modifier" (TyCon "CallModifier")) (field "convention" (TyApp (TyCon "Option") (TyCon "CallConvention"))) (field "callee" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "CallFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CallFact" ((rf "modifier" (PVar "$der$a0")) (rf "convention" (PVar "$der$a1")) (rf "callee" (PVar "$der$a2"))) false) (PRec "CallFact" ((rf "modifier" (PVar "$der$b0")) (rf "convention" (PVar "$der$b1")) (rf "callee" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig false "callFacts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "CallFact"))))
(DFunDef false "callFacts" ((PVar "tokens")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "callFactsGo") (EVar "tokens")) (ELit (LString ""))) (EListLit))))
(DTypeSig false "callFactsGo" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CallFact")) (TyApp (TyCon "List") (TyCon "CallFact"))))))
(DFunDef false "callFactsGo" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "callFactsGo" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "previous") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EMatch (EApp (EVar "namedCallee") (EVar "rest")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EBinOp "::" (EApp (EApp (EApp (EVar "CallFact") (EApp (EVar "modifierOf") (EVar "previous"))) (EApp (EVar "callConventionOf") (EVar "rest"))) (EVar "name")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EVar "acc")))) (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EVar "acc"))))
(DData Private "Expected" () ((variant "Expected" (ConPos (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolLinkage") (TyCon "SymbolOrigin")))) ())
(DTypeSig false "expectedMap" (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Expected"))))))
(DFunDef false "expectedMap" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "expectedMap" ((PCons (PCon "SymbolDeclaration" (PVar "sym") (PVar "proto") (PVar "linkage") (PVar "origin")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "acc")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "origin")) (EVar "origin"))) (EApp (EApp (EVar "expectedMap") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "Expected") (EVar "sym")) (EVar "proto")) (EVar "linkage")) (EVar "origin"))) (EVar "acc")))))))
(DTypeSig false "texts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "texts" ((PVar "ts")) (EApp (EApp (EVar "map") (EVar "tokenText")) (EVar "ts")))
(DTypeSig false "typeWords" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typeWords" ((PVar "s")) (EMatch (EApp (EVar "rawTokens") (EVar "s")) (arm (PCon "Ok" (PVar "ts")) () (EApp (EVar "texts") (EVar "ts"))) (arm (PCon "Err" PWild) () (EListLit (EVar "s")))))
(DTypeSig false "suffix" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "suffix" ((PVar "wanted") (PVar "actual")) (EApp (EApp (EVar "starts") (EApp (EVar "reverseL") (EVar "wanted"))) (EApp (EVar "reverseL") (EVar "actual"))))
(DTypeSig false "starts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "starts" ((PList) PWild) (EVar "True"))
(DFunDef false "starts" (PWild (PList)) (EVar "False"))
(DFunDef false "starts" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "starts") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "paramWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramWords" ((PVar "words")) (EMatch (EApp (EVar "reverseL") (EVar "words")) (arm (PCons (PVar "last") (PVar "earlier")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "earlier"))) (EApp (EVar "isLocal") (EVar "last"))) (EApp (EVar "reverseL") (EVar "earlier")) (EVar "words"))) (arm PWild () (EVar "words"))))
(DTypeSig false "paramShape" (TyFun (TyCon "LlvmParam") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramShape" ((PCon "LlvmParam" (PVar "ty") (PVar "suffix"))) (EApp (EVar "paramWords") (EApp (EVar "typeWords") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "params" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Token")))))))))
(DFunDef false "params" ((PList) PWild PWild PWild) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated function parameter list"))) (EVar "moduleOrigin"))))
(DFunDef false "params" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth") (PVar "current") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EIf (EApp (EVar "isEmpty") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "paramWords") (EApp (EVar "reverseL") (EVar "current"))) (EVar "acc")))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ","))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (EVar "depth")) (EListLit)) (EBinOp "::" (EApp (EVar "paramWords") (EApp (EVar "reverseL") (EVar "current"))) (EVar "acc"))) (EBlock (DoLet false false (PVar "delta") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "("))) (EBinOp "==" (EVar "text") (ELit (LString "[")))) (EBinOp "==" (EVar "text") (ELit (LString "{")))) (EBinOp "==" (EVar "text") (ELit (LString "<")))) (ELit (LInt 1)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "text") (ELit (LString "]")))) (EBinOp "==" (EVar "text") (ELit (LString "}")))) (EBinOp "==" (EVar "text") (ELit (LString ">")))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (EBinOp "+" (EVar "depth") (EVar "delta"))) (EBinOp "::" (EVar "text") (EVar "current"))) (EVar "acc")))))))
(DTypeSig false "functionHead" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "functionHead" ((PList) PWild) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "function header without a name"))) (EVar "moduleOrigin"))))
(DFunDef false "functionHead" ((PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) (PVar "rest"))) (PVar "before")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (ELit (LInt 0))) (EListLit)) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ps") (PVar "after")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EVar "reverseL") (EVar "before")) (EVar "ps") (EVar "after"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "functionHead" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "before")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "define"))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "nested function header"))) (EVar "moduleOrigin"))) (EApp (EApp (EVar "functionHead") (EVar "rest")) (EBinOp "::" (EVar "text") (EVar "before")))))
(DTypeSig false "shapeDefect" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect")))))
(DFunDef false "shapeDefect" ((PVar "name") (PVar "proto") (PVar "at")) (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EApp (EVar "errorName") (EVar "name"))) (EApp (EVar "DataProto") (ELit (LString "incompatible materialized declaration")))) (EVar "proto")) (EVar "at")) (EVar "at")))
(DTypeSig false "admitFunction" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "SymbolLinkage") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "admitFunction" ((PVar "name") (PVar "ret") (PVar "ps") (PVar "linkage") (PVar "expected") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")) (EVar "moduleOrigin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")))) (arm (PCon "Some" (PCon "Expected" PWild (PVar "proto") (PVar "registered") (PVar "at"))) () (EMatch (EVar "proto") (arm (PCon "FuncProto" (PVar "convention") (PVar "r") (PVar "parameters") PWild) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "conventionOf") (EVar "ret")) (EApp (EVar "Some") (EVar "convention"))) (EApp (EVar "not") (EApp (EApp (EVar "suffix") (EApp (EVar "typeWords") (EVar "r"))) (EVar "ret")))) (EBinOp "/=" (EVar "ps") (EApp (EApp (EVar "map") (EVar "paramShape")) (EVar "parameters")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at"))) (EIf (EBinOp "/=" (EVar "linkage") (EVar "registered")) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "at"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at")))))))))
(DTypeSig false "prefixTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "prefixTokens" ((PList) PWild) (EVar "True"))
(DFunDef false "prefixTokens" (PWild (PList)) (EVar "False"))
(DFunDef false "prefixTokens" ((PCons (PVar "word") (PVar "rest")) (PCons (PCon "Token" (PVar "found") PWild PWild) (PVar "after"))) (EBinOp "&&" (EBinOp "==" (EVar "word") (EVar "found")) (EApp (EApp (EVar "prefixTokens") (EVar "rest")) (EVar "after"))))
(DTypeSig false "dataHead" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "dataHead" ((PList) PWild) (EVar "None"))
(DFunDef false "dataHead" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "external")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "external"))) (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "True")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "global"))) (EBinOp "==" (EVar "text") (ELit (LString "constant")))) (EApp (EVar "Some") (ETuple (EVar "external") (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "define"))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EApp (EVar "isGlobal") (EVar "text"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "external")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "inventory" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "inventory" ((PList) PWild (PVar "seen")) (EApp (EVar "Ok") (EVar "seen")))
(DFunDef false "inventory" ((PCons (PCon "Token" (PVar "keyword") PWild PWild) (PVar "rest")) (PVar "expected") (PVar "seen")) (EIf (EBinOp "||" (EBinOp "==" (EVar "keyword") (ELit (LString "define"))) (EBinOp "==" (EVar "keyword") (ELit (LString "declare")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "functionHead") (EVar "rest")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "ret") (PVar "ps") (PVar "after")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitFunction") (EVar "name")) (EVar "ret")) (EVar "ps")) (EIf (EBinOp "==" (EVar "keyword") (ELit (LString "define"))) (EVar "SymbolDefined") (EVar "SymbolDeclared"))) (EVar "expected")) (EVar "seen"))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "inventory") (EVar "after")) (EVar "expected")) (EVar "next")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inventory" ((PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "=")) PWild PWild) (PVar "rest"))) (PVar "expected") (PVar "seen")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")) (EVar "moduleOrigin"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "False"))) (arm (PTuple (PCon "Some" (PCon "Expected" PWild (PAs "proto" (PCon "DataProto" (PVar "ty"))) (PVar "linkage") (PVar "at"))) (PCon "Some" (PTuple (PVar "external") (PVar "after")))) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "prefixTokens") (EApp (EVar "typeWords") (EVar "ty"))) (EVar "after"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at"))) (EIf (EBinOp "/=" (EVar "external") (EBinOp "==" (EVar "linkage") (EVar "SymbolDeclared"))) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "at"))) (EApp (EApp (EApp (EVar "inventory") (EVar "rest")) (EVar "expected")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))))) (arm (PTuple (PCon "Some" (PCon "Expected" PWild (PVar "proto") PWild (PVar "at"))) PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inventory" ((PCons PWild (PVar "rest")) (PVar "expected") (PVar "seen")) (EApp (EApp (EApp (EVar "inventory") (EVar "rest")) (EVar "expected")) (EVar "seen")))
(DTypeSig false "gapNames" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "gapNames" ((PCon "ClosedOutput") PWild) (EVar "omEmpty"))
(DFunDef false "gapNames" ((PCon "RecordedGaps" (PVar "syms")) (PVar "reg")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "s")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "isExcused") (EVar "s")) (EVar "reg")))) (EVar "syms")))) (EVar "omEmpty")))
(DTypeSig false "missingDeclarations" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "SymbolDefect"))))))
(DFunDef false "missingDeclarations" ((PVar "expected") (PVar "seen") (PVar "gaps")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "gaps"))) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" (PVar "sym") PWild PWild (PVar "at"))) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "at")))) (arm (PCon "None") () (EListLit)))))) (EApp (EVar "omKeys") (EVar "expected"))))
(DTypeSig false "wholeDeclarations" (TyFun (TyCon "ModuleScope") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "SymbolDefect"))))))
(DFunDef false "wholeDeclarations" ((PCon "ModuleHalf") PWild PWild) (EListLit))
(DFunDef false "wholeDeclarations" ((PCon "WholeModule") (PVar "entries") (PVar "gaps")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "SymbolDeclaration" (PAs "sym" (PCon "Generated" PWild)) PWild (PCon "SymbolDeclared") (PVar "at")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (EVar "gaps")) (EListLit) (EListLit (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "at"))))) (arm PWild () (EListLit))))) (EVar "entries")))
(DData Private "UseDefects" () ((variant "UseDefects" (ConNamed (field "uncovered" (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (field "undefined" (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (field "named" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "useOrigin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))))))
(DFunDef false "useOrigin" ((PLit (LString "define")) (PVar "rest") (PVar "expected") (PVar "current")) (EMatch (EApp (EApp (EVar "functionHead") (EVar "rest")) (EListLit)) (arm (PCon "Ok" (PTuple (PVar "name") PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "None") () (EVar "moduleOrigin")))) (arm (PCon "Err" PWild) () (EVar "current"))))
(DFunDef false "useOrigin" ((PVar "name") (PCons (PCon "Token" (PLit (LString "=")) PWild PWild) PWild) (PVar "expected") (PVar "current")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "None") () (EVar "moduleOrigin"))) (EIf (EVar "otherwise") (EVar "current") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "useOrigin" (PWild PWild PWild (PVar "current")) (EVar "current"))
(DTypeSig false "useDefects" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyCon "UseDefects"))))))))))
(DFunDef false "useDefects" ((PList) PWild PWild PWild (PVar "fastNamed") PWild (PVar "uncovered") (PVar "undefined")) (EApp (EApp (EApp (EVar "UseDefects") (EApp (EVar "reverseL") (EVar "uncovered"))) (EApp (EVar "reverseL") (EVar "undefined"))) (EVar "fastNamed")))
(DFunDef false "useDefects" ((PCons (PCon "Token" (PVar "text") (PVar "checked") (PVar "receiptOrigin")) (PVar "rest")) (PVar "expected") (PVar "seen") (PVar "gaps") (PVar "fastNamed") (PVar "current") (PVar "uncovered") (PVar "undefined")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "useOrigin") (EVar "text")) (EVar "rest")) (EVar "expected")) (EVar "current"))) (DoLet false false (PVar "origin") (EIf (EVar "checked") (EVar "receiptOrigin") (EVar "next"))) (DoLet false false (PVar "direct") (EBinOp "&&" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EApp (EVar "isSome") (EApp (EVar "namedCallee") (EVar "rest"))))) (DoLet false false (PVar "modifier") (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "tail"))) (EBinOp "==" (EVar "text") (ELit (LString "musttail")))) (EBinOp "==" (EVar "text") (ELit (LString "notail"))))) (DoLet false false (PVar "fast") (EBinOp "&&" (EApp (EVar "not") (EVar "checked")) (EApp (EApp (EVar "isFastFunction") (EVar "text")) (EVar "expected")))) (DoLet false false (PVar "escaped") (EBinOp "&&" (EVar "fast") (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "fastNamed")))) (DoLet false false (PVar "fastNext") (EIf (EVar "fast") (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "fastNamed")) (EVar "fastNamed"))) (DoLet false false (PVar "uncoveredFast") (EIf (EVar "escaped") (EBinOp "::" (EApp (EApp (EVar "UncheckedText") (ELit (LString "a fastcc function used other than as a direct callee"))) (EVar "origin")) (EVar "uncovered")) (EVar "uncovered"))) (DoLet false false (PVar "uncoveredNext") (EIf (EBinOp "&&" (EBinOp "||" (EVar "direct") (EVar "modifier")) (EApp (EVar "not") (EVar "checked"))) (EBinOp "::" (EApp (EApp (EVar "UncheckedText") (ELit (LString "uncovered named call or call modifier"))) (EVar "origin")) (EVar "uncoveredFast")) (EVar "uncoveredFast"))) (DoLet false false (PVar "undefinedNext") (EIf (EBinOp "&&" (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "gaps"))))) (EBinOp "::" (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "text"))) (EVar "origin")) (EVar "undefined")) (EVar "undefined"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "rest")) (EVar "expected")) (EVar "seen")) (EVar "gaps")) (EVar "fastNext")) (EVar "next")) (EVar "uncoveredNext")) (EVar "undefinedNext")))))
(DTypeSig false "isFastFunction" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyCon "Bool"))))
(DFunDef false "isFastFunction" ((PVar "name") (PVar "expected")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild (PCon "FuncProto" (PCon "FastCC") PWild PWild PWild) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "finishCheckedText" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "finishCheckedText" ((PVar "policy") (PVar "reg") (PCon "CallCoverage" PWild (PVar "entries") PWild) (PVar "text")) (EMatch (EApp (EApp (EVar "expectedMap") (EApp (EVar "declarations") (EVar "reg"))) (EVar "omEmpty")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PVar "expected")) () (EBlock (DoLet false false (PVar "audit") (ERecordCreate "Audit" ((fa "moduleText" (EVar "text")) (fa "moduleBytes" (EApp (EVar "byteBlockFromString") (EVar "text"))) (fa "entries" (EVar "entries")) (fa "registry" (EVar "reg")) (fa "expected" (EVar "expected")) (fa "declared" (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EVar "expected"))) (fa "gaps" (EApp (EApp (EVar "gapNames") (EVar "policy")) (EVar "reg")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "auditChunks") (EVar "audit")) (ELit (LInt 0))) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)) (arm (PCon "Some" (PVar "stripped")) () (EApp (EVar "Ok") (EVar "stripped"))) (arm (PCon "None") () (EApp (EVar "finishWholeText") (EVar "audit")))))))))
(DData Private "Audit" () ((variant "Audit" (ConNamed (field "moduleText" (TyCon "String")) (field "moduleBytes" (TyCon "ByteBlock")) (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Receipt"))) (field "registry" (TyCon "SymbolRegistry")) (field "expected" (TyApp (TyCon "OrdMap") (TyCon "Expected"))) (field "declared" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "gaps" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "auditChunks" (TyFun (TyCon "Audit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "auditChunks" ((PVar "audit") (PVar "start") (PVar "seen") (PVar "named") (PVar "done")) (EIf (EBinOp ">=" (EVar "start") (EApp (EVar "byteBlockLength") (EFieldAccess (EVar "audit") "moduleBytes"))) (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EApp (EApp (EVar "missingDeclarations") (EFieldAccess (EVar "audit") "expected")) (EVar "seen")) (EFieldAccess (EVar "audit") "gaps"))) (EApp (EVar "isEmpty") (EApp (EApp (EApp (EVar "wholeDeclarations") (EApp (EVar "registryScope") (EFieldAccess (EVar "audit") "registry"))) (EApp (EVar "declarations") (EFieldAccess (EVar "audit") "registry"))) (EFieldAccess (EVar "audit") "gaps")))) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EVar "done")))) (EVar "None")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "chunkEnd") (EFieldAccess (EVar "audit") "moduleBytes")) (EBinOp "+" (EVar "start") (ELit (LInt 65536))))) (DoLet false false (PVar "chunk") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EFieldAccess (EVar "audit") "moduleText"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "chunk")) (EApp (EVar "byteBlockFromString") (EVar "chunk"))) (EFieldAccess (EVar "audit") "entries")) (EVar "Verdict")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "audit") "registry") (EFieldAccess (EVar "audit") "expected")))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "raw") (PVar "stripped"))) () (EMatch (EApp (EApp (EApp (EVar "inventory") (EVar "raw")) (EFieldAccess (EVar "audit") "expected")) (EVar "seen")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "seen2")) () (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "raw")) (EFieldAccess (EVar "audit") "expected")) (EFieldAccess (EVar "audit") "declared")) (EFieldAccess (EVar "audit") "gaps")) (EVar "named")) (EVar "moduleOrigin")) (EListLit)) (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "balanced") (EVar "raw")) (ELit (LInt 0))) (EApp (EVar "isEmpty") (EFieldAccess (EVar "uses") "uncovered"))) (EApp (EVar "isEmpty") (EFieldAccess (EVar "uses") "undefined"))) (EApp (EApp (EApp (EApp (EApp (EVar "auditChunks") (EVar "audit")) (EVar "end")) (EVar "seen2")) (EFieldAccess (EVar "uses") "named")) (EBinOp "::" (EVar "stripped") (EVar "done"))) (EVar "None"))))))))))))
(DTypeSig false "chunkEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "chunkEnd" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EApp (EVar "byteBlockLength") (EVar "bytes")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 10))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 100)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 101)))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 102))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 99))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EVar "chunkEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "balanced" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "balanced" ((PList) (PVar "depth")) (EBinOp "==" (EVar "depth") (ELit (LInt 0))))
(DFunDef false "balanced" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "("))) (EApp (EApp (EVar "balanced") (EVar "rest")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "balanced") (EVar "rest")) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balanced") (EVar "rest")) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "finishWholeText" (TyFun (TyCon "Audit") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))
(DFunDef false "finishWholeText" ((PVar "audit")) (EBlock (DoLet false false (PVar "expected") (EFieldAccess (EVar "audit") "expected")) (DoLet false false (PVar "gaps") (EFieldAccess (EVar "audit") "gaps")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EFieldAccess (EVar "audit") "moduleText")) (EFieldAccess (EVar "audit") "moduleBytes")) (EFieldAccess (EVar "audit") "entries")) (EVar "Module")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "audit") "registry") (EVar "expected")))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PTuple (PVar "raw") (PVar "stripped"))) () (EMatch (EApp (EApp (EApp (EVar "inventory") (EVar "raw")) (EVar "expected")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PVar "seen")) () (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "raw")) (EVar "expected")) (EVar "seen")) (EVar "gaps")) (EVar "omEmpty")) (EVar "moduleOrigin")) (EListLit)) (EListLit))) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "uses") "uncovered") (EApp (EApp (EApp (EVar "missingDeclarations") (EVar "expected")) (EVar "seen")) (EVar "gaps"))) (EFieldAccess (EVar "uses") "undefined")) (EApp (EApp (EApp (EVar "wholeDeclarations") (EApp (EVar "registryScope") (EFieldAccess (EVar "audit") "registry"))) (EApp (EVar "declarations") (EFieldAccess (EVar "audit") "registry"))) (EVar "gaps")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "defects")) (EApp (EVar "Ok") (EVar "stripped")) (EApp (EVar "Err") (EVar "defects"))))))))))))
(DTypeSig true "finishUncheckedText" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "finishUncheckedText" ((PVar "policy") (PVar "reg") (PVar "coverage") (PVar "text")) (EMatch (EApp (EApp (EVar "stripReceipts") (EVar "coverage")) (EVar "text")) (arm (PCon "Some" (PVar "stripped")) () (EApp (EVar "Ok") (EVar "stripped"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EVar "policy")) (EVar "reg")) (EVar "coverage")) (EVar "text")))))
(DTypeSig false "stripReceipts" (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripReceipts" ((PCon "CallCoverage" PWild (PVar "entries") PWild) (PVar "text")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EApp (EVar "byteBlockFromString") (EVar "text"))) (EVar "entries")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DTypeSig false "stripGo" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "stripGo" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "i") (PVar "copied") (PVar "chunks")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp ">" (EVar "c") (ELit (LInt 59))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "copied")) (EVar "chunks")) (EIf (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks"))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 30))) (EMatch (EApp (EApp (EApp (EApp (EVar "receiptAt") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "i")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "receipt") (PVar "end"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "::" (EFieldAccess (EVar "receipt") "output") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 31))) (EVar "None") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 59))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EVar "i"))) (EVar "copied")) (EVar "chunks")) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 34))) (EMatch (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "end")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "end")) (EVar "copied")) (EVar "chunks")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "copied")) (EVar "chunks")))))))))))
(DTypeSig false "receiptAt" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Receipt") (TyCon "Int"))))))))
(DFunDef false "receiptAt" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "i")) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 76))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (EVar "None") (EBlock (DoLet false false (PVar "endKey") (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "endKey")) (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "endKey")) (ELit (LInt 58)))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "entries"))) (ELam ((PVar "receipt")) (ELet false (PVar "start") (EBinOp "+" (EVar "endKey") (ELit (LInt 1))) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EVar "stringByteLength") (EFieldAccess (EVar "receipt") "text"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "end")) (ELit (LInt 31)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "end") (ELit (LInt 1))))))) (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EFieldAccess (EVar "receipt") "text"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "receipt") (EVar "end")))))))))))))
(DTypeSig true "fastDefines" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallCoverage") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fastDefines" ((PVar "reg") (PVar "internal") (PCon "CallCoverage" PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "receipts") (EApp (EVar "values") (EVar "entries"))) (DoLet false false (PVar "pointerTails") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "caller"))) (EApp (EApp (EVar "filter") (EVar "isPointerTail")) (EVar "receipts")))) (EVar "omEmpty"))) (DoLet false false (PVar "signatures") (EApp (EApp (EApp (EApp (EVar "fastSignatures") (EVar "reg")) (EApp (EApp (EVar "omFromNames") (EVar "internal")) (EVar "omEmpty"))) (EVar "pointerTails")) (EApp (EVar "declarations") (EVar "reg")))) (DoExpr (EApp (EApp (EApp (EVar "chooseFast") (EApp (EApp (EVar "tailGraph") (EVar "receipts")) (EVar "omEmpty"))) (EVar "signatures")) (EApp (EVar "omKeys") (EVar "signatures"))))))
(DTypeSig false "isPointerTail" (TyFun (TyCon "Receipt") (TyCon "Bool")))
(DFunDef false "isPointerTail" ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "modifier") (EVar "MustTailCall")) (EApp (EVar "isNone") (EFieldAccess (EVar "r") "sym"))))
(DTypeSig false "fastSignatures" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "fastSignatures" ((PVar "reg") (PVar "internal") (PVar "pointerTails") (PVar "declared")) (ELetGroup ((lgb "candidate" (clause ((PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") PWild) (PCon "SymbolDefined") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "internal")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "pointerTails")))) (EApp (EVar "not") (EApp (EApp (EVar "isReferenced") (EVar "name")) (EVar "reg")))) (EListLit (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))) (EVar "ps"))))) (ELit (LString ")"))))) (EListLit))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "candidate")) (EVar "declared"))) (EVar "omEmpty"))))
(DTypeSig false "tailGraph" (TyFun (TyApp (TyCon "List") (TyCon "Receipt")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tailGraph" ((PList) (PVar "graph")) (EVar "graph"))
(DFunDef false "tailGraph" ((PCons (PVar "r") (PVar "rest")) (PVar "graph")) (EMatch (ETuple (EFieldAccess (EVar "r") "modifier") (EFieldAccess (EVar "r") "sym")) (arm (PTuple (PCon "MustTailCall") (PCon "Some" (PVar "sym"))) () (EBlock (DoLet false false (PVar "callee") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EApp (EApp (EVar "tailGraph") (EVar "rest")) (EApp (EApp (EApp (EVar "linkTo") (EVar "callee")) (EFieldAccess (EVar "r") "caller")) (EApp (EApp (EApp (EVar "linkTo") (EFieldAccess (EVar "r") "caller")) (EVar "callee")) (EVar "graph"))))))) (arm PWild () (EApp (EApp (EVar "tailGraph") (EVar "rest")) (EVar "graph")))))
(DTypeSig false "linkTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkTo" ((PVar "from") (PVar "to") (PVar "graph")) (EApp (EApp (EApp (EVar "omInsert") (EVar "from")) (EBinOp "::" (EVar "to") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "graph"))))) (EVar "graph")))
(DTypeSig false "chooseFast" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chooseFast" ((PVar "graph") (PVar "signatures") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EBlock (DoLet false false (PTuple (PVar "seen2") (PVar "members")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EListLit (EVar "name"))) (EVar "seen")) (EListLit))) (DoLet false false (PVar "signature") (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "signatures"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "m")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "signatures")) (EVar "signature")))) (EVar "members")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EBinOp "++" (EVar "members") (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty")) (EListLit))))
(DTypeSig false "tailComponent" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "tailComponent" (PWild (PList) (PVar "seen") (PVar "acc")) (ETuple (EVar "seen") (EVar "acc")))
(DFunDef false "tailComponent" ((PVar "graph") (PCons (PVar "name") (PVar "stack")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EVar "stack")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "graph"))) (EVar "stack"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "name") (EVar "acc")))))
(DTypeSig true "retuneCoverage" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CallCoverage") (TyCon "CallCoverage"))))
(DFunDef false "retuneCoverage" ((PVar "fast") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EApp (EApp (EVar "omMapValues") (EApp (EVar "retuneReceipt") (EVar "fast"))) (EVar "entries"))) (EVar "caller")))
(DTypeSig false "retuneReceipt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Receipt") (TyCon "Receipt"))))
(DFunDef false "retuneReceipt" ((PVar "fast") (PVar "r")) (EMatch (ETuple (EFieldAccess (EVar "r") "sym") (EFieldAccess (EVar "r") "shape")) (arm (PTuple (PCon "Some" (PCon "Generated" (PVar "name"))) (PCon "CallShape" (PCon "TailCC") (PVar "ret") (PVar "operands"))) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "fast")))) (EBlock (DoLet false false (PVar "before") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EFieldAccess (EVar "r") "modifier")))) (ELit (LString "call tailcc ")))) (DoExpr (ERecordUpdate (EVar "r") ((fa "output" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EFieldAccess (EVar "r") "modifier")))) (ELit (LString "call fastcc "))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EVar "stringByteLength") (EVar "before"))) (EApp (EVar "stringByteLength") (EFieldAccess (EVar "r") "text"))) (EFieldAccess (EVar "r") "text")))) (fa "shape" (EApp (EApp (EApp (EVar "CallShape") (EVar "FastCC")) (EVar "ret")) (EVar "operands")))))))) (arm PWild () (EVar "r"))))
(DTypeSig true "unwrappedDefines" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unwrappedDefines" ((PVar "reg") (PCon "CallCoverage" PWild (PVar "entries") PWild)) (ELetGroup ((lgb "unwrapped" (clause ((PVar "wide") (PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" (PCon "TailCC") PWild (PVar "ps") PWild) (PCon "SymbolDefined") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "wide")) (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 8))) (EApp (EApp (EVar "map") (ELam ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))) (EVar "ps"))) (ELit (LInt 0)))) (EListLit (EVar "name")) (EListLit))) (clause (PWild PWild) (EListLit)))) (EBlock (DoLet false false (PVar "wide") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "caller"))) (EApp (EApp (EVar "filter") (EVar "isWideTail")) (EApp (EVar "values") (EVar "entries"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "unwrapped") (EVar "wide"))) (EApp (EVar "declarations") (EVar "reg")))))))
(DTypeSig false "isWideTail" (TyFun (TyCon "Receipt") (TyCon "Bool")))
(DFunDef false "isWideTail" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "shape") (arm (PCon "CallShape" (PCon "TailCC") PWild (PVar "operands")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 6))) (EVar "operands")) (ELit (LInt 1))) (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 8))) (EVar "operands")) (ELit (LInt 0)))))) (arm PWild () (EVar "False"))))
(DTypeSig false "stackWords" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "stackWords" ((PVar "words") (PVar "operands")) (EBlock (DoLet false false (PVar "doubles") (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "double"))))) (EVar "operands"))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "doubles") (ELit (LInt 8)))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EBinOp "-" (EApp (EVar "length") (EVar "operands")) (EVar "doubles")) (EVar "words")))))))
(DTypeSig true "anchorCalls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallCoverage") (TyTuple (TyCon "CallCoverage") (TyCon "Bool"))))))))
(DFunDef false "anchorCalls" ((PVar "callsBack") (PVar "reg") (PVar "internal") (PVar "lines") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "definedName")) (EApp (EVar "declarations") (EVar "reg")))) (EVar "omEmpty"))) (DoLet false false (PVar "calls") (EApp (EApp (EApp (EVar "graphCalls") (EVar "callsBack")) (EVar "defined")) (EVar "entries"))) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EApp (EVar "callGraph") (EVar "reg")) (EVar "internal")) (EVar "defined")) (EVar "calls"))) (DoLet false false (PVar "candidates") (EApp (EApp (EVar "filterMap") (ELam ((PVar "call")) (EIf (EApp (EApp (EVar "onCycle") (EVar "graph")) (EVar "call")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "call") "key") (EFieldAccess (EVar "call") "receipt"))) (EVar "None")))) (EVar "calls"))) (DoLet false false (PVar "strict") (EIf (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "r"))) (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")))) (EVar "candidates")) (EApp (EApp (EVar "returnedReceipts") (EVar "lines")) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "chosen") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") (PVar "r"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "strict")))))) (EVar "candidates"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "r"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "anchored") (EVar "r"))) (EVar "acc")))) (EVar "entries")) (EVar "chosen"))) (EVar "caller")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "chosen")))))))
(DTypeSig false "anchored" (TyFun (TyCon "Receipt") (TyCon "Receipt")))
(DFunDef false "anchored" ((PVar "r")) (ERecordUpdate (EVar "r") ((fa "output" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "output"))) (ELit (LString "\n  "))) (EApp (EVar "$core.display") (EVar "anchorText"))) (ELit (LString "")))))))
(DTypeSig false "anchorText" (TyCon "String"))
(DFunDef false "anchorText" () (ELit (LString "call void @llvm.sideeffect()")))
(DData Private "CallGraph" () ((variant "CallGraph" (ConNamed (field "cycles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "transferring" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tailCalled" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "anywhere" (TyCon "String"))
(DFunDef false "anywhere" () (ELit (LString "*")))
(DData Private "GraphCall" () ((variant "GraphCall" (ConNamed (field "key" (TyCon "String")) (field "receipt" (TyCon "Receipt")) (field "to" (TyCon "String"))))) ())
(DTypeSig false "graphCalls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyApp (TyCon "List") (TyCon "GraphCall"))))))
(DFunDef false "graphCalls" ((PVar "callsBack") (PVar "defined") (PVar "entries")) (ELetGroup ((lgb "add" (clause ((PVar "acc") (PVar "key") (PVar "r")) (EMatch (EFieldAccess (EVar "r") "sym") (arm (PCon "Some" (PCon "Foreign" (PVar "name"))) ((GBool (EApp (EVar "not") (EApp (EVar "callsBack") (EVar "name"))))) (EVar "acc")) (arm (PCon "Some" (PCon "Generated" (PVar "name"))) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EBinOp "::" (ERecordCreate "GraphCall" ((fa "key" (EVar "key")) (fa "receipt" (EVar "r")) (fa "to" (EVar "name")))) (EVar "acc"))) (arm PWild () (EBinOp "::" (ERecordCreate "GraphCall" ((fa "key" (EVar "key")) (fa "receipt" (EVar "r")) (fa "to" (EVar "anywhere")))) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "add")) (EListLit)) (EVar "entries"))))
(DTypeSig false "callGraph" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GraphCall")) (TyCon "CallGraph"))))))
(DFunDef false "callGraph" ((PVar "reg") (PVar "internal") (PVar "defined") (PVar "calls")) (EBlock (DoLet false false (PVar "private") (EApp (EApp (EVar "omFromNames") (EVar "internal")) (EVar "omEmpty"))) (DoLet false false (PVar "half") (EBinOp "==" (EApp (EVar "registryScope") (EVar "reg")) (EVar "ModuleHalf"))) (DoLet false false (PVar "open") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "isReferenced") (EVar "name")) (EVar "reg")) (EBinOp "&&" (EVar "half") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private"))))))) (EApp (EVar "omKeys") (EVar "defined")))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "call")) (EApp (EApp (EApp (EVar "linkTo") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller")) (EFieldAccess (EVar "call") "to")) (EVar "acc")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "anywhere")) (EVar "open")) (EVar "omEmpty"))) (EVar "calls"))) (DoLet false false (PVar "cycles") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "names"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "intToString") (EVar "i"))) (EVar "seen")))) (EVar "acc")) (EVar "names")))) (EVar "omEmpty")) (EApp (EVar "indexed") (EApp (EApp (EVar "tarjanSCCs") (EBinOp "::" (EVar "anywhere") (EApp (EVar "omKeys") (EVar "defined")))) (EVar "edges"))))) (DoLet false false (PVar "transfers") (EApp (EApp (EVar "filter") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "call") "receipt") "modifier") (EVar "MustTailCall")) (EBinOp "/=" (EFieldAccess (EVar "call") "to") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller"))))) (EVar "calls"))) (DoLet false false (PVar "outside") (EIf (EVar "half") (EListLit (EVar "anywhere")) (EListLit))) (DoLet false false (PVar "tails") (EApp (EApp (EVar "filter") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "call") "receipt") "modifier") (EVar "NoTailCall")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller")) (EVar "cycles")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "call") "to")) (EVar "cycles")))))) (EVar "calls"))) (DoExpr (ERecordCreate "CallGraph" ((fa "cycles" (EVar "cycles")) (fa "transferring" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "cycles")))) (EBinOp "++" (EVar "outside") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller"))) (EVar "transfers"))))) (EVar "omEmpty"))) (fa "tailCalled" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "open") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (EFieldAccess (EVar "call") "to"))) (EVar "tails")))) (EVar "omEmpty"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "SymbolDeclaration") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" PWild PWild PWild PWild) (PCon "SymbolDefined") PWild)) (EListLit (EVar "name")))
(DFunDef false "definedName" (PWild) (EListLit))
(DTypeSig false "onCycle" (TyFun (TyCon "CallGraph") (TyFun (TyCon "GraphCall") (TyCon "Bool"))))
(DFunDef false "onCycle" ((PVar "graph") (PVar "call")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "call") "receipt")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "MustTailCall")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "caller")) (EFieldAccess (EVar "graph") "tailCalled"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "caller")) (EFieldAccess (EVar "graph") "cycles")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "call") "to")) (EFieldAccess (EVar "graph") "cycles"))) (arm (PTuple (PCon "Some" (PVar "from")) (PCon "Some" (PVar "to"))) () (EBinOp "&&" (EBinOp "==" (EVar "from") (EVar "to")) (EApp (EApp (EVar "omHasKey") (EVar "from")) (EFieldAccess (EVar "graph") "transferring")))) (arm PWild () (EVar "False")))))))
(DTypeSig false "returnedReceipts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "returnedReceipts" ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EVar "rest") (arm (PCons (PVar "after") PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "  ret "))) (EVar "after")))) (EMatch (EApp (EVar "receiptKey") (EVar "line")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EVar "acc"))))) (arm PWild () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EVar "acc")))))
(DFunDef false "returnedReceipts" ((PList) (PVar "acc")) (EVar "acc"))
(DTypeSig false "receiptKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "receiptKey" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\u{1e}L"))) (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "marked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ":"))) (EVar "marked"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "callConventionText" false) (mem "LlvmSymbol" true) (mem "ModuleScope" true) (mem "registryScope" false) (mem "LlvmParam" true) (mem "Prototype" true) (mem "CallShape" true) (mem "SymbolRegistry" false) (mem "SymbolDefect" true) (mem "SymbolDeclaration" true) (mem "SymbolLinkage" true) (mem "checkCall" false) (mem "symbolName" false) (mem "declarations" false) (mem "isExcused" false) (mem "isReferenced" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("map") ((mem "foldWithKey" false) (mem "values" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("string") ((mem "splitOnce" false) (mem "startsWith" false))))
(DData Public "CallModifier" () ((variant "OrdinaryCall" (ConPos)) (variant "TailCall" (ConPos)) (variant "MustTailCall" (ConPos)) (variant "NoTailCall" (ConPos))) ())
(DImpl true "Eq" ((TyCon "CallModifier")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OrdinaryCall") (PCon "OrdinaryCall")) () (EVar "True")) (arm (PTuple (PCon "TailCall") (PCon "TailCall")) () (EVar "True")) (arm (PTuple (PCon "MustTailCall") (PCon "MustTailCall")) () (EVar "True")) (arm (PTuple (PCon "NoTailCall") (PCon "NoTailCall")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "CallModifier")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OrdinaryCall") () (ELit (LString "OrdinaryCall"))) (arm (PCon "TailCall") () (ELit (LString "TailCall"))) (arm (PCon "MustTailCall") () (ELit (LString "MustTailCall"))) (arm (PCon "NoTailCall") () (ELit (LString "NoTailCall")))))))
(DData Public "CoveragePolicy" () ((variant "ClosedOutput" (ConPos)) (variant "RecordedGaps" (ConPos (TyApp (TyCon "List") (TyCon "LlvmSymbol"))))) ())
(DData Private "Token" () ((variant "Token" (ConPos (TyCon "String") (TyCon "Bool") (TyCon "SymbolOrigin")))) ())
(DData Private "ScanMode" () ((variant "Instruction" (ConPos)) (variant "Module" (ConPos)) (variant "Verdict" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScanMode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instruction") (PCon "Instruction")) () (EVar "True")) (arm (PTuple (PCon "Module") (PCon "Module")) () (EVar "True")) (arm (PTuple (PCon "Verdict") (PCon "Verdict")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Private "Receipt" () ((variant "Receipt" (ConNamed (field "text" (TyCon "String")) (field "output" (TyCon "String")) (field "sym" (TyApp (TyCon "Option") (TyCon "LlvmSymbol"))) (field "shape" (TyCon "CallShape")) (field "modifier" (TyCon "CallModifier")) (field "origin" (TyCon "SymbolOrigin")) (field "brief" (TyApp (TyCon "List") (TyCon "Token"))) (field "caller" (TyCon "String"))))) ())
(DData Abstract "CallCoverage" () ((variant "CallCoverage" (ConPos (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyCon "String")))) ())
(DTypeSig true "emptyCoverage" (TyCon "CallCoverage"))
(DFunDef false "emptyCoverage" () (EApp (EApp (EApp (EVar "CallCoverage") (ELit (LInt 0))) (EVar "omEmpty")) (ELit (LString ""))))
(DTypeSig true "enterDefine" (TyFun (TyCon "String") (TyFun (TyCon "CallCoverage") (TyCon "CallCoverage"))))
(DFunDef false "enterDefine" ((PVar "name") (PCon "CallCoverage" (PVar "next") (PVar "entries") PWild)) (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EVar "entries")) (EVar "name")))
(DTypeSig true "currentDefine" (TyFun (TyCon "CallCoverage") (TyCon "String")))
(DFunDef false "currentDefine" ((PCon "CallCoverage" PWild PWild (PVar "name"))) (EVar "name"))
(DTypeSig false "moduleOrigin" (TyCon "SymbolOrigin"))
(DFunDef false "moduleOrigin" () (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "module"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "modifierText" (TyFun (TyCon "CallModifier") (TyCon "String")))
(DFunDef false "modifierText" ((PCon "OrdinaryCall")) (ELit (LString "")))
(DFunDef false "modifierText" ((PCon "TailCall")) (ELit (LString "tail ")))
(DFunDef false "modifierText" ((PCon "MustTailCall")) (ELit (LString "musttail ")))
(DFunDef false "modifierText" ((PCon "NoTailCall")) (ELit (LString "notail ")))
(DTypeSig true "checkedCall" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallModifier") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "SymbolRegistry") (TyCon "CallCoverage") (TyCon "String")))))))))))
(DFunDef false "checkedCall" ((PVar "reg") (PVar "modifier")) (EApp (EApp (EApp (EVar "checkedCallWithConvention") (EVar "reg")) (EVar "modifier")) (EVar "CCall")))
(DTypeSig true "checkedCallWithConvention" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallModifier") (TyFun (TyCon "CallConvention") (TyFun (TyCon "LlvmSymbol") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "SymbolRegistry") (TyCon "CallCoverage") (TyCon "String"))))))))))))
(DFunDef false "checkedCallWithConvention" ((PVar "reg") (PVar "modifier") (PVar "convention") (PVar "sym") (PVar "ret") (PVar "ops") (PVar "origin") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (ELet false (PVar "shape") (EApp (EApp (EApp (EVar "CallShape") (EVar "convention")) (EVar "ret")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ops"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkCall") (EVar "sym")) (EVar "shape")) (EVar "origin")) (EVar "reg"))) (ELam ((PVar "reg2")) (ELet false (PVar "arguments") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ty") (PVar "operand"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "operand"))) (ELit (LString ""))))) (EVar "ops"))) (ELet false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EVar "modifier")))) (ELit (LString "call "))) (EApp (EVar "$core.display") (EApp (EVar "callConventionText") (EVar "convention")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " @"))) (EApp (EVar "$core.display") (EApp (EVar "symbolName") (EVar "sym")))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "arguments"))) (ELit (LString ")"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "rawTokens") (EVar "text")) (arm (PCon "Err" (PCon "UncheckedText" (PVar "reason") PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (EVar "reason")) (EVar "origin")))) (arm (PVar "result") () (EVar "result")))) (ELam ((PVar "tokens")) (EIf (EBinOp "/=" (EApp (EVar "callFacts") (EVar "tokens")) (EListLit (EApp (EApp (EApp (EVar "CallFact") (EVar "modifier")) (EApp (EVar "Some") (EVar "convention"))) (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "checked instruction must contain exactly one matching named call"))) (EVar "origin"))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "next"))) (DoLet false false (PVar "receipt") (ERecordCreate "Receipt" ((fa "text" (EVar "text")) (fa "output" (EVar "text")) (fa "sym" (EApp (EVar "Some") (EVar "sym"))) (fa "shape" (EVar "shape")) (fa "modifier" (EVar "modifier")) (fa "origin" (EVar "origin")) (fa "brief" (EApp (EVar "briefTokens") (EVar "tokens"))) (fa "caller" (EVar "caller"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "reg2") (EApp (EApp (EApp (EVar "CallCoverage") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "receipt")) (EVar "entries"))) (EVar "caller")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1e}L")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\u{1f}"))))))))))))))))
(DTypeSig true "checkedClosureCall" (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "CallCoverage") (TyCon "String")))))))))
(DFunDef false "checkedClosureCall" ((PVar "modifier") (PVar "pointer") (PVar "words")) (EApp (EApp (EApp (EApp (EVar "checkedNativeIndirectCall") (EVar "modifier")) (EVar "pointer")) (ELit (LString "i64"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "word")) (ETuple (ELit (LString "i64")) (EVar "word")))) (EVar "words"))))
(DTypeSig true "checkedNativeIndirectCall" (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "CallCoverage") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "CallCoverage") (TyCon "String"))))))))))
(DFunDef false "checkedNativeIndirectCall" ((PVar "modifier") (PVar "pointer") (PVar "ret") (PVar "ops") (PVar "origin") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (ELet false (PVar "arguments") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ty") (PVar "value"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString ""))))) (EVar "ops"))) (ELet false (PVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EVar "modifier")))) (ELit (LString "call tailcc "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "pointer"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "arguments"))) (ELit (LString ")"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rawTokens") (EVar "text"))) (ELam ((PVar "tokens")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "rawTokens") (EVar "pointer"))) (ELam ((PVar "pointerTokens")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EApp (EMethodRef "map") (EVar "tokenText")) (EVar "pointerTokens")) (EListLit (EVar "pointer"))) (EApp (EVar "not") (EApp (EVar "isLocal") (EVar "pointer")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "callFacts") (EVar "tokens"))))) (EBinOp "/=" (EApp (EApp (EDictApp "count") (ELam ((PVar "token")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "tokenText") (EVar "token"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))))))) (EVar "tokens")) (ELit (LInt 1)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "native indirect call requires one local code pointer"))) (EVar "origin"))) (EBlock (DoLet false false (PVar "key") (EApp (EVar "intToString") (EVar "next"))) (DoLet false false (PVar "receipt") (ERecordCreate "Receipt" ((fa "text" (EVar "text")) (fa "output" (EVar "text")) (fa "sym" (EVar "None")) (fa "shape" (EApp (EApp (EApp (EVar "CallShape") (EVar "TailCC")) (EVar "ret")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ops")))) (fa "modifier" (EVar "modifier")) (fa "origin" (EVar "origin")) (fa "brief" (EApp (EVar "briefTokens") (EVar "tokens"))) (fa "caller" (EVar "caller"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "CallCoverage") (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "receipt")) (EVar "entries"))) (EVar "caller")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1e}L")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\u{1f}")))))))))))))))
(DTypeSig false "byte" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "byte" ((PVar "bytes") (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes")))) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bytes"))))
(DTypeSig false "space" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "space" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 0))) (EBinOp "==" (EVar "c") (ELit (LInt 32)))) (EBinOp "==" (EVar "c") (ELit (LInt 9)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EBinOp "==" (EVar "c") (ELit (LInt 13)))))
(DTypeSig false "punct" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "punct" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 40))) (EBinOp "==" (EVar "c") (ELit (LInt 41)))) (EBinOp "==" (EVar "c") (ELit (LInt 91)))) (EBinOp "==" (EVar "c") (ELit (LInt 93)))) (EBinOp "==" (EVar "c") (ELit (LInt 123)))) (EBinOp "==" (EVar "c") (ELit (LInt 125)))) (EBinOp "==" (EVar "c") (ELit (LInt 60)))) (EBinOp "==" (EVar "c") (ELit (LInt 62)))) (EBinOp "==" (EVar "c") (ELit (LInt 44)))) (EBinOp "==" (EVar "c") (ELit (LInt 61)))) (EBinOp "==" (EVar "c") (ELit (LInt 58)))) (EBinOp "==" (EVar "c") (ELit (LInt 42)))))
(DTypeSig false "boundary" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "boundary" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "space") (EVar "c"))) (EApp (EVar "punct") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LInt 59)))))
(DTypeSig false "tokenSlice" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "tokenSlice" ((PLit (LInt 40)) PWild PWild PWild) (ELit (LString "(")))
(DFunDef false "tokenSlice" ((PLit (LInt 41)) PWild PWild PWild) (ELit (LString ")")))
(DFunDef false "tokenSlice" ((PLit (LInt 91)) PWild PWild PWild) (ELit (LString "[")))
(DFunDef false "tokenSlice" ((PLit (LInt 93)) PWild PWild PWild) (ELit (LString "]")))
(DFunDef false "tokenSlice" ((PLit (LInt 123)) PWild PWild PWild) (ELit (LString "{")))
(DFunDef false "tokenSlice" ((PLit (LInt 125)) PWild PWild PWild) (ELit (LString "}")))
(DFunDef false "tokenSlice" ((PLit (LInt 60)) PWild PWild PWild) (ELit (LString "<")))
(DFunDef false "tokenSlice" ((PLit (LInt 62)) PWild PWild PWild) (ELit (LString ">")))
(DFunDef false "tokenSlice" ((PLit (LInt 44)) PWild PWild PWild) (ELit (LString ",")))
(DFunDef false "tokenSlice" ((PLit (LInt 61)) PWild PWild PWild) (ELit (LString "=")))
(DFunDef false "tokenSlice" ((PLit (LInt 58)) PWild PWild PWild) (ELit (LString ":")))
(DFunDef false "tokenSlice" ((PLit (LInt 42)) PWild PWild PWild) (ELit (LString "*")))
(DFunDef false "tokenSlice" (PWild (PVar "start") (PVar "end") (PVar "text")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")))
(DTypeSig false "wordEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wordEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57))))) (EBinOp "==" (EVar "c") (ELit (LInt 95)))) (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "space") (EVar "c"))) (EApp (EVar "punct") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LInt 59)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 30)))) (EBinOp "==" (EVar "c") (ELit (LInt 31)))) (EVar "i") (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "quotedEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "Int")))))
(DFunDef false "quotedEnd" ((PVar "bytes") (PVar "i")) (EMatch (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (arm (PVar "c") ((GBool (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated quoted text"))) (EVar "moduleOrigin")))) (arm (PLit (LInt 34)) () (EApp (EVar "Ok") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PLit (LInt 92)) () (EIf (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated escape"))) (EVar "moduleOrigin"))) (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (arm PWild () (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "lineEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EBinOp "==" (EVar "c") (ELit (LInt 13)))) (EVar "i") (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "keyEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "keyEnd" ((PVar "bytes") (PVar "i")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))
(DTypeSig false "prependChecked" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "prependChecked" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "prependChecked" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "origin") (PVar "acc")) (EApp (EApp (EApp (EVar "prependChecked") (EVar "rest")) (EVar "origin")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EVar "text")) (EVar "True")) (EVar "origin")) (EVar "acc"))))
(DTypeSig false "rawTokens" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "rawTokens" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EApp (EVar "byteBlockFromString") (EVar "text"))) (EVar "omEmpty")) (EVar "Instruction")) (EVar "None")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "tokens") PWild) () (EApp (EVar "Ok") (EVar "tokens")))))))
(DTypeSig false "scan" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "ScanMode") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Expected")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyApp (TyCon "List") (TyCon "Token")) (TyCon "String")))))))))))))
(DFunDef false "scan" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "mode") (PVar "registry") (PVar "i") (PVar "copied") (PVar "tokens") (PVar "chunks")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "tokens")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 30))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mode") (EVar "Instruction")) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 76)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "malformed or nested receipt"))) (EVar "moduleOrigin"))) (EBlock (DoLet false false (PVar "endKey") (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "endKey")) (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "endKey")) (ELit (LInt 58)))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "malformed receipt key"))) (EVar "moduleOrigin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "entries")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unknown receipt"))) (EVar "moduleOrigin")))) (arm (PCon "Some" (PVar "receipt")) () (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "endKey") (ELit (LInt 1)))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EVar "stringByteLength") (EFieldAccess (EVar "receipt") "text")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "end")) (ELit (LInt 31)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "end") (ELit (LInt 1))))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "changed or unterminated receipt"))) (EFieldAccess (EVar "receipt") "origin"))) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EFieldAccess (EVar "receipt") "text")) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "changed receipt text"))) (EFieldAccess (EVar "receipt") "origin"))) (EMatch (EApp (EApp (EVar "recheck") (EVar "registry")) (EVar "receipt")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "receiptTokens") (EVar "mode")) (EVar "receipt")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EVar "d"))) (arm (PCon "Ok" (PVar "written")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "prependChecked") (EVar "written")) (EFieldAccess (EVar "receipt") "origin")) (EVar "tokens"))) (EBinOp "::" (EFieldAccess (EVar "receipt") "output") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))))))))))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 31))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unmatched receipt end"))) (EVar "moduleOrigin"))) (EIf (EApp (EVar "space") (EVar "c")) (EBlock (DoLet false false (PVar "next") (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EBinOp "==" (EVar "mode") (EVar "Verdict"))) (EApp (EApp (EVar "inertLineEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "next")) (EVar "copied")) (EVar "tokens")) (EVar "chunks")))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 59))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "mode") (EVar "Instruction")) (EBinOp "==" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes")))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "receipt ends inside a line comment"))) (EVar "moduleOrigin"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EVar "tokens")) (EVar "chunks"))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 34))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELam ((PVar "end")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (ELit (LString "\"\""))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks")))) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "c") (ELit (LInt 37)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 34)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (ELam ((PVar "end")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "end") (EBinOp "+" (EVar "i") (ELit (LInt 3))))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "empty global name requests implicit LLVM numbering"))) (EVar "moduleOrigin"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EApp (EVar "canonicalName") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "end")) (EVar "text")))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks"))))) (EBlock (DoLet false false (PVar "end") (EIf (EApp (EVar "punct") (EVar "c")) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EVar "wordEnd") (EVar "bytes")) (EVar "i")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "mode")) (EVar "registry")) (EVar "end")) (EVar "copied")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EApp (EVar "canonicalName") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "i")) (EVar "end")) (EVar "text"))) (EApp (EApp (EApp (EApp (EVar "tokenSlice") (EVar "c")) (EVar "i")) (EVar "end")) (EVar "text")))) (EVar "False")) (EVar "moduleOrigin")) (EVar "tokens"))) (EVar "chunks"))))))))))))))
(DTypeSig false "receiptTokens" (TyFun (TyCon "ScanMode") (TyFun (TyCon "Receipt") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "Token"))))))
(DFunDef false "receiptTokens" ((PCon "Verdict") (PVar "receipt")) (EApp (EVar "Ok") (EFieldAccess (EVar "receipt") "brief")))
(DFunDef false "receiptTokens" (PWild (PVar "receipt")) (EApp (EVar "rawTokens") (EFieldAccess (EVar "receipt") "output")))
(DTypeSig false "briefTokens" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "Token"))))
(DFunDef false "briefTokens" ((PVar "tokens")) (EBinOp "::" (EApp (EApp (EApp (EVar "Token") (ELit (LString "call"))) (EVar "False")) (EVar "moduleOrigin")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "token")) (EApp (EVar "isGlobal") (EApp (EVar "tokenText") (EVar "token"))))) (EVar "tokens"))))
(DTypeSig false "inertLineEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "inertLineEnd" ((PVar "bytes") (PVar "start")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "start")) (ELit (LInt 32))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "start") (ELit (LInt 1)))) (ELit (LInt 32)))) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EVar "start")) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp "<" (EVar "end") (ELit (LInt 0))) (EVar "start") (EVar "end")))) (EVar "start")))
(DTypeSig false "inertEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "inertEnd" ((PVar "bytes") (PVar "i") (PVar "depth")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EBinOp "==" (EVar "c") (ELit (LInt 10)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EVar "i") (EUnOp "-" (ELit (LInt 1)))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 64))) (EBinOp "==" (EVar "c") (ELit (LInt 33)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 30)))) (EBinOp "==" (EVar "c") (ELit (LInt 31)))) (EUnOp "-" (ELit (LInt 1))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 40))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 41))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EApp (EApp (EApp (EVar "opensAuditedWord") (EVar "bytes")) (EVar "i")) (EVar "c")) (EUnOp "-" (ELit (LInt 1))) (EApp (EApp (EApp (EVar "inertEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth"))))))))))
(DTypeSig false "opensAuditedWord" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 99))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 97))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 108)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 108)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 105))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 110))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 118)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 116))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 97))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 105)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 108)))))
(DFunDef false "opensAuditedWord" ((PVar "bytes") (PVar "i") (PLit (LInt 100))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 101))))
(DFunDef false "opensAuditedWord" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "recheck" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Expected")))) (TyFun (TyCon "Receipt") (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyCon "Unit")))))
(DFunDef false "recheck" ((PCon "None") PWild) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "recheck" ((PCon "Some" (PTuple (PVar "reg") (PVar "expected"))) (PVar "receipt")) (EMatch (EFieldAccess (EVar "receipt") "sym") (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "sym")) () (EBlock (DoLet false false (PVar "actual") (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" (PVar "actual") PWild PWild PWild)) () (EVar "actual")) (arm (PCon "None") () (EVar "sym")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "checkCall") (EVar "actual")) (EFieldAccess (EVar "receipt") "shape")) (EFieldAccess (EVar "receipt") "origin")) (EVar "reg"))))))))
(DTypeSig false "tokenText" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "tokenText" ((PCon "Token" (PVar "text") PWild PWild)) (EVar "text"))
(DTypeSig false "hex" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "hex" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 70)))) (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 102)))) (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EIf (EVar "otherwise") (EUnOp "-" (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "nameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "nameBytes" ((PVar "bytes") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 1)))) (EApp (EVar "reverseL") (EVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 92))) (EBinOp ">=" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 0)))) (EBinOp ">=" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "nameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "::" (EBinOp "+" (EBinOp "*" (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LInt 16))) (EApp (EVar "hex") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))))) (EVar "acc"))) (EApp (EApp (EApp (EVar "nameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (EVar "acc"))))))
(DTypeSig false "sameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "sameBytes" ((PVar "bytes") (PList) (PVar "i")) (EBinOp "==" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))))
(DFunDef false "sameBytes" ((PVar "bytes") (PCons (PVar "c") (PVar "rest")) (PVar "i")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (EVar "c")) (EApp (EApp (EApp (EVar "sameBytes") (EVar "bytes")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "escapedNameBytes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "escapedNameBytes" ((PVar "bytes") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EVar "acc"))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "digits") (ELit (LString "0123456789abcdef"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "/" (EVar "c") (ELit (LInt 16)))) (EBinOp "+" (EBinOp "/" (EVar "c") (ELit (LInt 16))) (ELit (LInt 1)))) (EVar "digits"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "%" (EVar "c") (ELit (LInt 16)))) (EBinOp "+" (EBinOp "%" (EVar "c") (ELit (LInt 16))) (ELit (LInt 1)))) (EVar "digits"))) (DoExpr (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ""))) (EVar "acc")))))))
(DTypeSig false "decimalTail" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "decimalTail" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "True") (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 57)))) (EApp (EApp (EVar "decimalTail") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "zeroEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "zeroEnd" ((PVar "bytes") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 1)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 48)))) (EApp (EApp (EVar "zeroEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "canonicalName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "canonicalName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@\""))) (EVar "name")) (EBlock (DoLet false false (PVar "decoded") (EApp (EApp (EApp (EVar "nameBytes") (EApp (EVar "byteBlockFromString") (EVar "name"))) (ELit (LInt 2))) (EListLit))) (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromIntArray") (EApp (EVar "arrayFromList") (EVar "decoded")))) (DoLet false false (PVar "value") (EApp (EVar "byteBlockToString") (EVar "bytes"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "sameBytes") (EApp (EVar "byteBlockFromString") (EVar "value"))) (EVar "decoded")) (ELit (LInt 0))) (EBinOp "++" (ELit (LString "@")) (EVar "value")) (EBinOp "++" (ELit (LString "!llvm-id:")) (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (ELit (LInt 0))) (EListLit)))))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "name")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "name"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "0"))) (EBinOp "<=" (EVar "first") (ELit (LString "9")))) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "name"))) (DoExpr (EIf (EApp (EApp (EVar "decimalTail") (EVar "bytes")) (ELit (LInt 1))) (EBinOp "++" (ELit (LString "!llvm-slot:")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "zeroEnd") (EVar "bytes")) (ELit (LInt 1)))) (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "name"))) (EVar "name")))) (EVar "name")))) (EVar "name"))))
(DTypeSig false "isGlobal" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isGlobal" ((PVar "s")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "s")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "!"))) (EVar "s")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-id:"))) (EVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-slot:"))) (EVar "s"))))))
(DTypeSig false "needsQuotes" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "needsQuotes" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "==" (EApp (EVar "byteBlockLength") (EVar "bytes")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoLet false false (PVar "digit") (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57))))) (DoLet false false (PVar "letter") (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))))) (DoExpr (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "digit")) (EApp (EVar "not") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EVar "digit") (EVar "letter")) (EBinOp "==" (EVar "c") (ELit (LInt 36)))) (EBinOp "==" (EVar "c") (ELit (LInt 45)))) (EBinOp "==" (EVar "c") (ELit (LInt 46)))) (EBinOp "==" (EVar "c") (ELit (LInt 95)))))) (EVar "True") (EApp (EApp (EVar "needsQuotes") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "needsEscape" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "needsEscape" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EVar "False") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "c") (ELit (LInt 32))) (EBinOp "==" (EVar "c") (ELit (LInt 127)))) (EBinOp "==" (EVar "c") (ELit (LInt 34)))) (EBinOp "==" (EVar "c") (ELit (LInt 92)))) (EApp (EApp (EVar "needsEscape") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))
(DTypeSig false "errorName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errorName" ((PVar "name")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-id:"))) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 9))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (ELit (LString "\""))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "!llvm-slot:"))) (EVar "name")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 11))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name")) (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "name"))) (EVar "name"))) (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "value"))) (DoExpr (EIf (EApp (EApp (EVar "needsEscape") (EVar "bytes")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "escapedNameBytes") (EVar "bytes")) (ELit (LInt 0))) (EListLit))) (ELit (LString "\""))) (EIf (EApp (EApp (EVar "needsQuotes") (EVar "bytes")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EVar "value")) (ELit (LString "\""))) (EVar "value"))))))))
(DTypeSig false "isLocal" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLocal" ((PVar "s")) (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "s")))
(DTypeSig false "modifierOf" (TyFun (TyCon "String") (TyCon "CallModifier")))
(DFunDef false "modifierOf" ((PLit (LString "tail"))) (EVar "TailCall"))
(DFunDef false "modifierOf" ((PLit (LString "musttail"))) (EVar "MustTailCall"))
(DFunDef false "modifierOf" ((PLit (LString "notail"))) (EVar "NoTailCall"))
(DFunDef false "modifierOf" (PWild) (EVar "OrdinaryCall"))
(DTypeSig false "conventionOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "CallConvention"))))
(DFunDef false "conventionOf" ((PList)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "tailcc")) PWild)) (EApp (EVar "Some") (EVar "TailCC")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "fastcc")) PWild)) (EApp (EVar "Some") (EVar "FastCC")))
(DFunDef false "conventionOf" ((PCons (PLit (LString "ccc")) PWild)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "conventionOf" ((PCons (PVar "token") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "cc"))) (EBinOp "&&" (EApp (EApp (EVar "stringEndsWith") (ELit (LString "cc"))) (EVar "token")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "token"))))) (EVar "None") (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (ELit (LString "("))) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "token"))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EVar "otherwise") (EApp (EVar "conventionOf") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "callConventionOf" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "CallConvention"))))
(DFunDef false "callConventionOf" ((PList)) (EApp (EVar "Some") (EVar "CCall")))
(DFunDef false "callConventionOf" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest"))) (EIf (EBinOp "==" (EVar "text") (ELit (LString "tailcc"))) (EApp (EVar "Some") (EVar "TailCC")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "fastcc"))) (EApp (EVar "Some") (EVar "FastCC")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "ccc"))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "cc"))) (EBinOp "&&" (EApp (EApp (EVar "stringEndsWith") (ELit (LString "cc"))) (EVar "text")) (EApp (EVar "not") (EApp (EVar "isLocal") (EVar "text"))))) (EVar "None") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "isLocal") (EVar "text"))) (EBinOp "==" (EVar "text") (ELit (LString "(")))) (EApp (EVar "Some") (EVar "CCall")) (EIf (EVar "otherwise") (EApp (EVar "callConventionOf") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "namedCallee" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "namedCallee" ((PList)) (EVar "None"))
(DFunDef false "namedCallee" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) (PVar "rest")))) (EIf (EApp (EVar "isLocal") (EVar "text")) (EMatch (EApp (EApp (EVar "afterParens") (EVar "rest")) (ELit (LInt 0))) (arm (PAs "after" (PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) PWild))) ((GBool (EBinOp "||" (EApp (EVar "isGlobal") (EVar "name")) (EApp (EVar "isLocal") (EVar "name"))))) (EApp (EVar "namedCallee") (EVar "after"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "namedCallee" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest"))) (EIf (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "Some") (EVar "text")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "="))) (EBinOp "==" (EVar "text") (ELit (LString ";")))) (EBinOp "==" (EVar "text") (ELit (LString "call")))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EBinOp "==" (EVar "text") (ELit (LString "ret")))) (EBinOp "==" (EVar "text") (ELit (LString "define")))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "namedCallee") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "afterParens" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Token")))))
(DFunDef false "afterParens" ((PList) PWild) (EListLit))
(DFunDef false "afterParens" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EListLit) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EVar "rest") (EApp (EApp (EVar "afterParens") (EVar "rest")) (EBinOp "+" (EVar "depth") (EIf (EBinOp "==" (EVar "text") (ELit (LString "("))) (ELit (LInt 1)) (EIf (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))))))))
(DData Private "CallFact" () ((variant "CallFact" (ConNamed (field "modifier" (TyCon "CallModifier")) (field "convention" (TyApp (TyCon "Option") (TyCon "CallConvention"))) (field "callee" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "CallFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "CallFact" ((rf "modifier" (PVar "$der$a0")) (rf "convention" (PVar "$der$a1")) (rf "callee" (PVar "$der$a2"))) false) (PRec "CallFact" ((rf "modifier" (PVar "$der$b0")) (rf "convention" (PVar "$der$b1")) (rf "callee" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DTypeSig false "callFacts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "CallFact"))))
(DFunDef false "callFacts" ((PVar "tokens")) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "callFactsGo") (EVar "tokens")) (ELit (LString ""))) (EListLit))))
(DTypeSig false "callFactsGo" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CallFact")) (TyApp (TyCon "List") (TyCon "CallFact"))))))
(DFunDef false "callFactsGo" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "callFactsGo" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "previous") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EMatch (EApp (EVar "namedCallee") (EVar "rest")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EBinOp "::" (EApp (EApp (EApp (EVar "CallFact") (EApp (EVar "modifierOf") (EVar "previous"))) (EApp (EVar "callConventionOf") (EVar "rest"))) (EVar "name")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EVar "acc")))) (EApp (EApp (EApp (EVar "callFactsGo") (EVar "rest")) (EVar "text")) (EVar "acc"))))
(DData Private "Expected" () ((variant "Expected" (ConPos (TyCon "LlvmSymbol") (TyCon "Prototype") (TyCon "SymbolLinkage") (TyCon "SymbolOrigin")))) ())
(DTypeSig false "expectedMap" (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Expected"))))))
(DFunDef false "expectedMap" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EVar "acc")))
(DFunDef false "expectedMap" ((PCons (PCon "SymbolDeclaration" (PVar "sym") (PVar "proto") (PVar "linkage") (PVar "origin")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "acc")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "origin")) (EVar "origin"))) (EApp (EApp (EVar "expectedMap") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EApp (EApp (EVar "Expected") (EVar "sym")) (EVar "proto")) (EVar "linkage")) (EVar "origin"))) (EVar "acc")))))))
(DTypeSig false "texts" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "texts" ((PVar "ts")) (EApp (EApp (EMethodRef "map") (EVar "tokenText")) (EVar "ts")))
(DTypeSig false "typeWords" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "typeWords" ((PVar "s")) (EMatch (EApp (EVar "rawTokens") (EVar "s")) (arm (PCon "Ok" (PVar "ts")) () (EApp (EVar "texts") (EVar "ts"))) (arm (PCon "Err" PWild) () (EListLit (EVar "s")))))
(DTypeSig false "suffix" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "suffix" ((PVar "wanted") (PVar "actual")) (EApp (EApp (EVar "starts") (EApp (EVar "reverseL") (EVar "wanted"))) (EApp (EVar "reverseL") (EVar "actual"))))
(DTypeSig false "starts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "starts" ((PList) PWild) (EVar "True"))
(DFunDef false "starts" (PWild (PList)) (EVar "False"))
(DFunDef false "starts" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "starts") (EVar "xs")) (EVar "ys"))))
(DTypeSig false "paramWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramWords" ((PVar "words")) (EMatch (EApp (EVar "reverseL") (EVar "words")) (arm (PCons (PVar "last") (PVar "earlier")) () (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "earlier"))) (EApp (EVar "isLocal") (EVar "last"))) (EApp (EVar "reverseL") (EVar "earlier")) (EVar "words"))) (arm PWild () (EVar "words"))))
(DTypeSig false "paramShape" (TyFun (TyCon "LlvmParam") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "paramShape" ((PCon "LlvmParam" (PVar "ty") (PVar "suffix"))) (EApp (EVar "paramWords") (EApp (EVar "typeWords") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString ""))))))
(DTypeSig false "params" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Token")))))))))
(DFunDef false "params" ((PList) PWild PWild PWild) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "unterminated function parameter list"))) (EVar "moduleOrigin"))))
(DFunDef false "params" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth") (PVar "current") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EIf (EApp (EMethodRef "isEmpty") (EVar "current")) (EVar "acc") (EBinOp "::" (EApp (EVar "paramWords") (EApp (EVar "reverseL") (EVar "current"))) (EVar "acc")))) (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ","))) (EBinOp "==" (EVar "depth") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (EVar "depth")) (EListLit)) (EBinOp "::" (EApp (EVar "paramWords") (EApp (EVar "reverseL") (EVar "current"))) (EVar "acc"))) (EBlock (DoLet false false (PVar "delta") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "("))) (EBinOp "==" (EVar "text") (ELit (LString "[")))) (EBinOp "==" (EVar "text") (ELit (LString "{")))) (EBinOp "==" (EVar "text") (ELit (LString "<")))) (ELit (LInt 1)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "==" (EVar "text") (ELit (LString "]")))) (EBinOp "==" (EVar "text") (ELit (LString "}")))) (EBinOp "==" (EVar "text") (ELit (LString ">")))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (EBinOp "+" (EVar "depth") (EVar "delta"))) (EBinOp "::" (EVar "text") (EVar "current"))) (EVar "acc")))))))
(DTypeSig false "functionHead" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "functionHead" ((PList) PWild) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "function header without a name"))) (EVar "moduleOrigin"))))
(DFunDef false "functionHead" ((PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "(")) PWild PWild) (PVar "rest"))) (PVar "before")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "params") (EVar "rest")) (ELit (LInt 0))) (EListLit)) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ps") (PVar "after")) () (EApp (EVar "Ok") (ETuple (EVar "name") (EApp (EVar "reverseL") (EVar "before")) (EVar "ps") (EVar "after"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "functionHead" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "before")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "define"))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EApp (EVar "Err") (EApp (EApp (EVar "UncheckedText") (ELit (LString "nested function header"))) (EVar "moduleOrigin"))) (EApp (EApp (EVar "functionHead") (EVar "rest")) (EBinOp "::" (EVar "text") (EVar "before")))))
(DTypeSig false "shapeDefect" (TyFun (TyCon "String") (TyFun (TyCon "Prototype") (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolDefect")))))
(DFunDef false "shapeDefect" ((PVar "name") (PVar "proto") (PVar "at")) (EApp (EApp (EApp (EApp (EApp (EVar "PrototypeConflict") (EApp (EVar "errorName") (EVar "name"))) (EApp (EVar "DataProto") (ELit (LString "incompatible materialized declaration")))) (EVar "proto")) (EVar "at")) (EVar "at")))
(DTypeSig false "admitFunction" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "SymbolLinkage") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))))
(DFunDef false "admitFunction" ((PVar "name") (PVar "ret") (PVar "ps") (PVar "linkage") (PVar "expected") (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")) (EVar "moduleOrigin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")))) (arm (PCon "Some" (PCon "Expected" PWild (PVar "proto") (PVar "registered") (PVar "at"))) () (EMatch (EVar "proto") (arm (PCon "FuncProto" (PVar "convention") (PVar "r") (PVar "parameters") PWild) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "conventionOf") (EVar "ret")) (EApp (EVar "Some") (EVar "convention"))) (EApp (EVar "not") (EApp (EApp (EVar "suffix") (EApp (EVar "typeWords") (EVar "r"))) (EVar "ret")))) (EBinOp "/=" (EVar "ps") (EApp (EApp (EMethodRef "map") (EVar "paramShape")) (EVar "parameters")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at"))) (EIf (EBinOp "/=" (EVar "linkage") (EVar "registered")) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "at"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at")))))))))
(DTypeSig false "prefixTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyCon "Bool"))))
(DFunDef false "prefixTokens" ((PList) PWild) (EVar "True"))
(DFunDef false "prefixTokens" (PWild (PList)) (EVar "False"))
(DFunDef false "prefixTokens" ((PCons (PVar "word") (PVar "rest")) (PCons (PCon "Token" (PVar "found") PWild PWild) (PVar "after"))) (EBinOp "&&" (EBinOp "==" (EVar "word") (EVar "found")) (EApp (EApp (EVar "prefixTokens") (EVar "rest")) (EVar "after"))))
(DTypeSig false "dataHead" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Token")))))))
(DFunDef false "dataHead" ((PList) PWild) (EVar "None"))
(DFunDef false "dataHead" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "external")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "external"))) (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "True")) (EIf (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "global"))) (EBinOp "==" (EVar "text") (ELit (LString "constant")))) (EApp (EVar "Some") (ETuple (EVar "external") (EVar "rest"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "define"))) (EBinOp "==" (EVar "text") (ELit (LString "declare")))) (EApp (EVar "isGlobal") (EVar "text"))) (EVar "None") (EIf (EVar "otherwise") (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "external")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "inventory" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyApp (TyCon "Result") (TyCon "SymbolDefect")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "inventory" ((PList) PWild (PVar "seen")) (EApp (EVar "Ok") (EVar "seen")))
(DFunDef false "inventory" ((PCons (PCon "Token" (PVar "keyword") PWild PWild) (PVar "rest")) (PVar "expected") (PVar "seen")) (EIf (EBinOp "||" (EBinOp "==" (EVar "keyword") (ELit (LString "define"))) (EBinOp "==" (EVar "keyword") (ELit (LString "declare")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "functionHead") (EVar "rest")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "ret") (PVar "ps") (PVar "after")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "admitFunction") (EVar "name")) (EVar "ret")) (EVar "ps")) (EIf (EBinOp "==" (EVar "keyword") (ELit (LString "define"))) (EVar "SymbolDefined") (EVar "SymbolDeclared"))) (EVar "expected")) (EVar "seen"))) (ELam ((PVar "next")) (EApp (EApp (EApp (EVar "inventory") (EVar "after")) (EVar "expected")) (EVar "next")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inventory" ((PCons (PCon "Token" (PVar "name") PWild PWild) (PCons (PCon "Token" (PLit (LString "=")) PWild PWild) (PVar "rest"))) (PVar "expected") (PVar "seen")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "DuplicateDefinition") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")) (EVar "moduleOrigin"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (EApp (EApp (EVar "dataHead") (EVar "rest")) (EVar "False"))) (arm (PTuple (PCon "Some" (PCon "Expected" PWild (PAs "proto" (PCon "DataProto" (PVar "ty"))) (PVar "linkage") (PVar "at"))) (PCon "Some" (PTuple (PVar "external") (PVar "after")))) () (EIf (EApp (EVar "not") (EApp (EApp (EVar "prefixTokens") (EApp (EVar "typeWords") (EVar "ty"))) (EVar "after"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at"))) (EIf (EBinOp "/=" (EVar "external") (EBinOp "==" (EVar "linkage") (EVar "SymbolDeclared"))) (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "at"))) (EApp (EApp (EApp (EVar "inventory") (EVar "rest")) (EVar "expected")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen")))))) (arm (PTuple (PCon "Some" (PCon "Expected" PWild (PVar "proto") PWild (PVar "at"))) PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "shapeDefect") (EVar "name")) (EVar "proto")) (EVar "at")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "name"))) (EVar "moduleOrigin")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "inventory" ((PCons PWild (PVar "rest")) (PVar "expected") (PVar "seen")) (EApp (EApp (EApp (EVar "inventory") (EVar "rest")) (EVar "expected")) (EVar "seen")))
(DTypeSig false "gapNames" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "gapNames" ((PCon "ClosedOutput") PWild) (EVar "omEmpty"))
(DFunDef false "gapNames" ((PCon "RecordedGaps" (PVar "syms")) (PVar "reg")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "s")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "isExcused") (EVar "s")) (EVar "reg")))) (EVar "syms")))) (EVar "omEmpty")))
(DTypeSig false "missingDeclarations" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "SymbolDefect"))))))
(DFunDef false "missingDeclarations" ((PVar "expected") (PVar "seen") (PVar "gaps")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "gaps"))) (EListLit) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" (PVar "sym") PWild PWild (PVar "at"))) () (EListLit (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "at")))) (arm (PCon "None") () (EListLit)))))) (EApp (EVar "omKeys") (EVar "expected"))))
(DTypeSig false "wholeDeclarations" (TyFun (TyCon "ModuleScope") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "SymbolDefect"))))))
(DFunDef false "wholeDeclarations" ((PCon "ModuleHalf") PWild PWild) (EListLit))
(DFunDef false "wholeDeclarations" ((PCon "WholeModule") (PVar "entries") (PVar "gaps")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "SymbolDeclaration" (PAs "sym" (PCon "Generated" PWild)) PWild (PCon "SymbolDeclared") (PVar "at")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "canonicalName") (EBinOp "++" (ELit (LString "@")) (EApp (EVar "symbolName") (EVar "sym"))))) (EVar "gaps")) (EListLit) (EListLit (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "symbolName") (EVar "sym"))) (EVar "at"))))) (arm PWild () (EListLit))))) (EVar "entries")))
(DData Private "UseDefects" () ((variant "UseDefects" (ConNamed (field "uncovered" (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (field "undefined" (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (field "named" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "useOrigin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyCon "SymbolOrigin") (TyCon "SymbolOrigin"))))))
(DFunDef false "useOrigin" ((PLit (LString "define")) (PVar "rest") (PVar "expected") (PVar "current")) (EMatch (EApp (EApp (EVar "functionHead") (EVar "rest")) (EListLit)) (arm (PCon "Ok" (PTuple (PVar "name") PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "None") () (EVar "moduleOrigin")))) (arm (PCon "Err" PWild) () (EVar "current"))))
(DFunDef false "useOrigin" ((PVar "name") (PCons (PCon "Token" (PLit (LString "=")) PWild PWild) PWild) (PVar "expected") (PVar "current")) (EIf (EApp (EVar "isGlobal") (EVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild PWild PWild (PVar "at"))) () (EVar "at")) (arm (PCon "None") () (EVar "moduleOrigin"))) (EIf (EVar "otherwise") (EVar "current") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "useOrigin" (PWild PWild PWild (PVar "current")) (EVar "current"))
(DTypeSig false "useDefects" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "SymbolOrigin") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyCon "UseDefects"))))))))))
(DFunDef false "useDefects" ((PList) PWild PWild PWild (PVar "fastNamed") PWild (PVar "uncovered") (PVar "undefined")) (EApp (EApp (EApp (EVar "UseDefects") (EApp (EVar "reverseL") (EVar "uncovered"))) (EApp (EVar "reverseL") (EVar "undefined"))) (EVar "fastNamed")))
(DFunDef false "useDefects" ((PCons (PCon "Token" (PVar "text") (PVar "checked") (PVar "receiptOrigin")) (PVar "rest")) (PVar "expected") (PVar "seen") (PVar "gaps") (PVar "fastNamed") (PVar "current") (PVar "uncovered") (PVar "undefined")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "useOrigin") (EVar "text")) (EVar "rest")) (EVar "expected")) (EVar "current"))) (DoLet false false (PVar "origin") (EIf (EVar "checked") (EVar "receiptOrigin") (EVar "next"))) (DoLet false false (PVar "direct") (EBinOp "&&" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "call"))) (EBinOp "==" (EVar "text") (ELit (LString "invoke")))) (EBinOp "==" (EVar "text") (ELit (LString "callbr")))) (EApp (EVar "isSome") (EApp (EVar "namedCallee") (EVar "rest"))))) (DoLet false false (PVar "modifier") (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "text") (ELit (LString "tail"))) (EBinOp "==" (EVar "text") (ELit (LString "musttail")))) (EBinOp "==" (EVar "text") (ELit (LString "notail"))))) (DoLet false false (PVar "fast") (EBinOp "&&" (EApp (EVar "not") (EVar "checked")) (EApp (EApp (EVar "isFastFunction") (EVar "text")) (EVar "expected")))) (DoLet false false (PVar "escaped") (EBinOp "&&" (EVar "fast") (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "fastNamed")))) (DoLet false false (PVar "fastNext") (EIf (EVar "fast") (EApp (EApp (EApp (EVar "omInsert") (EVar "text")) (ELit LUnit)) (EVar "fastNamed")) (EVar "fastNamed"))) (DoLet false false (PVar "uncoveredFast") (EIf (EVar "escaped") (EBinOp "::" (EApp (EApp (EVar "UncheckedText") (ELit (LString "a fastcc function used other than as a direct callee"))) (EVar "origin")) (EVar "uncovered")) (EVar "uncovered"))) (DoLet false false (PVar "uncoveredNext") (EIf (EBinOp "&&" (EBinOp "||" (EVar "direct") (EVar "modifier")) (EApp (EVar "not") (EVar "checked"))) (EBinOp "::" (EApp (EApp (EVar "UncheckedText") (ELit (LString "uncovered named call or call modifier"))) (EVar "origin")) (EVar "uncoveredFast")) (EVar "uncoveredFast"))) (DoLet false false (PVar "undefinedNext") (EIf (EBinOp "&&" (EApp (EVar "isGlobal") (EVar "text")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "text")) (EVar "gaps"))))) (EBinOp "::" (EApp (EApp (EVar "UndefinedReference") (EApp (EVar "errorName") (EVar "text"))) (EVar "origin")) (EVar "undefined")) (EVar "undefined"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "rest")) (EVar "expected")) (EVar "seen")) (EVar "gaps")) (EVar "fastNext")) (EVar "next")) (EVar "uncoveredNext")) (EVar "undefinedNext")))))
(DTypeSig false "isFastFunction" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Expected")) (TyCon "Bool"))))
(DFunDef false "isFastFunction" ((PVar "name") (PVar "expected")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "expected")) (arm (PCon "Some" (PCon "Expected" PWild (PCon "FuncProto" (PCon "FastCC") PWild PWild PWild) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "finishCheckedText" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "finishCheckedText" ((PVar "policy") (PVar "reg") (PCon "CallCoverage" PWild (PVar "entries") PWild) (PVar "text")) (EMatch (EApp (EApp (EVar "expectedMap") (EApp (EVar "declarations") (EVar "reg"))) (EVar "omEmpty")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PVar "expected")) () (EBlock (DoLet false false (PVar "audit") (ERecordCreate "Audit" ((fa "moduleText" (EVar "text")) (fa "moduleBytes" (EApp (EVar "byteBlockFromString") (EVar "text"))) (fa "entries" (EVar "entries")) (fa "registry" (EVar "reg")) (fa "expected" (EVar "expected")) (fa "declared" (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EVar "expected"))) (fa "gaps" (EApp (EApp (EVar "gapNames") (EVar "policy")) (EVar "reg")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "auditChunks") (EVar "audit")) (ELit (LInt 0))) (EVar "omEmpty")) (EVar "omEmpty")) (EListLit)) (arm (PCon "Some" (PVar "stripped")) () (EApp (EVar "Ok") (EVar "stripped"))) (arm (PCon "None") () (EApp (EVar "finishWholeText") (EVar "audit")))))))))
(DData Private "Audit" () ((variant "Audit" (ConNamed (field "moduleText" (TyCon "String")) (field "moduleBytes" (TyCon "ByteBlock")) (field "entries" (TyApp (TyCon "OrdMap") (TyCon "Receipt"))) (field "registry" (TyCon "SymbolRegistry")) (field "expected" (TyApp (TyCon "OrdMap") (TyCon "Expected"))) (field "declared" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "gaps" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "auditChunks" (TyFun (TyCon "Audit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "auditChunks" ((PVar "audit") (PVar "start") (PVar "seen") (PVar "named") (PVar "done")) (EIf (EBinOp ">=" (EVar "start") (EApp (EVar "byteBlockLength") (EFieldAccess (EVar "audit") "moduleBytes"))) (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EVar "missingDeclarations") (EFieldAccess (EVar "audit") "expected")) (EVar "seen")) (EFieldAccess (EVar "audit") "gaps"))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EVar "wholeDeclarations") (EApp (EVar "registryScope") (EFieldAccess (EVar "audit") "registry"))) (EApp (EVar "declarations") (EFieldAccess (EVar "audit") "registry"))) (EFieldAccess (EVar "audit") "gaps")))) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EVar "done")))) (EVar "None")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "chunkEnd") (EFieldAccess (EVar "audit") "moduleBytes")) (EBinOp "+" (EVar "start") (ELit (LInt 65536))))) (DoLet false false (PVar "chunk") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EFieldAccess (EVar "audit") "moduleText"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EVar "chunk")) (EApp (EVar "byteBlockFromString") (EVar "chunk"))) (EFieldAccess (EVar "audit") "entries")) (EVar "Verdict")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "audit") "registry") (EFieldAccess (EVar "audit") "expected")))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PTuple (PVar "raw") (PVar "stripped"))) () (EMatch (EApp (EApp (EApp (EVar "inventory") (EVar "raw")) (EFieldAccess (EVar "audit") "expected")) (EVar "seen")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "seen2")) () (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "raw")) (EFieldAccess (EVar "audit") "expected")) (EFieldAccess (EVar "audit") "declared")) (EFieldAccess (EVar "audit") "gaps")) (EVar "named")) (EVar "moduleOrigin")) (EListLit)) (EListLit))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "balanced") (EVar "raw")) (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "uses") "uncovered"))) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "uses") "undefined"))) (EApp (EApp (EApp (EApp (EApp (EVar "auditChunks") (EVar "audit")) (EVar "end")) (EVar "seen2")) (EFieldAccess (EVar "uses") "named")) (EBinOp "::" (EVar "stripped") (EVar "done"))) (EVar "None"))))))))))))
(DTypeSig false "chunkEnd" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "chunkEnd" ((PVar "bytes") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EApp (EVar "byteBlockLength") (EVar "bytes")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i")) (ELit (LInt 10))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 100)))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LInt 101)))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 102))) (EBinOp "==" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (ELit (LInt 99))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EVar "chunkEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "balanced" (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "balanced" ((PList) (PVar "depth")) (EBinOp "==" (EVar "depth") (ELit (LInt 0))))
(DFunDef false "balanced" ((PCons (PCon "Token" (PVar "text") PWild PWild) (PVar "rest")) (PVar "depth")) (EIf (EBinOp "==" (EVar "text") (ELit (LString "("))) (EApp (EApp (EVar "balanced") (EVar "rest")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "text") (ELit (LString ")"))) (EBinOp "&&" (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EVar "balanced") (EVar "rest")) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balanced") (EVar "rest")) (EVar "depth")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "finishWholeText" (TyFun (TyCon "Audit") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))
(DFunDef false "finishWholeText" ((PVar "audit")) (EBlock (DoLet false false (PVar "expected") (EFieldAccess (EVar "audit") "expected")) (DoLet false false (PVar "gaps") (EFieldAccess (EVar "audit") "gaps")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scan") (EFieldAccess (EVar "audit") "moduleText")) (EFieldAccess (EVar "audit") "moduleBytes")) (EFieldAccess (EVar "audit") "entries")) (EVar "Module")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "audit") "registry") (EVar "expected")))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PTuple (PVar "raw") (PVar "stripped"))) () (EMatch (EApp (EApp (EApp (EVar "inventory") (EVar "raw")) (EVar "expected")) (EVar "omEmpty")) (arm (PCon "Err" (PVar "d")) () (EApp (EVar "Err") (EListLit (EVar "d")))) (arm (PCon "Ok" (PVar "seen")) () (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "useDefects") (EVar "raw")) (EVar "expected")) (EVar "seen")) (EVar "gaps")) (EVar "omEmpty")) (EVar "moduleOrigin")) (EListLit)) (EListLit))) (DoLet false false (PVar "defects") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "uses") "uncovered") (EApp (EApp (EApp (EVar "missingDeclarations") (EVar "expected")) (EVar "seen")) (EVar "gaps"))) (EFieldAccess (EVar "uses") "undefined")) (EApp (EApp (EApp (EVar "wholeDeclarations") (EApp (EVar "registryScope") (EFieldAccess (EVar "audit") "registry"))) (EApp (EVar "declarations") (EFieldAccess (EVar "audit") "registry"))) (EVar "gaps")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "defects")) (EApp (EVar "Ok") (EVar "stripped")) (EApp (EVar "Err") (EVar "defects"))))))))))))
(DTypeSig true "finishUncheckedText" (TyFun (TyCon "CoveragePolicy") (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "finishUncheckedText" ((PVar "policy") (PVar "reg") (PVar "coverage") (PVar "text")) (EMatch (EApp (EApp (EVar "stripReceipts") (EVar "coverage")) (EVar "text")) (arm (PCon "Some" (PVar "stripped")) () (EApp (EVar "Ok") (EVar "stripped"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EVar "policy")) (EVar "reg")) (EVar "coverage")) (EVar "text")))))
(DTypeSig false "stripReceipts" (TyFun (TyCon "CallCoverage") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripReceipts" ((PCon "CallCoverage" PWild (PVar "entries") PWild) (PVar "text")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EApp (EVar "byteBlockFromString") (EVar "text"))) (EVar "entries")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DTypeSig false "stripGo" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "stripGo" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "i") (PVar "copied") (PVar "chunks")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "i"))) (DoExpr (EIf (EBinOp ">" (EVar "c") (ELit (LInt 59))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "copied")) (EVar "chunks")) (EIf (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EVar "reverseL") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks"))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 30))) (EMatch (EApp (EApp (EApp (EApp (EVar "receiptAt") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "i")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "receipt") (PVar "end"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "+" (EVar "end") (ELit (LInt 1)))) (EBinOp "::" (EFieldAccess (EVar "receipt") "output") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "copied")) (EVar "i")) (EVar "text")) (EVar "chunks")))))) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 31))) (EVar "None") (EIf (EBinOp "==" (EVar "c") (ELit (LInt 59))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EApp (EApp (EVar "lineEnd") (EVar "bytes")) (EVar "i"))) (EVar "copied")) (EVar "chunks")) (EIf (EBinOp "==" (EVar "c") (ELit (LInt 34))) (EMatch (EApp (EApp (EVar "quotedEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "end")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EVar "end")) (EVar "copied")) (EVar "chunks")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stripGo") (EVar "text")) (EVar "bytes")) (EVar "entries")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "copied")) (EVar "chunks")))))))))))
(DTypeSig false "receiptAt" (TyFun (TyCon "String") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Receipt") (TyCon "Int"))))))))
(DFunDef false "receiptAt" ((PVar "text") (PVar "bytes") (PVar "entries") (PVar "i")) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 76))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "-" (EVar "i") (ELit (LInt 1))))))) (EVar "None") (EBlock (DoLet false false (PVar "endKey") (EApp (EApp (EVar "keyEnd") (EVar "bytes")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "endKey")) (EVar "text"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "key") (ELit (LString ""))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "endKey")) (ELit (LInt 58)))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "entries"))) (ELam ((PVar "receipt")) (ELet false (PVar "start") (EBinOp "+" (EVar "endKey") (ELit (LInt 1))) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EVar "stringByteLength") (EFieldAccess (EVar "receipt") "text"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp ">=" (EVar "end") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (EBinOp "/=" (EApp (EApp (EVar "byte") (EVar "bytes")) (EVar "end")) (ELit (LInt 31)))) (EApp (EVar "not") (EApp (EVar "boundary") (EApp (EApp (EVar "byte") (EVar "bytes")) (EBinOp "+" (EVar "end") (ELit (LInt 1))))))) (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "end")) (EVar "text")) (EFieldAccess (EVar "receipt") "text"))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "receipt") (EVar "end")))))))))))))
(DTypeSig true "fastDefines" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallCoverage") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fastDefines" ((PVar "reg") (PVar "internal") (PCon "CallCoverage" PWild (PVar "entries") PWild)) (EBlock (DoLet false false (PVar "receipts") (EApp (EVar "values") (EVar "entries"))) (DoLet false false (PVar "pointerTails") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "caller"))) (EApp (EApp (EMethodRef "filter") (EVar "isPointerTail")) (EVar "receipts")))) (EVar "omEmpty"))) (DoLet false false (PVar "signatures") (EApp (EApp (EApp (EApp (EVar "fastSignatures") (EVar "reg")) (EApp (EApp (EVar "omFromNames") (EVar "internal")) (EVar "omEmpty"))) (EVar "pointerTails")) (EApp (EVar "declarations") (EVar "reg")))) (DoExpr (EApp (EApp (EApp (EVar "chooseFast") (EApp (EApp (EVar "tailGraph") (EVar "receipts")) (EVar "omEmpty"))) (EVar "signatures")) (EApp (EVar "omKeys") (EVar "signatures"))))))
(DTypeSig false "isPointerTail" (TyFun (TyCon "Receipt") (TyCon "Bool")))
(DFunDef false "isPointerTail" ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "modifier") (EVar "MustTailCall")) (EApp (EVar "isNone") (EFieldAccess (EVar "r") "sym"))))
(DTypeSig false "fastSignatures" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "SymbolDeclaration")) (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "fastSignatures" ((PVar "reg") (PVar "internal") (PVar "pointerTails") (PVar "declared")) (ELetGroup ((lgb "candidate" (clause ((PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" (PCon "TailCC") (PVar "ret") (PVar "ps") PWild) (PCon "SymbolDefined") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "internal")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "pointerTails")))) (EApp (EVar "not") (EApp (EApp (EVar "isReferenced") (EVar "name")) (EVar "reg")))) (EListLit (ETuple (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))) (EVar "ps"))))) (ELit (LString ")"))))) (EListLit))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "candidate")) (EVar "declared"))) (EVar "omEmpty"))))
(DTypeSig false "tailGraph" (TyFun (TyApp (TyCon "List") (TyCon "Receipt")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tailGraph" ((PList) (PVar "graph")) (EVar "graph"))
(DFunDef false "tailGraph" ((PCons (PVar "r") (PVar "rest")) (PVar "graph")) (EMatch (ETuple (EFieldAccess (EVar "r") "modifier") (EFieldAccess (EVar "r") "sym")) (arm (PTuple (PCon "MustTailCall") (PCon "Some" (PVar "sym"))) () (EBlock (DoLet false false (PVar "callee") (EApp (EVar "symbolName") (EVar "sym"))) (DoExpr (EApp (EApp (EVar "tailGraph") (EVar "rest")) (EApp (EApp (EApp (EVar "linkTo") (EVar "callee")) (EFieldAccess (EVar "r") "caller")) (EApp (EApp (EApp (EVar "linkTo") (EFieldAccess (EVar "r") "caller")) (EVar "callee")) (EVar "graph"))))))) (arm PWild () (EApp (EApp (EVar "tailGraph") (EVar "rest")) (EVar "graph")))))
(DTypeSig false "linkTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkTo" ((PVar "from") (PVar "to") (PVar "graph")) (EApp (EApp (EApp (EVar "omInsert") (EVar "from")) (EBinOp "::" (EVar "to") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "graph"))))) (EVar "graph")))
(DTypeSig false "chooseFast" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "chooseFast" ((PVar "graph") (PVar "signatures") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EBlock (DoLet false false (PTuple (PVar "seen2") (PVar "members")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EListLit (EVar "name"))) (EVar "seen")) (EListLit))) (DoLet false false (PVar "signature") (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "signatures"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "m")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "signatures")) (EVar "signature")))) (EVar "members")) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EBinOp "++" (EVar "members") (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen2")) (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty")) (EListLit))))
(DTypeSig false "tailComponent" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "tailComponent" (PWild (PList) (PVar "seen") (PVar "acc")) (ETuple (EVar "seen") (EVar "acc")))
(DFunDef false "tailComponent" ((PVar "graph") (PCons (PVar "name") (PVar "stack")) (PVar "seen") (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EVar "stack")) (EVar "seen")) (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "tailComponent") (EVar "graph")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "graph"))) (EVar "stack"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EBinOp "::" (EVar "name") (EVar "acc")))))
(DTypeSig true "retuneCoverage" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CallCoverage") (TyCon "CallCoverage"))))
(DFunDef false "retuneCoverage" ((PVar "fast") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EApp (EApp (EVar "omMapValues") (EApp (EVar "retuneReceipt") (EVar "fast"))) (EVar "entries"))) (EVar "caller")))
(DTypeSig false "retuneReceipt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Receipt") (TyCon "Receipt"))))
(DFunDef false "retuneReceipt" ((PVar "fast") (PVar "r")) (EMatch (ETuple (EFieldAccess (EVar "r") "sym") (EFieldAccess (EVar "r") "shape")) (arm (PTuple (PCon "Some" (PCon "Generated" (PVar "name"))) (PCon "CallShape" (PCon "TailCC") (PVar "ret") (PVar "operands"))) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "fast")))) (EBlock (DoLet false false (PVar "before") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EFieldAccess (EVar "r") "modifier")))) (ELit (LString "call tailcc ")))) (DoExpr (ERecordUpdate (EVar "r") ((fa "output" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "modifierText") (EFieldAccess (EVar "r") "modifier")))) (ELit (LString "call fastcc "))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EVar "stringByteLength") (EVar "before"))) (EApp (EVar "stringByteLength") (EFieldAccess (EVar "r") "text"))) (EFieldAccess (EVar "r") "text")))) (fa "shape" (EApp (EApp (EApp (EVar "CallShape") (EVar "FastCC")) (EVar "ret")) (EVar "operands")))))))) (arm PWild () (EVar "r"))))
(DTypeSig true "unwrappedDefines" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "CallCoverage") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unwrappedDefines" ((PVar "reg") (PCon "CallCoverage" PWild (PVar "entries") PWild)) (ELetGroup ((lgb "unwrapped" (clause ((PVar "wide") (PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" (PCon "TailCC") PWild (PVar "ps") PWild) (PCon "SymbolDefined") PWild)) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "wide")) (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 8))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "LlvmParam" (PVar "t") PWild)) (EVar "t"))) (EVar "ps"))) (ELit (LInt 0)))) (EListLit (EVar "name")) (EListLit))) (clause (PWild PWild) (EListLit)))) (EBlock (DoLet false false (PVar "wide") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "caller"))) (EApp (EApp (EMethodRef "filter") (EVar "isWideTail")) (EApp (EVar "values") (EVar "entries"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unwrapped") (EVar "wide"))) (EApp (EVar "declarations") (EVar "reg")))))))
(DTypeSig false "isWideTail" (TyFun (TyCon "Receipt") (TyCon "Bool")))
(DFunDef false "isWideTail" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "shape") (arm (PCon "CallShape" (PCon "TailCC") PWild (PVar "operands")) () (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")) (EBinOp "||" (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 6))) (EVar "operands")) (ELit (LInt 1))) (EBinOp ">" (EApp (EApp (EVar "stackWords") (ELit (LInt 8))) (EVar "operands")) (ELit (LInt 0)))))) (arm PWild () (EVar "False"))))
(DTypeSig false "stackWords" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "stackWords" ((PVar "words") (PVar "operands")) (EBlock (DoLet false false (PVar "doubles") (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "double"))))) (EVar "operands"))) (DoExpr (EBinOp "+" (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "doubles") (ELit (LInt 8)))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EBinOp "-" (EApp (EMethodRef "length") (EVar "operands")) (EVar "doubles")) (EVar "words")))))))
(DTypeSig true "anchorCalls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallCoverage") (TyTuple (TyCon "CallCoverage") (TyCon "Bool"))))))))
(DFunDef false "anchorCalls" ((PVar "callsBack") (PVar "reg") (PVar "internal") (PVar "lines") (PCon "CallCoverage" (PVar "next") (PVar "entries") (PVar "caller"))) (EBlock (DoLet false false (PVar "defined") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "definedName")) (EApp (EVar "declarations") (EVar "reg")))) (EVar "omEmpty"))) (DoLet false false (PVar "calls") (EApp (EApp (EApp (EVar "graphCalls") (EVar "callsBack")) (EVar "defined")) (EVar "entries"))) (DoLet false false (PVar "graph") (EApp (EApp (EApp (EApp (EVar "callGraph") (EVar "reg")) (EVar "internal")) (EVar "defined")) (EVar "calls"))) (DoLet false false (PVar "candidates") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "call")) (EIf (EApp (EApp (EVar "onCycle") (EVar "graph")) (EVar "call")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "call") "key") (EFieldAccess (EVar "call") "receipt"))) (EVar "None")))) (EVar "calls"))) (DoLet false false (PVar "strict") (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "r"))) (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")))) (EVar "candidates")) (EApp (EApp (EVar "returnedReceipts") (EVar "lines")) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "chosen") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") (PVar "r"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "r") "modifier") (EVar "NoTailCall")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "strict")))))) (EVar "candidates"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "CallCoverage") (EVar "next")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "r"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "anchored") (EVar "r"))) (EVar "acc")))) (EVar "entries")) (EVar "chosen"))) (EVar "caller")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "chosen")))))))
(DTypeSig false "anchored" (TyFun (TyCon "Receipt") (TyCon "Receipt")))
(DFunDef false "anchored" ((PVar "r")) (ERecordUpdate (EVar "r") ((fa "output" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "output"))) (ELit (LString "\n  "))) (EApp (EVar "$core.display") (EVar "anchorText"))) (ELit (LString "")))))))
(DTypeSig false "anchorText" (TyCon "String"))
(DFunDef false "anchorText" () (ELit (LString "call void @llvm.sideeffect()")))
(DData Private "CallGraph" () ((variant "CallGraph" (ConNamed (field "cycles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "transferring" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "tailCalled" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "anywhere" (TyCon "String"))
(DFunDef false "anywhere" () (ELit (LString "*")))
(DData Private "GraphCall" () ((variant "GraphCall" (ConNamed (field "key" (TyCon "String")) (field "receipt" (TyCon "Receipt")) (field "to" (TyCon "String"))))) ())
(DTypeSig false "graphCalls" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Receipt")) (TyApp (TyCon "List") (TyCon "GraphCall"))))))
(DFunDef false "graphCalls" ((PVar "callsBack") (PVar "defined") (PVar "entries")) (ELetGroup ((lgb "add" (clause ((PVar "acc") (PVar "key") (PVar "r")) (EMatch (EFieldAccess (EVar "r") "sym") (arm (PCon "Some" (PCon "Foreign" (PVar "name"))) ((GBool (EApp (EVar "not") (EApp (EVar "callsBack") (EVar "name"))))) (EVar "acc")) (arm (PCon "Some" (PCon "Generated" (PVar "name"))) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "defined")))) (EBinOp "::" (ERecordCreate "GraphCall" ((fa "key" (EVar "key")) (fa "receipt" (EVar "r")) (fa "to" (EVar "name")))) (EVar "acc"))) (arm PWild () (EBinOp "::" (ERecordCreate "GraphCall" ((fa "key" (EVar "key")) (fa "receipt" (EVar "r")) (fa "to" (EVar "anywhere")))) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "foldWithKey") (EMethodRef "add")) (EListLit)) (EVar "entries"))))
(DTypeSig false "callGraph" (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "GraphCall")) (TyCon "CallGraph"))))))
(DFunDef false "callGraph" ((PVar "reg") (PVar "internal") (PVar "defined") (PVar "calls")) (EBlock (DoLet false false (PVar "private") (EApp (EApp (EVar "omFromNames") (EVar "internal")) (EVar "omEmpty"))) (DoLet false false (PVar "half") (EBinOp "==" (EApp (EVar "registryScope") (EVar "reg")) (EVar "ModuleHalf"))) (DoLet false false (PVar "open") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "isReferenced") (EVar "name")) (EVar "reg")) (EBinOp "&&" (EVar "half") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "private"))))))) (EApp (EVar "omKeys") (EVar "defined")))) (DoLet false false (PVar "edges") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "call")) (EApp (EApp (EApp (EVar "linkTo") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller")) (EFieldAccess (EVar "call") "to")) (EVar "acc")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "anywhere")) (EVar "open")) (EVar "omEmpty"))) (EVar "calls"))) (DoLet false false (PVar "cycles") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "names"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "intToString") (EVar "i"))) (EVar "seen")))) (EVar "acc")) (EVar "names")))) (EVar "omEmpty")) (EApp (EVar "indexed") (EApp (EApp (EVar "tarjanSCCs") (EBinOp "::" (EVar "anywhere") (EApp (EVar "omKeys") (EVar "defined")))) (EVar "edges"))))) (DoLet false false (PVar "transfers") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "call") "receipt") "modifier") (EVar "MustTailCall")) (EBinOp "/=" (EFieldAccess (EVar "call") "to") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller"))))) (EVar "calls"))) (DoLet false false (PVar "outside") (EIf (EVar "half") (EListLit (EVar "anywhere")) (EListLit))) (DoLet false false (PVar "tails") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "call")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EFieldAccess (EVar "call") "receipt") "modifier") (EVar "NoTailCall")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller")) (EVar "cycles")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "call") "to")) (EVar "cycles")))))) (EVar "calls"))) (DoExpr (ERecordCreate "CallGraph" ((fa "cycles" (EVar "cycles")) (fa "transferring" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "cycles")))) (EBinOp "++" (EVar "outside") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (EFieldAccess (EFieldAccess (EVar "call") "receipt") "caller"))) (EVar "transfers"))))) (EVar "omEmpty"))) (fa "tailCalled" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "open") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (EFieldAccess (EVar "call") "to"))) (EVar "tails")))) (EVar "omEmpty"))))))))
(DTypeSig false "definedName" (TyFun (TyCon "SymbolDeclaration") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "definedName" ((PCon "SymbolDeclaration" (PCon "Generated" (PVar "name")) (PCon "FuncProto" PWild PWild PWild PWild) (PCon "SymbolDefined") PWild)) (EListLit (EVar "name")))
(DFunDef false "definedName" (PWild) (EListLit))
(DTypeSig false "onCycle" (TyFun (TyCon "CallGraph") (TyFun (TyCon "GraphCall") (TyCon "Bool"))))
(DFunDef false "onCycle" ((PVar "graph") (PVar "call")) (EBlock (DoLet false false (PVar "r") (EFieldAccess (EVar "call") "receipt")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "r") "modifier") (EVar "MustTailCall")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "caller")) (EFieldAccess (EVar "graph") "tailCalled"))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "caller")) (EFieldAccess (EVar "graph") "cycles")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "call") "to")) (EFieldAccess (EVar "graph") "cycles"))) (arm (PTuple (PCon "Some" (PVar "from")) (PCon "Some" (PVar "to"))) () (EBinOp "&&" (EBinOp "==" (EVar "from") (EVar "to")) (EApp (EApp (EVar "omHasKey") (EVar "from")) (EFieldAccess (EVar "graph") "transferring")))) (arm PWild () (EVar "False")))))))
(DTypeSig false "returnedReceipts" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "returnedReceipts" ((PCons (PVar "line") (PVar "rest")) (PVar "acc")) (EMatch (EVar "rest") (arm (PCons (PVar "after") PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "  ret "))) (EVar "after")))) (EMatch (EApp (EVar "receiptKey") (EVar "line")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EVar "acc"))))) (arm PWild () (EApp (EApp (EVar "returnedReceipts") (EVar "rest")) (EVar "acc")))))
(DFunDef false "returnedReceipts" ((PList) (PVar "acc")) (EVar "acc"))
(DTypeSig false "receiptKey" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "receiptKey" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\u{1e}L"))) (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "marked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString ":"))) (EVar "marked"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") PWild) () (EApp (EVar "Some") (EVar "key")))))))))))
