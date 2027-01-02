# META
source_lines=1437
stages=DESUGAR,MARK
# SOURCE
-- An exact text codec for Core IR function bodies, for the bodies a per-module
-- interface file stores and a later compiler run reads back.  Every field of
-- every constructor reachable from `CBind` and `CImplEntry` is in the stream,
-- so a decoded value is the encoded one.  `core_ir_sexp` is the readable dump
-- format and drops locations and ids; it is not a substitute.
--
-- The text is a flat prefix-order token stream, tokens separated by one space:
--
--   mdkcore1 <count> <len>:<bytes>...  the version and the string table
--   <binds> <entries> 0                the bodies and the end marker
--
-- An integer is in decimal.  A string is its index in the table; a table entry
-- is its UTF-8 byte length, `:` and the bytes verbatim.  A constructor of a
-- type with several is its position in the declaration, counted from 0; a type
-- with one constructor is just its fields.  A list is its length and then its
-- elements, an `Option` is `0` or `1 <value>`, a `Bool` is `0` or `1`, and a
-- `Float` is the two 32-bit halves of its IEEE 754 bits.  A `Route` is a graph
-- (`frontend/route.mdk`): an `RKey` with parts that the stream has already spelled is
-- the constructor number after the last and that node's number.
--
-- Every writer match is exhaustive with no wildcard arm and binds every field
-- by position, so a new field stops this module compiling and a new constructor
-- draws a non-exhaustive-match warning here.  A reader records the first refusal and moves to the end of the input, so every
-- later read is refused too; `decodeBodies` answers `Err` and discards the
-- placeholder values.

import frontend.route.{
  instanceRoute, RoutesWritten, routesWritten, writtenNumber, noteWritten,
  RoutesRead, routesRead, readBack, noteRead
}
import byte_builder as BB
import bytes.{encodeUtf8, decodeUtf8Lossy}
import hash_map.{HashMap, new, get, insertInPlace}
import u8 as U8
import list.{reverse}
import frontend.ast.{
  Lit(..),
  Loc(..),
  TyConOrigin(..),
  Ty(..),
  Constraint(..),
  EffAtomTy(..),
  EffParamTy(..),
  Route(..),
  BinderId(..),
  Addr(..),
  Pat(..),
  RecPatField(..),
}
import ir.core_ir.{
  CExpr(..),
  MethodEvidence(..),
  CallMode(..),
  CallSite(..),
  CField(..),
  CArm(..),
  CGuard(..),
  CTree(..),
  FailSite(..),
  CTBranch(..),
  CHead(..),
  CStmt(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  CImplBody(..),
  ImplSym(..),
}

-- ── entry points ────────────────────────────────────────────────────────────

-- The text of [binds] and [entries]: everything in them, exactly.
export
encodeBodies : List CBind -> List CImplEntry -> String
encodeBodies binds entries = encodeStream "mdkcore1" (writeBodies binds entries)

writeBodies : List CBind -> List CImplEntry -> Writer -> Unit
writeBodies binds entries w =
  wList wBind w binds
  wList wEntry w entries

-- The inverse.  `Err` names what was malformed and roughly where (token index).
export
decodeBodies : String -> Result String (List CBind, List CImplEntry)
decodeBodies text = decodeStream "mdkcore1" readBodies text

readBodies : Reader -> (List CBind, List CImplEntry)
readBodies r =
  let binds = rList rBind r
  let entries = rList rEntry r
  (binds, entries)

-- ── streams ─────────────────────────────────────────────────────────────────
-- Other codecs share the token conventions through these: each has its own
-- version [tag], and writes and reads its body with the helpers below.

-- The text of what [body] writes, under the version [tag].
export
encodeStream : String -> (Writer -> Unit) -> String
encodeStream tag body =
  let w = Writer (BB.new ()) (new ()) (Ref []) (Ref 0) (routesWritten ())
  body w
  wInt w 0
  withTable tag w

-- What [body] reads of a text of version [tag], or the first refusal.
export
decodeStream : String -> (Reader -> a) -> String -> Result String a
decodeStream tag body text =
  let bytes = byteBlockFromString text
  let len = byteBlockLength bytes
  let r =
    Reader
      bytes
      text
      len
      (Ref 0)
      (Ref 0)
      (Ref "")
      (Ref (arrayMake 0 ""))
      (routesRead ())
  readHeader tag r
  let value = body r
  readEnd r
  match r
    Reader _ _ _ _ _ err _ _ => if !err == "" then Ok value else Err !err

-- ── the writer ──────────────────────────────────────────────────────────────

-- The body bytes, the string table's index, its strings (last first) and its
-- size, and the routes written so far.
export data Writer =
  Writer BB.Builder (HashMap String Int) (Ref (List String)) (Ref Int) RoutesWritten

emitByte : BB.Builder -> Int -> Unit
emitByte b c = BB.emitU8 (U8.truncate c) b

emitText : BB.Builder -> String -> Unit
emitText b s = BB.emitBytes (encodeUtf8 s) b

-- The digits of [n], which is zero or negative so that the least `Int` has a
-- magnitude to print.
emitDigits : BB.Builder -> Int -> Unit
emitDigits b n =
  if n <= -10 then emitDigits b (n / 10)
  emitByte b (48 - n % 10)

emitDecimal : BB.Builder -> Int -> Unit
emitDecimal b n =
  if n < 0 then
    emitByte b 45
    emitDigits b n
  else
    emitDigits b (0 - n)

emitToken : BB.Builder -> Int -> Unit
emitToken b n =
  emitByte b 32
  emitDecimal b n

withTable : String -> Writer -> String
withTable tag (Writer body _ strings count _) =
  let head = BB.new ()
  emitText head tag
  emitToken head !count
  emitEntries head (reverse !strings)
  stringConcat [
    decodeUtf8Lossy (BB.buildBytes head),
    decodeUtf8Lossy (BB.buildBytes body),
  ]

emitEntries : BB.Builder -> List String -> Unit
emitEntries _ [] = ()
emitEntries b (s :: rest) =
  emitToken b (stringByteLength s)
  emitByte b 58
  emitText b s
  emitEntries b rest

export
wInt : Writer -> Int -> Unit
wInt (Writer body _ _ _ _) n = emitToken body n

export
wStr : Writer -> String -> Unit
wStr w s = wInt w (intern w s)

intern : Writer -> String -> Int
intern (Writer _ index strings count _) s = match get s index
  Some i => i
  None =>
    let i = !count
    insertInPlace s i index
    strings := s :: !strings
    count := i + 1
    i

export
wBool : Writer -> Bool -> Unit
wBool w b = wInt w (if b then 1 else 0)

wFloat : Writer -> Float -> Unit
wFloat w f =
  let bs = floatToBytes64 f
  wInt w (word32At bs 0)
  wInt w (word32At bs 4)

word32At : Array Int -> Int -> Int
word32At bs i =
  arrayGetUnsafe i bs * 16777216
    + arrayGetUnsafe (i + 1) bs * 65536
    + arrayGetUnsafe (i + 2) bs * 256
    + arrayGetUnsafe (i + 3) bs

export
wList : (Writer -> a -> Unit) -> Writer -> List a -> Unit
wList f w xs =
  wInt w (length xs)
  wEach f w xs

wEach : (Writer -> a -> Unit) -> Writer -> List a -> Unit
wEach f w items = go items
  where
    go [] = ()
    go (x :: rest) =
      f w x
      go rest

export
wOpt : (Writer -> a -> Unit) -> Writer -> Option a -> Unit
wOpt _ w None = wInt w 0
wOpt f w (Some x) =
  wInt w 1
  f w x

-- ── writing the AST leaves ──────────────────────────────────────────────────

export
wLoc : Writer -> Loc -> Unit
wLoc w (Loc file line col endLine endCol) =
  wStr w file
  wInt w line
  wInt w col
  wInt w endLine
  wInt w endCol

export
wBinderId : Writer -> BinderId -> Unit
wBinderId w (BinderId mid n) =
  wStr w mid
  wInt w n

export
wAddr : Writer -> Addr -> Unit
wAddr w (ALocal frame slot) =
  wInt w 0
  wInt w frame
  wInt w slot
wAddr w AGlobal = wInt w 1

export
wLit : Writer -> Lit -> Unit
wLit w (LInt n) =
  wInt w 0
  wInt w n
wLit w (LFloat f) =
  wInt w 1
  wFloat w f
wLit w (LU64 hi lo) =
  wInt w 2
  wInt w hi
  wInt w lo
wLit w (LI64 hi lo) =
  wInt w 3
  wInt w hi
  wInt w lo
wLit w (LString s) =
  wInt w 4
  wStr w s
wLit w (LChar s) =
  wInt w 5
  wStr w s
wLit w (LByte n) =
  wInt w 6
  wInt w n
wLit w (LBool b) =
  wInt w 7
  wBool w b
wLit w LUnit = wInt w 8

wOrigin : Writer -> TyConOrigin -> Unit
wOrigin w OriginUnresolved = wInt w 0
wOrigin w OriginBuiltin = wInt w 1
wOrigin w (OriginModule mid) =
  wInt w 2
  wStr w mid

export
wRoute : Writer -> Route -> Unit
wRoute w RNone = wInt w 0
wRoute (w@(Writer _ _ _ _ routes)) (route@(RKey _ key reqs sups)) =
  match writtenNumber routes route
    Some number =>
      wInt w 6
      wInt w number
    None =>
      wInt w 1
      wStr w key
      wList wRoute w reqs
      wList wRoute w sups
      noteWritten routes route
wRoute w (RDict name) =
  wInt w 2
  wStr w name
wRoute w (RDictFwd name) =
  wInt w 3
  wStr w name
wRoute w (RScalar name) =
  wInt w 4
  wStr w name
wRoute w (RProj inner path) =
  wInt w 5
  wRoute w inner
  wList wInt w path

wPat : Writer -> Pat -> Unit
wPat w (PVar name loc bid) =
  wInt w 0
  wStr w name
  wLoc w loc
  wBinderId w bid
wPat w PWild = wInt w 1
wPat w (PLit lit) =
  wInt w 2
  wLit w lit
wPat w (PCon name origin ps) =
  wInt w 3
  wStr w name
  wOrigin w origin
  wList wPat w ps
wPat w (PCons h t) =
  wInt w 4
  wPat w h
  wPat w t
wPat w (PTuple ps) =
  wInt w 5
  wList wPat w ps
wPat w (PList ps) =
  wInt w 6
  wList wPat w ps
wPat w (PAs name loc bid inner) =
  wInt w 7
  wStr w name
  wLoc w loc
  wBinderId w bid
  wPat w inner
wPat w (POr ps) =
  wInt w 8
  wList wPat w ps
wPat w (PRng lo hi inclusive) =
  wInt w 9
  wLit w lo
  wLit w hi
  wBool w inclusive
wPat w (PRec name origin fields rest) =
  wInt w 10
  wStr w name
  wOrigin w origin
  wList wRecField w fields
  wBool w rest
wPat w (PLoc _ inner) = wPat w inner
wPat w (PAnn inner ty) =
  wInt w 11
  wPat w inner
  wTy w ty

wRecField : Writer -> RecPatField -> Unit
wRecField w (RecPatField name loc bid sub) =
  wStr w name
  wLoc w loc
  wBinderId w bid
  wOpt wPat w sub

wTy : Writer -> Ty -> Unit
wTy w (TyCon name loc origin) =
  wInt w 0
  wStr w name
  wOpt wLoc w loc
  wOrigin w origin
wTy w (TyVar name) =
  wInt w 1
  wStr w name
wTy w (TyApp f a) =
  wInt w 2
  wTy w f
  wTy w a
wTy w (TyFun a b) =
  wInt w 3
  wTy w a
  wTy w b
wTy w (TyTuple tys) =
  wInt w 4
  wList wTy w tys
wTy w (TyEffect atoms vars inner) =
  wInt w 5
  wList wEffAtom w atoms
  wList wStr w vars
  wTy w inner
wTy w (TyConstrained constraints inner) =
  wInt w 6
  wList wConstraint w constraints
  wTy w inner
wTy w (TyNamed name inner domain) =
  wInt w 7
  wStr w name
  wTy w inner
  wOpt wEffAtom w domain
wTy w (TyQual inner terms loc) =
  wInt w 8
  wTy w inner
  wList wEffParam w terms
  wOpt wLoc w loc
wTy w (TyRow atoms vars loc) =
  wInt w 9
  wList wEffAtom w atoms
  wList wStr w vars
  wOpt wLoc w loc
wTy w (TyAuth terms loc) =
  wInt w 10
  wList wEffParam w terms
  wOpt wLoc w loc

wConstraint : Writer -> Constraint -> Unit
wConstraint w (Constraint head args origin loc) =
  wStr w head
  wList wTy w args
  wOrigin w origin
  wOpt wLoc w loc

wEffAtom : Writer -> EffAtomTy -> Unit
wEffAtom w (EffAtomTy label origin param loc isPattern) =
  wStr w label
  wOrigin w origin
  wEffParam w param
  wOpt wLoc w loc
  wBool w isPattern

wEffParam : Writer -> EffParamTy -> Unit
wEffParam w EPTop = wInt w 0
wEffParam w (EPLit s) =
  wInt w 1
  wStr w s
wEffParam w (EPName s) =
  wInt w 2
  wStr w s
wEffParam w (EPSet ss) =
  wInt w 3
  wList wStr w ss
wEffParam w (EPProduct fields) =
  wInt w 4
  wList wEffField w fields
wEffParam w (EPIn label origin s) =
  wInt w 5
  wStr w label
  wOrigin w origin
  wStr w s
wEffParam w (EPArg label origin isPattern arg) =
  wInt w 6
  wStr w label
  wOrigin w origin
  wBool w isPattern
  wTy w arg

wEffField : Writer -> (String, EffParamTy) -> Unit
wEffField w (name, param) =
  wStr w name
  wEffParam w param

-- ── writing Core ────────────────────────────────────────────────────────────

wExpr : Writer -> CExpr -> Unit
wExpr w (CLit lit) =
  wInt w 0
  wLit w lit
wExpr w (CVar name addr) =
  wInt w 1
  wStr w name
  wAddr w addr
wExpr w (CApp f args site) =
  wInt w 2
  wExpr w f
  wList wExpr w args
  wCallSite w site
wExpr w (CLam pats body) =
  wInt w 3
  wList wPat w pats
  wExpr w body
wExpr w (CLet isRec pat rhs body) =
  wInt w 4
  wBool w isRec
  wPat w pat
  wExpr w rhs
  wExpr w body
wExpr w (CLetGroup binds body) =
  wInt w 5
  wList wBind w binds
  wExpr w body
wExpr w (CMatch scrut arms) =
  wInt w 6
  wExpr w scrut
  wList wArm w arms
wExpr w (CDecision scrut arms tree) =
  wInt w 7
  wExpr w scrut
  wList wArm w arms
  wTree w tree
wExpr w (CIf cond yes no) =
  wInt w 8
  wExpr w cond
  wExpr w yes
  wExpr w no
wExpr w (CBinPrim op l r tag site) =
  wInt w 9
  wStr w op
  wExpr w l
  wExpr w r
  wStr w tag
  wLoc w site
wExpr w (CUnOp op x tag site) =
  wInt w 10
  wStr w op
  wExpr w x
  wStr w tag
  wLoc w site
wExpr w (CTuple es) =
  wInt w 11
  wList wExpr w es
wExpr w (CList es) =
  wInt w 12
  wList wExpr w es
wExpr w (CRecord name fields) =
  wInt w 13
  wStr w name
  wList wField w fields
wExpr w (CFieldAccess x label record ordinal) =
  wInt w 14
  wExpr w x
  wStr w label
  wStr w record
  wInt w ordinal
wExpr w (CRecordUpdate name base fields) =
  wInt w 15
  wStr w name
  wExpr w base
  wList wField w fields
wExpr w (CVariantUpdate con base fields) =
  wInt w 16
  wStr w con
  wExpr w base
  wList wField w fields
wExpr w (CArray es) =
  wInt w 17
  wList wExpr w es
wExpr w (CRangeList lo hi inclusive) =
  wInt w 18
  wExpr w lo
  wExpr w hi
  wBool w inclusive
wExpr w (CRangeArray lo hi inclusive) =
  wInt w 19
  wExpr w lo
  wExpr w hi
  wBool w inclusive
wExpr w (CBlock stmts) =
  wInt w 20
  wList wStmt w stmts
wExpr w (CMethod name ev) =
  wInt w 21
  wStr w name
  wEvidence w ev
wExpr w (CDict name routes) =
  wInt w 22
  wStr w name
  wList wRoute w routes
wExpr w (CStatic e) =
  wInt w 23
  wExpr w e

export
wEvidence : Writer -> MethodEvidence -> Unit
wEvidence w (MethodEvidence iface arity dispatch prereqs context) =
  wStr w iface
  wInt w arity
  wRoute w dispatch
  wList wRoute w prereqs
  wList wRoute w context

wCallSite : Writer -> CallSite -> Unit
wCallSite w (CallSite mode isTail loc) =
  wCallMode w mode
  wBool w isTail
  wLoc w loc

wCallMode : Writer -> CallMode -> Unit
wCallMode w CallExact = wInt w 0
wCallMode w (CallPartial n) =
  wInt w 1
  wInt w n
wCallMode w (CallOver n) =
  wInt w 2
  wInt w n
wCallMode w CallDynamic = wInt w 3

wField : Writer -> CField -> Unit
wField w (CField label ordinal e) =
  wStr w label
  wInt w ordinal
  wExpr w e

wArm : Writer -> CArm -> Unit
wArm w (CArm pat guards body) =
  wInt w 0
  wPat w pat
  wList wGuard w guards
  wExpr w body
wArm w (CArmAlt pat guards owner) =
  wInt w 1
  wPat w pat
  wList wGuard w guards
  wInt w owner

wGuard : Writer -> CGuard -> Unit
wGuard w (CGBool e) =
  wInt w 0
  wExpr w e
wGuard w (CGBind pat e) =
  wInt w 1
  wPat w pat
  wExpr w e

wTree : Writer -> CTree -> Unit
wTree w (CTFail site) =
  wInt w 0
  wFailSite w site
wTree w (CTLeaf arm) =
  wInt w 1
  wInt w arm
wTree w (CTGuard arm onFail) =
  wInt w 2
  wInt w arm
  wTree w onFail
wTree w (CTSwitch branches fallback) =
  wInt w 3
  wList wBranch w branches
  wTree w fallback
wTree w (CTDrop rest) =
  wInt w 4
  wTree w rest

wFailSite : Writer -> FailSite -> Unit
wFailSite w (NoArm loc) =
  wInt w 0
  wLoc w loc
wFailSite w (LetRefuted loc) =
  wInt w 1
  wLoc w loc
wFailSite w (VariantMiss loc con) =
  wInt w 2
  wLoc w loc
  wStr w con

wBranch : Writer -> CTBranch -> Unit
wBranch w (CTBranch head tree) =
  wHead w head
  wTree w tree

wHead : Writer -> CHead -> Unit
wHead w (HCon name arity) =
  wInt w 0
  wStr w name
  wInt w arity
wHead w (HTuple arity) =
  wInt w 1
  wInt w arity
wHead w HCons = wInt w 2
wHead w HNil = wInt w 3
wHead w HUnit = wInt w 4
wHead w (HLit lit) =
  wInt w 5
  wLit w lit

wStmt : Writer -> CStmt -> Unit
wStmt w (CSExpr e) =
  wInt w 0
  wExpr w e
wStmt w (CSLet isRec pat e) =
  wInt w 1
  wBool w isRec
  wPat w pat
  wExpr w e
wStmt w (CSAssign name e) =
  wInt w 2
  wStr w name
  wExpr w e

export
wBind : Writer -> CBind -> Unit
wBind w (CBind name clauses site bid) =
  wStr w name
  wList wClause w clauses
  wLoc w site
  wBinderId w bid

wClause : Writer -> CClause -> Unit
wClause w (CClause pats body) =
  wList wPat w pats
  wExpr w body

export
wEntry : Writer -> CImplEntry -> Unit
wEntry w (CImplEntry method score arity body) =
  wStr w method
  wInt w score
  wInt w arity
  wImplBody w body

wImplBody : Writer -> CImplBody -> Unit
wImplBody w (CImplTagged tag key iface sym positions pats body) =
  wInt w 0
  wStr w tag
  wStr w key
  wStr w iface
  wImplSym w sym
  wList wInt w positions
  wList wPat w pats
  wExpr w body
wImplBody w (CImplDefault iface tag key sym positions pats body) =
  wInt w 1
  wStr w iface
  wStr w tag
  wStr w key
  wImplSym w sym
  wList wInt w positions
  wList wPat w pats
  wExpr w body

wImplSym : Writer -> ImplSym -> Unit
wImplSym w (ImplSym tag iface key) =
  wStr w tag
  wStr w iface
  wStr w key

-- ── the reader ──────────────────────────────────────────────────────────────

-- The input as bytes and as text, its byte length, the offset of the next
-- token's separator, the number of tokens read, the first refusal (`""` when
-- there is none) and the string table.
export data Reader =
  Reader ByteBlock String Int (Ref Int) (Ref Int) (Ref String) (Ref (Array String)) RoutesRead

export
refuse : Reader -> String -> a -> a
refuse (Reader _ _ len pos tokens err _ _) what placeholder =
  if !err == "" then
    err := "\{what} at token \{!tokens} (byte \{!pos})"
    pos := len
  placeholder

-- The byte at [p], or -1 past the end.
byteAt : Reader -> Int -> Int
byteAt (Reader bytes _ len _ _ _ _ _) p =
  if p < len then byteBlockGetUnsafe p bytes else -1

isTokenEnd : Int -> Bool
isTokenEnd c = c == 32 || c == -1

isDigit : Int -> Bool
isDigit c = c >= 48 && c <= 57

export
rInt : Reader -> Int
rInt (r@(Reader _ _ _ pos _ _ _ _)) =
  let start = !pos
  if byteAt r start /= 32 then
    refuse r "truncated text or a missing separator" 0
  else
    let neg = byteAt r (start + 1) == 45
    let first = if neg then start + 2 else start + 1
    if not (isDigit (byteAt r first)) then
      refuse r "expected an integer" 0
    else
      rDigits r first 0 neg

-- Accumulates below zero so the least `Int` is representable.
-- Bound: a where-local go would close over the reader on the decode hot path.
-- lint-disable-next-line rule-threaded-invariant
rDigits : Reader -> Int -> Int -> Bool -> Int
rDigits (r@(Reader _ _ _ pos tokens _ _ _)) p acc neg =
  let c = byteAt r p
  if isDigit c then
    let d = c - 48
    if acc < intMinBound / 10
      || acc == intMinBound / 10 && d > 0 - intMinBound % 10 then
      refuse r "integer out of range" 0
    else
      rDigits r (p + 1) (acc * 10 - d) neg
  else if not neg && acc == intMinBound then
    refuse r "integer out of range" 0
  else
    pos := p
    tokens := !tokens + 1
    if neg then acc else 0 - acc

-- The version, then the string table.
readHeader : String -> Reader -> Unit
readHeader tag (r@(Reader _ _ _ pos tokens _ strings _)) =
  let magic = byteBlockFromString tag
  let after = byteBlockLength magic
  if not (matchesAt r magic 0) || not (isTokenEnd (byteAt r after)) then
    refuse r "not an \{tag} text" ()
  else
    pos := after
    tokens := 1
    let count = rLength r
    strings := arrayFromList (rStrings r count [])

matchesAt : Reader -> ByteBlock -> Int -> Bool
matchesAt r magic start = go start
  where
    go i =
      i >= byteBlockLength magic
        || byteAt r i == byteBlockGetUnsafe i magic && go (i + 1)

-- A count of following items.  Each takes at least two bytes, which bounds the
-- work a corrupt count can ask for.
rLength : Reader -> Int
rLength (r@(Reader _ _ len pos _ _ _ _)) =
  let n = rInt r
  if n < 0 || n > (len - !pos) / 2 then refuse r "impossible length" 0 else n

rStrings : Reader -> Int -> List String -> List String
rStrings r n acc =
  if n <= 0 then
    reverse acc
  else
    let s = rTableEntry r
    rStrings r (n - 1) (s :: acc)

rTableEntry : Reader -> String
rTableEntry (r@(Reader _ text len pos _ _ _ _)) =
  let n = rInt r
  let colon = !pos
  if byteAt r colon /= 58 then
    refuse r "expected `:` after a string length" ""
  else
    let start = colon + 1
    -- The separator after the bytes is ASCII, so the slice ends on a codepoint
    -- boundary and cannot panic.
    if n < 0 || n > len - start || not (isTokenEnd (byteAt r (start + n))) then
      refuse r "bad string length" ""
    else
      pos := start + n
      stringSliceBytes start (start + n) text

readEnd : Reader -> Unit
readEnd (r@(Reader _ _ len pos _ _ _ _)) =
  if rInt r /= 0 then
    refuse r "missing end marker" ()
  else if !pos /= len then
    refuse r "trailing text" ()

export
rStr : Reader -> String
rStr (r@(Reader _ _ _ _ _ _ strings _)) =
  let i = rInt r
  let table = !strings
  if i < 0 || i >= arrayLength table then
    refuse r "string index out of range" ""
  else
    arrayGetUnsafe i table

export
rBool : Reader -> Bool
rBool r = match rInt r
  0 => False
  1 => True
  _ => refuse r "bad Bool" False

rFloat : Reader -> Float
rFloat r =
  let hi = rInt r
  let lo = rInt r
  if hi < 0 || hi > 4294967295 || lo < 0 || lo > 4294967295 then
    refuse r "bad Float" 0.0
  else
    bytesToFloat64
      [|
        hi / 16777216,
        hi / 65536 % 256,
        hi / 256 % 256,
        hi % 256,
        lo / 16777216,
        lo / 65536 % 256,
        lo / 256 % 256,
        lo % 256,
      |]
      0

export
rList : (Reader -> a) -> Reader -> List a
rList f r =
  let n = rLength r
  rItems f r n []

rItems : (Reader -> a) -> Reader -> Int -> List a -> List a
rItems f (r@(Reader _ _ _ _ _ err _ _)) count items = go count items
  where
    go n acc =
      if n <= 0 || !err /= "" then
        reverse acc
      else
        let x = f r
        go (n - 1) (x :: acc)

export
rOpt : (Reader -> a) -> Reader -> Option a
rOpt f r = match rInt r
  0 => None
  1 => Some (f r)
  _ => refuse r "bad Option" None

-- ── reading the AST leaves ──────────────────────────────────────────────────

export
rLoc : Reader -> Loc
rLoc r =
  let file = rStr r
  let line = rInt r
  let col = rInt r
  let endLine = rInt r
  let endCol = rInt r
  Loc file line col endLine endCol

export
rBinderId : Reader -> BinderId
rBinderId r =
  let mid = rStr r
  let n = rInt r
  BinderId mid n

export
rAddr : Reader -> Addr
rAddr r = match rInt r
  0 =>
    let frame = rInt r
    let slot = rInt r
    ALocal frame slot
  1 => AGlobal
  _ => refuse r "bad Addr tag" AGlobal

export
rLit : Reader -> Lit
rLit r = match rInt r
  0 => LInt (rInt r)
  1 => LFloat (rFloat r)
  2 =>
    let hi = rInt r
    let lo = rInt r
    LU64 hi lo
  3 =>
    let hi = rInt r
    let lo = rInt r
    LI64 hi lo
  4 => LString (rStr r)
  5 => LChar (rStr r)
  6 => LByte (rInt r)
  7 => LBool (rBool r)
  8 => LUnit
  _ => refuse r "bad Lit tag" LUnit

rOrigin : Reader -> TyConOrigin
rOrigin r = match rInt r
  0 => OriginUnresolved
  1 => OriginBuiltin
  2 => OriginModule (rStr r)
  _ => refuse r "bad TyConOrigin tag" OriginUnresolved

export
rRoute : Reader -> Route
rRoute r = match rInt r
  0 => RNone
  1 =>
    let key = rStr r
    let reqs = rList rRoute r
    let sups = rList rRoute r
    noteRead (rRoutes r) (instanceRoute key reqs sups)
  2 => RDict (rStr r)
  3 => RDictFwd (rStr r)
  4 => RScalar (rStr r)
  5 =>
    let inner = rRoute r
    let path = rList rInt r
    RProj inner path
  6 => match readBack (rRoutes r) (rInt r)
    Some route => route
    None => refuse r "bad Route number" RNone
  _ => refuse r "bad Route tag" RNone

rRoutes : Reader -> RoutesRead
rRoutes (Reader _ _ _ _ _ _ _ routes) = routes

rPat : Reader -> Pat
rPat r = match rInt r
  0 =>
    let name = rStr r
    let loc = rLoc r
    let bid = rBinderId r
    PVar name loc bid
  1 => PWild
  2 => PLit (rLit r)
  3 =>
    let name = rStr r
    let origin = rOrigin r
    let ps = rList rPat r
    PCon name origin ps
  4 =>
    let h = rPat r
    let t = rPat r
    PCons h t
  5 => PTuple (rList rPat r)
  6 => PList (rList rPat r)
  7 =>
    let name = rStr r
    let loc = rLoc r
    let bid = rBinderId r
    let inner = rPat r
    PAs name loc bid inner
  8 => POr (rList rPat r)
  9 =>
    let lo = rLit r
    let hi = rLit r
    let inclusive = rBool r
    PRng lo hi inclusive
  10 =>
    let name = rStr r
    let origin = rOrigin r
    let fields = rList rRecField r
    let rest = rBool r
    PRec name origin fields rest
  11 =>
    let inner = rPat r
    let ty = rTy r
    PAnn inner ty
  _ => refuse r "bad Pat tag" PWild

rRecField : Reader -> RecPatField
rRecField r =
  let name = rStr r
  let loc = rLoc r
  let bid = rBinderId r
  let sub = rOpt rPat r
  RecPatField name loc bid sub

rTy : Reader -> Ty
rTy r = match rInt r
  0 =>
    let name = rStr r
    let loc = rOpt rLoc r
    let origin = rOrigin r
    TyCon { tyConName = name, tyConLoc = loc, tyConOrigin = origin }
  1 => TyVar (rStr r)
  2 =>
    let f = rTy r
    let a = rTy r
    TyApp f a
  3 =>
    let a = rTy r
    let b = rTy r
    TyFun a b
  4 => TyTuple (rList rTy r)
  5 =>
    let atoms = rList rEffAtom r
    let vars = rList rStr r
    let inner = rTy r
    TyEffect atoms vars inner
  6 =>
    let constraints = rList rConstraint r
    let inner = rTy r
    TyConstrained constraints inner
  7 =>
    let name = rStr r
    let inner = rTy r
    let domain = rOpt rEffAtom r
    TyNamed name inner domain
  8 =>
    let inner = rTy r
    let terms = rList rEffParam r
    let loc = rOpt rLoc r
    TyQual inner terms loc
  9 =>
    let atoms = rList rEffAtom r
    let vars = rList rStr r
    let loc = rOpt rLoc r
    TyRow atoms vars loc
  10 =>
    let terms = rList rEffParam r
    let loc = rOpt rLoc r
    TyAuth terms loc
  _ => refuse r "bad Ty tag" (TyVar "")

rConstraint : Reader -> Constraint
rConstraint r =
  let head = rStr r
  let args = rList rTy r
  let origin = rOrigin r
  let loc = rOpt rLoc r
  Constraint {
    constraintHead = head,
    constraintArgs = args,
    constraintOrigin = origin,
    constraintLoc = loc,
  }

rEffAtom : Reader -> EffAtomTy
rEffAtom r =
  let label = rStr r
  let origin = rOrigin r
  let param = rEffParam r
  let loc = rOpt rLoc r
  let isPattern = rBool r
  EffAtomTy {
    eatLabel = label,
    eatOrigin = origin,
    eatParam = param,
    eatLoc = loc,
    eatPattern = isPattern,
  }

rEffParam : Reader -> EffParamTy
rEffParam r = match rInt r
  0 => EPTop
  1 => EPLit (rStr r)
  2 => EPName (rStr r)
  3 => EPSet (rList rStr r)
  4 => EPProduct (rList rEffField r)
  5 =>
    let label = rStr r
    let origin = rOrigin r
    EPIn label origin (rStr r)
  6 =>
    let label = rStr r
    let origin = rOrigin r
    let isPattern = rBool r
    EPArg label origin isPattern (rTy r)
  _ => refuse r "bad EffParamTy tag" EPTop

rEffField : Reader -> (String, EffParamTy)
rEffField r =
  let name = rStr r
  let param = rEffParam r
  (name, param)

-- ── reading Core ────────────────────────────────────────────────────────────

rExpr : Reader -> CExpr
rExpr r = match rInt r
  0 => CLit (rLit r)
  1 =>
    let name = rStr r
    let addr = rAddr r
    CVar name addr
  2 =>
    let f = rExpr r
    let args = rList rExpr r
    let site = rCallSite r
    CApp f args site
  3 =>
    let pats = rList rPat r
    let body = rExpr r
    CLam pats body
  4 =>
    let isRec = rBool r
    let pat = rPat r
    let rhs = rExpr r
    let body = rExpr r
    CLet isRec pat rhs body
  5 =>
    let binds = rList rBind r
    let body = rExpr r
    CLetGroup binds body
  6 =>
    let scrut = rExpr r
    let arms = rList rArm r
    CMatch scrut arms
  7 =>
    let scrut = rExpr r
    let arms = rList rArm r
    let tree = rTree r
    CDecision scrut arms tree
  8 =>
    let cond = rExpr r
    let yes = rExpr r
    let no = rExpr r
    CIf cond yes no
  9 =>
    let op = rStr r
    let left = rExpr r
    let right = rExpr r
    let tag = rStr r
    let site = rLoc r
    CBinPrim op left right tag site
  10 =>
    let op = rStr r
    let x = rExpr r
    let tag = rStr r
    let site = rLoc r
    CUnOp op x tag site
  11 => CTuple (rList rExpr r)
  12 => CList (rList rExpr r)
  13 =>
    let name = rStr r
    let fields = rList rField r
    CRecord name fields
  14 =>
    let x = rExpr r
    let label = rStr r
    let record = rStr r
    let ordinal = rInt r
    CFieldAccess x label record ordinal
  15 =>
    let name = rStr r
    let base = rExpr r
    let fields = rList rField r
    CRecordUpdate name base fields
  16 =>
    let con = rStr r
    let base = rExpr r
    let fields = rList rField r
    CVariantUpdate con base fields
  17 => CArray (rList rExpr r)
  18 =>
    let lo = rExpr r
    let hi = rExpr r
    let inclusive = rBool r
    CRangeList lo hi inclusive
  19 =>
    let lo = rExpr r
    let hi = rExpr r
    let inclusive = rBool r
    CRangeArray lo hi inclusive
  20 => CBlock (rList rStmt r)
  21 =>
    let name = rStr r
    let ev = rEvidence r
    CMethod name ev
  22 =>
    let name = rStr r
    let routes = rList rRoute r
    CDict name routes
  23 => CStatic (rExpr r)
  _ => refuse r "bad CExpr tag" (CLit LUnit)

export
rEvidence : Reader -> MethodEvidence
rEvidence r =
  let iface = rStr r
  let arity = rInt r
  let dispatch = rRoute r
  let prereqs = rList rRoute r
  let context = rList rRoute r
  MethodEvidence {
    meIface = iface,
    meArity = arity,
    meDispatch = dispatch,
    mePrereqs = prereqs,
    meContext = context,
  }

rCallSite : Reader -> CallSite
rCallSite r =
  let mode = rCallMode r
  let isTail = rBool r
  let loc = rLoc r
  CallSite mode isTail loc

rCallMode : Reader -> CallMode
rCallMode r = match rInt r
  0 => CallExact
  1 => CallPartial (rInt r)
  2 => CallOver (rInt r)
  3 => CallDynamic
  _ => refuse r "bad CallMode tag" CallDynamic

rField : Reader -> CField
rField r =
  let label = rStr r
  let ordinal = rInt r
  let e = rExpr r
  CField label ordinal e

rArm : Reader -> CArm
rArm r = match rInt r
  0 =>
    let pat = rPat r
    let guards = rList rGuard r
    let body = rExpr r
    CArm pat guards body
  1 =>
    let pat = rPat r
    let guards = rList rGuard r
    let owner = rInt r
    CArmAlt pat guards owner
  _ => refuse r "bad CArm tag" (CArm PWild [] (CLit LUnit))

rGuard : Reader -> CGuard
rGuard r = match rInt r
  0 => CGBool (rExpr r)
  1 =>
    let pat = rPat r
    let e = rExpr r
    CGBind pat e
  _ => refuse r "bad CGuard tag" (CGBool (CLit LUnit))

rTree : Reader -> CTree
rTree r = match rInt r
  0 => CTFail (rFailSite r)
  1 => CTLeaf (rInt r)
  2 =>
    let arm = rInt r
    let onFail = rTree r
    CTGuard arm onFail
  3 =>
    let branches = rList rBranch r
    let fallback = rTree r
    CTSwitch branches fallback
  4 => CTDrop (rTree r)
  _ => refuse r "bad CTree tag" (CTLeaf 0)

rFailSite : Reader -> FailSite
rFailSite r = match rInt r
  0 => NoArm (rLoc r)
  1 => LetRefuted (rLoc r)
  2 =>
    let loc = rLoc r
    let con = rStr r
    VariantMiss loc con
  _ => refuse r "bad FailSite tag" (NoArm (Loc "" 0 0 0 0))

rBranch : Reader -> CTBranch
rBranch r =
  let head = rHead r
  let tree = rTree r
  CTBranch head tree

rHead : Reader -> CHead
rHead r = match rInt r
  0 =>
    let name = rStr r
    let arity = rInt r
    HCon name arity
  1 => HTuple (rInt r)
  2 => HCons
  3 => HNil
  4 => HUnit
  5 => HLit (rLit r)
  _ => refuse r "bad CHead tag" HUnit

rStmt : Reader -> CStmt
rStmt r = match rInt r
  0 => CSExpr (rExpr r)
  1 =>
    let isRec = rBool r
    let pat = rPat r
    let e = rExpr r
    CSLet isRec pat e
  2 =>
    let name = rStr r
    let e = rExpr r
    CSAssign name e
  _ => refuse r "bad CStmt tag" (CSExpr (CLit LUnit))

export
rBind : Reader -> CBind
rBind r =
  let name = rStr r
  let clauses = rList rClause r
  let site = rLoc r
  let bid = rBinderId r
  CBind name clauses site bid

rClause : Reader -> CClause
rClause r =
  let pats = rList rPat r
  let body = rExpr r
  CClause pats body

export
rEntry : Reader -> CImplEntry
rEntry r =
  let method = rStr r
  let score = rInt r
  let arity = rInt r
  let body = rImplBody r
  CImplEntry method score arity body

rImplBody : Reader -> CImplBody
rImplBody r = match rInt r
  0 =>
    let tag = rStr r
    let key = rStr r
    let iface = rStr r
    let sym = rImplSym r
    let positions = rList rInt r
    let pats = rList rPat r
    let body = rExpr r
    CImplTagged tag key iface sym positions pats body
  1 =>
    let iface = rStr r
    let tag = rStr r
    let key = rStr r
    let sym = rImplSym r
    let positions = rList rInt r
    let pats = rList rPat r
    let body = rExpr r
    CImplDefault iface tag key sym positions pats body
  _ =>
    refuse
      r
      "bad CImplBody tag"
      (CImplDefault "" "" "" (ImplSym "" "" "") [] [] (CLit LUnit))

rImplSym : Reader -> ImplSym
rImplSym r =
  let tag = rStr r
  let iface = rStr r
  let key = rStr r
  ImplSym tag iface key
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "RoutesWritten" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false) (mem "RoutesRead" false) (mem "routesRead" false) (mem "readBack" false) (mem "noteRead" false))))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8Lossy" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "Ty" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Route" true) (mem "BinderId" true) (mem "Addr" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CallMode" true) (mem "CallSite" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "FailSite" true) (mem "CTBranch" true) (mem "CHead" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true))))
(DTypeSig true "encodeBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "String"))))
(DFunDef false "encodeBodies" ((PVar "binds") (PVar "entries")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkcore1"))) (EApp (EApp (EVar "writeBodies") (EVar "binds")) (EVar "entries"))))
(DTypeSig false "writeBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "writeBodies" ((PVar "binds") (PVar "entries") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "entries")))))
(DTypeSig true "decodeBodies" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "decodeBodies" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkcore1"))) (EVar "readBodies")) (EVar "text")))
(DTypeSig false "readBodies" (TyFun (TyCon "Reader") (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "readBodies" ((PVar "r")) (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoExpr (ETuple (EVar "binds") (EVar "entries")))))
(DTypeSig true "encodeStream" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Writer") (TyCon "Unit")) (TyCon "String"))))
(DFunDef false "encodeStream" ((PVar "tag") (PVar "body")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EVar "Writer") (EApp (EVar "BB.new") (ELit LUnit))) (EApp (EVar "new") (ELit LUnit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "routesWritten") (ELit LUnit)))) (DoExpr (EApp (EVar "body") (EVar "w"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "withTable") (EVar "tag")) (EVar "w")))))
(DTypeSig true "decodeStream" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "decodeStream" ((PVar "tag") (PVar "body") (PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoLet false false (PVar "len") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Reader") (EVar "bytes")) (EVar "text")) (EVar "len")) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LString "")))) (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (ELit (LString ""))))) (EApp (EVar "routesRead") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "readHeader") (EVar "tag")) (EVar "r"))) (DoLet false false (PVar "value") (EApp (EVar "body") (EVar "r"))) (DoExpr (EApp (EVar "readEnd") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Reader" PWild PWild PWild PWild PWild (PVar "err") PWild PWild) () (EIf (EBinOp "==" (EUnOp "!" (EVar "err")) (ELit (LString ""))) (EApp (EVar "Ok") (EVar "value")) (EApp (EVar "Err") (EUnOp "!" (EVar "err")))))))))
(DData Abstract "Writer" () ((variant "Writer" (ConPos (TyCon "BB.Builder") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "RoutesWritten")))) ())
(DTypeSig false "emitByte" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitByte" ((PVar "b") (PVar "c")) (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "U8.truncate") (EVar "c"))) (EVar "b")))
(DTypeSig false "emitText" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitText" ((PVar "b") (PVar "s")) (EApp (EApp (EVar "BB.emitBytes") (EApp (EVar "encodeUtf8") (EVar "s"))) (EVar "b")))
(DTypeSig false "emitDigits" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitDigits" ((PVar "b") (PVar "n")) (EBlock (DoExpr (EIf (EBinOp "<=" (EVar "n") (EUnOp "-" (ELit (LInt 10)))) (EApp (EApp (EVar "emitDigits") (EVar "b")) (EBinOp "/" (EVar "n") (ELit (LInt 10)))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (EBinOp "-" (ELit (LInt 48)) (EBinOp "%" (EVar "n") (ELit (LInt 10))))))))
(DTypeSig false "emitDecimal" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitDecimal" ((PVar "b") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 45)))) (DoExpr (EApp (EApp (EVar "emitDigits") (EVar "b")) (EVar "n")))) (EApp (EApp (EVar "emitDigits") (EVar "b")) (EBinOp "-" (ELit (LInt 0)) (EVar "n")))))
(DTypeSig false "emitToken" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitToken" ((PVar "b") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 32)))) (DoExpr (EApp (EApp (EVar "emitDecimal") (EVar "b")) (EVar "n")))))
(DTypeSig false "withTable" (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "String"))))
(DFunDef false "withTable" ((PVar "tag") (PCon "Writer" (PVar "body") PWild (PVar "strings") (PVar "count") PWild)) (EBlock (DoLet false false (PVar "head") (EApp (EVar "BB.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitText") (EVar "head")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "emitToken") (EVar "head")) (EUnOp "!" (EVar "count")))) (DoExpr (EApp (EApp (EVar "emitEntries") (EVar "head")) (EApp (EVar "reverse") (EUnOp "!" (EVar "strings"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "BB.buildBytes") (EVar "head"))) (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "BB.buildBytes") (EVar "body"))))))))
(DTypeSig false "emitEntries" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitEntries" ((PVar "b") (PCons (PVar "s") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "emitToken") (EVar "b")) (EApp (EVar "stringByteLength") (EVar "s")))) (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 58)))) (DoExpr (EApp (EApp (EVar "emitText") (EVar "b")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "emitEntries") (EVar "b")) (EVar "rest")))))
(DTypeSig true "wInt" (TyFun (TyCon "Writer") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "wInt" ((PCon "Writer" (PVar "body") PWild PWild PWild PWild) (PVar "n")) (EApp (EApp (EVar "emitToken") (EVar "body")) (EVar "n")))
(DTypeSig true "wStr" (TyFun (TyCon "Writer") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "wStr" ((PVar "w") (PVar "s")) (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "intern") (EVar "w")) (EVar "s"))))
(DTypeSig false "intern" (TyFun (TyCon "Writer") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "intern" ((PCon "Writer" PWild (PVar "index") (PVar "strings") (PVar "count") PWild) (PVar "s")) (EMatch (EApp (EApp (EVar "get") (EVar "s")) (EVar "index")) (arm (PCon "Some" (PVar "i")) () (EVar "i")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "i") (EUnOp "!" (EVar "count"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "s")) (EVar "i")) (EVar "index"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "strings")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "strings"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EVar "i"))))))
(DTypeSig true "wBool" (TyFun (TyCon "Writer") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "wBool" ((PVar "w") (PVar "b")) (EApp (EApp (EVar "wInt") (EVar "w")) (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "wFloat" (TyFun (TyCon "Writer") (TyFun (TyCon "Float") (TyCon "Unit"))))
(DFunDef false "wFloat" ((PVar "w") (PVar "f")) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "word32At") (EVar "bs")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "word32At") (EVar "bs")) (ELit (LInt 4)))))))
(DTypeSig false "word32At" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "word32At" ((PVar "bs") (PVar "i")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")) (ELit (LInt 16777216))) (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bs")) (ELit (LInt 65536)))) (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "bs")) (ELit (LInt 256)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "bs"))))
(DTypeSig true "wList" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wList" ((PVar "f") (PVar "w") (PVar "xs")) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EVar "length") (EVar "xs")))) (DoExpr (EApp (EApp (EApp (EVar "wEach") (EVar "f")) (EVar "w")) (EVar "xs")))))
(DTypeSig false "wEach" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wEach" ((PVar "f") (PVar "w") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig true "wOpt" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wOpt" (PWild (PVar "w") (PCon "None")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wOpt" ((PVar "f") (PVar "w") (PCon "Some" (PVar "x"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "x")))))
(DTypeSig true "wLoc" (TyFun (TyCon "Writer") (TyFun (TyCon "Loc") (TyCon "Unit"))))
(DFunDef false "wLoc" ((PVar "w") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "file"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "col"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "endLine"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "endCol")))))
(DTypeSig true "wBinderId" (TyFun (TyCon "Writer") (TyFun (TyCon "BinderId") (TyCon "Unit"))))
(DFunDef false "wBinderId" ((PVar "w") (PCon "BinderId" (PVar "mid") (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DTypeSig true "wAddr" (TyFun (TyCon "Writer") (TyFun (TyCon "Addr") (TyCon "Unit"))))
(DFunDef false "wAddr" ((PVar "w") (PCon "ALocal" (PVar "frame") (PVar "slot"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "frame"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slot")))))
(DFunDef false "wAddr" ((PVar "w") (PCon "AGlobal")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DTypeSig true "wLit" (TyFun (TyCon "Writer") (TyFun (TyCon "Lit") (TyCon "Unit"))))
(DFunDef false "wLit" ((PVar "w") (PCon "LInt" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LFloat" (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wFloat") (EVar "w")) (EVar "f")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LU64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "lo")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LI64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "lo")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LString" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LChar" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LByte" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LBool" (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "b")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DTypeSig false "wOrigin" (TyFun (TyCon "Writer") (TyFun (TyCon "TyConOrigin") (TyCon "Unit"))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginUnresolved")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginBuiltin")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginModule" (PVar "mid"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "mid")))))
(DTypeSig true "wRoute" (TyFun (TyCon "Writer") (TyFun (TyCon "Route") (TyCon "Unit"))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RNone")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRoute" ((PAs "w" (PCon "Writer" PWild PWild PWild PWild (PVar "routes"))) (PAs "route" (PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "routes")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "number"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "sups"))) (DoExpr (EApp (EApp (EVar "noteWritten") (EVar "routes")) (EVar "route")))))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RDict" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RDictFwd" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RScalar" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RProj" (PVar "inner") (PVar "path"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wRoute") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "path")))))
(DTypeSig false "wPat" (TyFun (TyCon "Writer") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "wPat" ((PVar "w") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "bid"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PWild")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wPat" ((PVar "w") (PCon "PLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PCon" (PVar "name") (PVar "origin") (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "h"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "t")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PList" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PAs" (PVar "name") (PVar "loc") (PVar "bid") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner")))))
(DFunDef false "wPat" ((PVar "w") (PCon "POr" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PRec" (PVar "name") (PVar "origin") (PVar "fields") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRecField")) (EVar "w")) (EVar "fields"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "rest")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PLoc" PWild (PVar "inner"))) (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner")))
(DFunDef false "wPat" ((PVar "w") (PCon "PAnn" (PVar "inner") (PVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "ty")))))
(DTypeSig false "wRecField" (TyFun (TyCon "Writer") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "wRecField" ((PVar "w") (PCon "RecPatField" (PVar "name") (PVar "loc") (PVar "bid") (PVar "sub"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wPat")) (EVar "w")) (EVar "sub")))))
(DTypeSig false "wTy" (TyFun (TyCon "Writer") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyCon" (PVar "name") (PVar "loc") (PVar "origin"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyVar" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyApp" (PVar "f") (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "a")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "b")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyTuple" (PVar "tys"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wTy")) (EVar "w")) (EVar "tys")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyEffect" (PVar "atoms") (PVar "vars") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffAtom")) (EVar "w")) (EVar "atoms"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "vars"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyConstrained" (PVar "constraints") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wConstraint")) (EVar "w")) (EVar "constraints"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyNamed" (PVar "name") (PVar "inner") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wEffAtom")) (EVar "w")) (EVar "domain")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffParam")) (EVar "w")) (EVar "terms"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyRow" (PVar "atoms") (PVar "vars") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffAtom")) (EVar "w")) (EVar "atoms"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "vars"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyAuth" (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffParam")) (EVar "w")) (EVar "terms"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DTypeSig false "wConstraint" (TyFun (TyCon "Writer") (TyFun (TyCon "Constraint") (TyCon "Unit"))))
(DFunDef false "wConstraint" ((PVar "w") (PCon "Constraint" (PVar "head") (PVar "args") (PVar "origin") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wTy")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DTypeSig false "wEffAtom" (TyFun (TyCon "Writer") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "wEffAtom" ((PVar "w") (PCon "EffAtomTy" (PVar "label") (PVar "origin") (PVar "param") (PVar "loc") (PVar "isPattern"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wEffParam") (EVar "w")) (EVar "param"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isPattern")))))
(DTypeSig false "wEffParam" (TyFun (TyCon "Writer") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPTop")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPLit" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPName" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPSet" (PVar "ss"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "ss")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPProduct" (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPIn" (PVar "label") (PVar "origin") (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPArg" (PVar "label") (PVar "origin") (PVar "isPattern") (PVar "arg"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isPattern"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "arg")))))
(DTypeSig false "wEffField" (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyCon "Unit"))))
(DFunDef false "wEffField" ((PVar "w") (PTuple (PVar "name") (PVar "param"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEffParam") (EVar "w")) (EVar "param")))))
(DTypeSig false "wExpr" (TyFun (TyCon "Writer") (TyFun (TyCon "CExpr") (TyCon "Unit"))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CVar" (PVar "name") (PVar "addr"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wAddr") (EVar "w")) (EVar "addr")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CApp" (PVar "f") (PVar "args") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "wCallSite") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isRec"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wArm")) (EVar "w")) (EVar "arms")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wArm")) (EVar "w")) (EVar "arms"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "tree")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "cond"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "yes"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "no")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "op"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "l"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "op"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CTuple" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CList" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "record") (PVar "ordinal"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 14)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "record"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "ordinal")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 15)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 16)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "con"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CArray" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 17)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 18)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 19)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CBlock" (PVar "stmts"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 20)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStmt")) (EVar "w")) (EVar "stmts")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 21)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEvidence") (EVar "w")) (EVar "ev")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CDict" (PVar "name") (PVar "routes"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 22)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "routes")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CStatic" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 23)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig true "wEvidence" (TyFun (TyCon "Writer") (TyFun (TyCon "MethodEvidence") (TyCon "Unit"))))
(DFunDef false "wEvidence" ((PVar "w") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "dispatch") (PVar "prereqs") (PVar "context"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wRoute") (EVar "w")) (EVar "dispatch"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "prereqs"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "context")))))
(DTypeSig false "wCallSite" (TyFun (TyCon "Writer") (TyFun (TyCon "CallSite") (TyCon "Unit"))))
(DFunDef false "wCallSite" ((PVar "w") (PCon "CallSite" (PVar "mode") (PVar "isTail") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wCallMode") (EVar "w")) (EVar "mode"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isTail"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DTypeSig false "wCallMode" (TyFun (TyCon "Writer") (TyFun (TyCon "CallMode") (TyCon "Unit"))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallExact")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallPartial" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallOver" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallDynamic")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DTypeSig false "wField" (TyFun (TyCon "Writer") (TyFun (TyCon "CField") (TyCon "Unit"))))
(DFunDef false "wField" ((PVar "w") (PCon "CField" (PVar "label") (PVar "ordinal") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "ordinal"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig false "wArm" (TyFun (TyCon "Writer") (TyFun (TyCon "CArm") (TyCon "Unit"))))
(DFunDef false "wArm" ((PVar "w") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wGuard")) (EVar "w")) (EVar "guards"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wArm" ((PVar "w") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wGuard")) (EVar "w")) (EVar "guards"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "owner")))))
(DTypeSig false "wGuard" (TyFun (TyCon "Writer") (TyFun (TyCon "CGuard") (TyCon "Unit"))))
(DFunDef false "wGuard" ((PVar "w") (PCon "CGBool" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wGuard" ((PVar "w") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig false "wTree" (TyFun (TyCon "Writer") (TyFun (TyCon "CTree") (TyCon "Unit"))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTFail" (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wFailSite") (EVar "w")) (EVar "site")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTLeaf" (PVar "arm"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arm")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTGuard" (PVar "arm") (PVar "onFail"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arm"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "onFail")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBranch")) (EVar "w")) (EVar "branches"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "fallback")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTDrop" (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "rest")))))
(DTypeSig false "wFailSite" (TyFun (TyCon "Writer") (TyFun (TyCon "FailSite") (TyCon "Unit"))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "NoArm" (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "LetRefuted" (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "VariantMiss" (PVar "loc") (PVar "con"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "con")))))
(DTypeSig false "wBranch" (TyFun (TyCon "Writer") (TyFun (TyCon "CTBranch") (TyCon "Unit"))))
(DFunDef false "wBranch" ((PVar "w") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "tree")))))
(DTypeSig false "wHead" (TyFun (TyCon "Writer") (TyFun (TyCon "CHead") (TyCon "Unit"))))
(DFunDef false "wHead" ((PVar "w") (PCon "HCon" (PVar "name") (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HTuple" (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HCons")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wHead" ((PVar "w") (PCon "HNil")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wHead" ((PVar "w") (PCon "HUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wHead" ((PVar "w") (PCon "HLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DTypeSig false "wStmt" (TyFun (TyCon "Writer") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSExpr" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isRec"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSAssign" (PVar "name") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig true "wBind" (TyFun (TyCon "Writer") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "wBind" ((PVar "w") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wClause")) (EVar "w")) (EVar "clauses"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid")))))
(DTypeSig false "wClause" (TyFun (TyCon "Writer") (TyFun (TyCon "CClause") (TyCon "Unit"))))
(DFunDef false "wClause" ((PVar "w") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DTypeSig true "wEntry" (TyFun (TyCon "Writer") (TyFun (TyCon "CImplEntry") (TyCon "Unit"))))
(DFunDef false "wEntry" ((PVar "w") (PCon "CImplEntry" (PVar "method") (PVar "score") (PVar "arity") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "score"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wImplBody") (EVar "w")) (EVar "body")))))
(DTypeSig false "wImplBody" (TyFun (TyCon "Writer") (TyFun (TyCon "CImplBody") (TyCon "Unit"))))
(DFunDef false "wImplBody" ((PVar "w") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wImplSym") (EVar "w")) (EVar "sym"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "positions"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wImplBody" ((PVar "w") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wImplSym") (EVar "w")) (EVar "sym"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "positions"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DTypeSig false "wImplSym" (TyFun (TyCon "Writer") (TyFun (TyCon "ImplSym") (TyCon "Unit"))))
(DFunDef false "wImplSym" ((PVar "w") (PCon "ImplSym" (PVar "tag") (PVar "iface") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key")))))
(DData Abstract "Reader" () ((variant "Reader" (ConPos (TyCon "ByteBlock") (TyCon "String") (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyCon "String"))) (TyCon "RoutesRead")))) ())
(DTypeSig true "refuse" (TyFun (TyCon "Reader") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "refuse" ((PCon "Reader" PWild PWild (PVar "len") (PVar "pos") (PVar "tokens") (PVar "err") PWild PWild) (PVar "what") (PVar "placeholder")) (EBlock (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "err")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " at token "))) (EApp (EVar "$core.display") (EUnOp "!" (EVar "tokens")))) (ELit (LString " (byte "))) (EApp (EVar "$core.display") (EUnOp "!" (EVar "pos")))) (ELit (LString ")"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "len")))) (ELit LUnit))) (DoExpr (EVar "placeholder"))))
(DTypeSig false "byteAt" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "byteAt" ((PCon "Reader" (PVar "bytes") PWild (PVar "len") PWild PWild PWild PWild PWild) (PVar "p")) (EIf (EBinOp "<" (EVar "p") (EVar "len")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "bytes")) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "isTokenEnd" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isTokenEnd" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 32))) (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "isDigit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))))
(DTypeSig true "rInt" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "rInt" ((PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "start") (EUnOp "!" (EVar "pos"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "start")) (ELit (LInt 32))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "truncated text or a missing separator"))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "neg") (EBinOp "==" (EApp (EApp (EVar "byteAt") (EVar "r")) (EBinOp "+" (EVar "start") (ELit (LInt 1)))) (ELit (LInt 45)))) (DoLet false false (PVar "first") (EIf (EVar "neg") (EBinOp "+" (EVar "start") (ELit (LInt 2))) (EBinOp "+" (EVar "start") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isDigit") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "first")))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "expected an integer"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "rDigits") (EVar "r")) (EVar "first")) (ELit (LInt 0))) (EVar "neg")))))))))
(DTypeSig false "rDigits" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "rDigits" ((PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") (PVar "tokens") PWild PWild PWild)) (PVar "p") (PVar "acc") (PVar "neg")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "p"))) (DoExpr (EIf (EApp (EVar "isDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp "&&" (EBinOp "==" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp ">" (EVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "intMinBound") (ELit (LInt 10))))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "integer out of range"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "rDigits") (EVar "r")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "d"))) (EVar "neg"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "neg")) (EBinOp "==" (EVar "acc") (EVar "intMinBound"))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "integer out of range"))) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokens")) (EBinOp "+" (EUnOp "!" (EVar "tokens")) (ELit (LInt 1))))) (DoExpr (EIf (EVar "neg") (EVar "acc") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))
(DTypeSig false "readHeader" (TyFun (TyCon "String") (TyFun (TyCon "Reader") (TyCon "Unit"))))
(DFunDef false "readHeader" ((PVar "tag") (PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") (PVar "tokens") PWild (PVar "strings") PWild))) (EBlock (DoLet false false (PVar "magic") (EApp (EVar "byteBlockFromString") (EVar "tag"))) (DoLet false false (PVar "after") (EApp (EVar "byteBlockLength") (EVar "magic"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "matchesAt") (EVar "r")) (EVar "magic")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EVar "isTokenEnd") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "after"))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString "not an ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " text")))) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "after"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokens")) (ELit (LInt 1)))) (DoLet false false (PVar "count") (EApp (EVar "rLength") (EVar "r"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "strings")) (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "rStrings") (EVar "r")) (EVar "count")) (EListLit))))))))))
(DTypeSig false "matchesAt" (TyFun (TyCon "Reader") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "r") (PVar "magic") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "magic"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "i")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "magic"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "rLength" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "rLength" ((PAs "r" (PCon "Reader" PWild PWild (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EBinOp "/" (EBinOp "-" (EVar "len") (EUnOp "!" (EVar "pos"))) (ELit (LInt 2))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "impossible length"))) (ELit (LInt 0))) (EVar "n")))))
(DTypeSig false "rStrings" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rStrings" ((PVar "r") (PVar "n") (PVar "acc")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "reverse") (EVar "acc")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "rTableEntry") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "rStrings") (EVar "r")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "s") (EVar "acc")))))))
(DTypeSig false "rTableEntry" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "rTableEntry" ((PAs "r" (PCon "Reader" PWild (PVar "text") (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "colon") (EUnOp "!" (EVar "pos"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "colon")) (ELit (LInt 58))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "expected `:` after a string length"))) (ELit (LString ""))) (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EBinOp "-" (EVar "len") (EVar "start")))) (EApp (EVar "not") (EApp (EVar "isTokenEnd") (EApp (EApp (EVar "byteAt") (EVar "r")) (EBinOp "+" (EVar "start") (EVar "n")))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad string length"))) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EBinOp "+" (EVar "start") (EVar "n")))) (DoExpr (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EBinOp "+" (EVar "start") (EVar "n"))) (EVar "text")))))))))))
(DTypeSig false "readEnd" (TyFun (TyCon "Reader") (TyCon "Unit")))
(DFunDef false "readEnd" ((PAs "r" (PCon "Reader" PWild PWild (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EIf (EBinOp "/=" (EApp (EVar "rInt") (EVar "r")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "missing end marker"))) (ELit LUnit)) (EIf (EBinOp "/=" (EUnOp "!" (EVar "pos")) (EVar "len")) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "trailing text"))) (ELit LUnit)) (ELit LUnit))))
(DTypeSig true "rStr" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "rStr" ((PAs "r" (PCon "Reader" PWild PWild PWild PWild PWild PWild (PVar "strings") PWild))) (EBlock (DoLet false false (PVar "i") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "strings"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "table")))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "string index out of range"))) (ELit (LString ""))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "table"))))))
(DTypeSig true "rBool" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "rBool" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "False")) (arm (PLit (LInt 1)) () (EVar "True")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Bool"))) (EVar "False")))))
(DTypeSig false "rFloat" (TyFun (TyCon "Reader") (TyCon "Float")))
(DFunDef false "rFloat" ((PVar "r")) (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 0))) (EBinOp ">" (EVar "hi") (ELit (LInt 4294967295)))) (EBinOp "<" (EVar "lo") (ELit (LInt 0)))) (EBinOp ">" (EVar "lo") (ELit (LInt 4294967295)))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Float"))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "bytesToFloat64") (EArrayLit (EBinOp "/" (EVar "hi") (ELit (LInt 16777216))) (EBinOp "%" (EBinOp "/" (EVar "hi") (ELit (LInt 65536))) (ELit (LInt 256))) (EBinOp "%" (EBinOp "/" (EVar "hi") (ELit (LInt 256))) (ELit (LInt 256))) (EBinOp "%" (EVar "hi") (ELit (LInt 256))) (EBinOp "/" (EVar "lo") (ELit (LInt 16777216))) (EBinOp "%" (EBinOp "/" (EVar "lo") (ELit (LInt 65536))) (ELit (LInt 256))) (EBinOp "%" (EBinOp "/" (EVar "lo") (ELit (LInt 256))) (ELit (LInt 256))) (EBinOp "%" (EVar "lo") (ELit (LInt 256))))) (ELit (LInt 0)))))))
(DTypeSig true "rList" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "rList" ((PVar "f") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rLength") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rItems") (EVar "f")) (EVar "r")) (EVar "n")) (EListLit)))))
(DTypeSig false "rItems" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "rItems" ((PVar "f") (PAs "r" (PCon "Reader" PWild PWild PWild PWild PWild (PVar "err") PWild PWild)) (PVar "count") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EBinOp "/=" (EUnOp "!" (EVar "err")) (ELit (LString "")))) (EApp (EVar "reverse") (EVar "acc")) (EBlock (DoLet false false (PVar "x") (EApp (EVar "f") (EVar "r"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc"))))))))) (EApp (EApp (EVar "go") (EVar "count")) (EVar "items"))))
(DTypeSig true "rOpt" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "rOpt" ((PVar "f") (PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "None")) (arm (PLit (LInt 1)) () (EApp (EVar "Some") (EApp (EVar "f") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Option"))) (EVar "None")))))
(DTypeSig true "rLoc" (TyFun (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "rLoc" ((PVar "r")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "line") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "col") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "endLine") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "endCol") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))
(DTypeSig true "rBinderId" (TyFun (TyCon "Reader") (TyCon "BinderId")))
(DFunDef false "rBinderId" ((PVar "r")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "BinderId") (EVar "mid")) (EVar "n")))))
(DTypeSig true "rAddr" (TyFun (TyCon "Reader") (TyCon "Addr")))
(DFunDef false "rAddr" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "frame") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "slot") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "ALocal") (EVar "frame")) (EVar "slot"))))) (arm (PLit (LInt 1)) () (EVar "AGlobal")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Addr tag"))) (EVar "AGlobal")))))
(DTypeSig true "rLit" (TyFun (TyCon "Reader") (TyCon "Lit")))
(DFunDef false "rLit" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "LInt") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "LFloat") (EApp (EVar "rFloat") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LI64") (EVar "hi")) (EVar "lo"))))) (arm (PLit (LInt 4)) () (EApp (EVar "LString") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 5)) () (EApp (EVar "LChar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 6)) () (EApp (EVar "LByte") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 7)) () (EApp (EVar "LBool") (EApp (EVar "rBool") (EVar "r")))) (arm (PLit (LInt 8)) () (EVar "LUnit")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Lit tag"))) (EVar "LUnit")))))
(DTypeSig false "rOrigin" (TyFun (TyCon "Reader") (TyCon "TyConOrigin")))
(DFunDef false "rOrigin" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "OriginUnresolved")) (arm (PLit (LInt 1)) () (EVar "OriginBuiltin")) (arm (PLit (LInt 2)) () (EApp (EVar "OriginModule") (EApp (EVar "rStr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad TyConOrigin tag"))) (EVar "OriginUnresolved")))))
(DTypeSig true "rRoute" (TyFun (TyCon "Reader") (TyCon "Route")))
(DFunDef false "rRoute" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RNone")) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "reqs") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoLet false false (PVar "sups") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EVar "rRoutes") (EVar "r"))) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EVar "sups")))))) (arm (PLit (LInt 2)) () (EApp (EVar "RDict") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "RDictFwd") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "RScalar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rRoute") (EVar "r"))) (DoLet false false (PVar "path") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "RProj") (EVar "inner")) (EVar "path"))))) (arm (PLit (LInt 6)) () (EMatch (EApp (EApp (EVar "readBack") (EApp (EVar "rRoutes") (EVar "r"))) (EApp (EVar "rInt") (EVar "r"))) (arm (PCon "Some" (PVar "route")) () (EVar "route")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Route number"))) (EVar "RNone"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Route tag"))) (EVar "RNone")))))
(DTypeSig false "rRoutes" (TyFun (TyCon "Reader") (TyCon "RoutesRead")))
(DFunDef false "rRoutes" ((PCon "Reader" PWild PWild PWild PWild PWild PWild PWild (PVar "routes"))) (EVar "routes"))
(DTypeSig false "rPat" (TyFun (TyCon "Reader") (TyCon "Pat")))
(DFunDef false "rPat" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "loc")) (EVar "bid"))))) (arm (PLit (LInt 1)) () (EVar "PWild")) (arm (PLit (LInt 2)) () (EApp (EVar "PLit") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "origin")) (EVar "ps"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "t") (EApp (EVar "rPat") (EVar "r"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "h")) (EVar "t"))))) (arm (PLit (LInt 5)) () (EApp (EVar "PTuple") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 6)) () (EApp (EVar "PList") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rPat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "name")) (EVar "loc")) (EVar "bid")) (EVar "inner"))))) (arm (PLit (LInt 8)) () (EApp (EVar "POr") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rRecField")) (EVar "r"))) (DoLet false false (PVar "rest") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "origin")) (EVar "fields")) (EVar "rest"))))) (arm (PLit (LInt 11)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "ty") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "PAnn") (EVar "inner")) (EVar "ty"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Pat tag"))) (EVar "PWild")))))
(DTypeSig false "rRecField" (TyFun (TyCon "Reader") (TyCon "RecPatField")))
(DFunDef false "rRecField" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "sub") (EApp (EApp (EVar "rOpt") (EVar "rPat")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "loc")) (EVar "bid")) (EVar "sub")))))
(DTypeSig false "rTy" (TyFun (TyCon "Reader") (TyCon "Ty")))
(DFunDef false "rTy" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoExpr (ERecordCreate "TyCon" ((fa "tyConName" (EVar "name")) (fa "tyConLoc" (EVar "loc")) (fa "tyConOrigin" (EVar "origin"))))))) (arm (PLit (LInt 1)) () (EApp (EVar "TyVar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "f") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "a") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b"))))) (arm (PLit (LInt 4)) () (EApp (EVar "TyTuple") (EApp (EApp (EVar "rList") (EVar "rTy")) (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "rList") (EVar "rEffAtom")) (EVar "r"))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms")) (EVar "vars")) (EVar "inner"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "constraints") (EApp (EApp (EVar "rList") (EVar "rConstraint")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyConstrained") (EVar "constraints")) (EVar "inner"))))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "domain") (EApp (EApp (EVar "rOpt") (EVar "rEffAtom")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EVar "inner")) (EVar "domain"))))) (arm (PLit (LInt 8)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "terms") (EApp (EApp (EVar "rList") (EVar "rEffParam")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyQual") (EVar "inner")) (EVar "terms")) (EVar "loc"))))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "rList") (EVar "rEffAtom")) (EVar "r"))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms")) (EVar "vars")) (EVar "loc"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "terms") (EApp (EApp (EVar "rList") (EVar "rEffParam")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyAuth") (EVar "terms")) (EVar "loc"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Ty tag"))) (EApp (EVar "TyVar") (ELit (LString "")))))))
(DTypeSig false "rConstraint" (TyFun (TyCon "Reader") (TyCon "Constraint")))
(DFunDef false "rConstraint" ((PVar "r")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "rList") (EVar "rTy")) (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "head")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EVar "origin")) (fa "constraintLoc" (EVar "loc")))))))
(DTypeSig false "rEffAtom" (TyFun (TyCon "Reader") (TyCon "EffAtomTy")))
(DFunDef false "rEffAtom" ((PVar "r")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "param") (EApp (EVar "rEffParam") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoLet false false (PVar "isPattern") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "label")) (fa "eatOrigin" (EVar "origin")) (fa "eatParam" (EVar "param")) (fa "eatLoc" (EVar "loc")) (fa "eatPattern" (EVar "isPattern")))))))
(DTypeSig false "rEffParam" (TyFun (TyCon "Reader") (TyCon "EffParamTy")))
(DFunDef false "rEffParam" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "EPTop")) (arm (PLit (LInt 1)) () (EApp (EVar "EPLit") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "EPName") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "EPSet") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "EPProduct") (EApp (EApp (EVar "rList") (EVar "rEffField")) (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "EPIn") (EVar "label")) (EVar "origin")) (EApp (EVar "rStr") (EVar "r")))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "isPattern") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "label")) (EVar "origin")) (EVar "isPattern")) (EApp (EVar "rTy") (EVar "r")))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad EffParamTy tag"))) (EVar "EPTop")))))
(DTypeSig false "rEffField" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))
(DFunDef false "rEffField" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "param") (EApp (EVar "rEffParam") (EVar "r"))) (DoExpr (ETuple (EVar "name") (EVar "param")))))
(DTypeSig false "rExpr" (TyFun (TyCon "Reader") (TyCon "CExpr")))
(DFunDef false "rExpr" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CLit") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "addr") (EApp (EVar "rAddr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "f") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rCallSite") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "site"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats")) (EVar "body"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "isRec") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "rhs") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EVar "rhs")) (EVar "body"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "scrut") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "arms") (EApp (EApp (EVar "rList") (EVar "rArm")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut")) (EVar "arms"))))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "scrut") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "arms") (EApp (EApp (EVar "rList") (EVar "rArm")) (EVar "r"))) (DoLet false false (PVar "tree") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EVar "tree"))))) (arm (PLit (LInt 8)) () (EBlock (DoLet false false (PVar "cond") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "yes") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "no") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes")) (EVar "no"))))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "op") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "left") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "right") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "left")) (EVar "right")) (EVar "tag")) (EVar "site"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "op") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "x") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "site"))))) (arm (PLit (LInt 11)) () (EApp (EVar "CTuple") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 12)) () (EApp (EVar "CList") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 13)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))))) (arm (PLit (LInt 14)) () (EBlock (DoLet false false (PVar "x") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "record") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ordinal") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "x")) (EVar "label")) (EVar "record")) (EVar "ordinal"))))) (arm (PLit (LInt 15)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "base") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))))) (arm (PLit (LInt 16)) () (EBlock (DoLet false false (PVar "con") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "base") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))))) (arm (PLit (LInt 17)) () (EApp (EVar "CArray") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 18)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 19)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 20)) () (EApp (EVar "CBlock") (EApp (EApp (EVar "rList") (EVar "rStmt")) (EVar "r")))) (arm (PLit (LInt 21)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ev") (EApp (EVar "rEvidence") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))))) (arm (PLit (LInt 22)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "routes") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))))) (arm (PLit (LInt 23)) () (EApp (EVar "CStatic") (EApp (EVar "rExpr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CExpr tag"))) (EApp (EVar "CLit") (EVar "LUnit"))))))
(DTypeSig true "rEvidence" (TyFun (TyCon "Reader") (TyCon "MethodEvidence")))
(DFunDef false "rEvidence" ((PVar "r")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "dispatch") (EApp (EVar "rRoute") (EVar "r"))) (DoLet false false (PVar "prereqs") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (ERecordCreate "MethodEvidence" ((fa "meIface" (EVar "iface")) (fa "meArity" (EVar "arity")) (fa "meDispatch" (EVar "dispatch")) (fa "mePrereqs" (EVar "prereqs")) (fa "meContext" (EVar "context")))))))
(DTypeSig false "rCallSite" (TyFun (TyCon "Reader") (TyCon "CallSite")))
(DFunDef false "rCallSite" ((PVar "r")) (EBlock (DoLet false false (PVar "mode") (EApp (EVar "rCallMode") (EVar "r"))) (DoLet false false (PVar "isTail") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "isTail")) (EVar "loc")))))
(DTypeSig false "rCallMode" (TyFun (TyCon "Reader") (TyCon "CallMode")))
(DFunDef false "rCallMode" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "CallExact")) (arm (PLit (LInt 1)) () (EApp (EVar "CallPartial") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "CallOver") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 3)) () (EVar "CallDynamic")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CallMode tag"))) (EVar "CallDynamic")))))
(DTypeSig false "rField" (TyFun (TyCon "Reader") (TyCon "CField")))
(DFunDef false "rField" ((PVar "r")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ordinal") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ordinal")) (EVar "e")))))
(DTypeSig false "rArm" (TyFun (TyCon "Reader") (TyCon "CArm")))
(DFunDef false "rArm" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "guards") (EApp (EApp (EVar "rList") (EVar "rGuard")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "guards") (EApp (EApp (EVar "rList") (EVar "rGuard")) (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EVar "owner"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CArm tag"))) (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rGuard" (TyFun (TyCon "Reader") (TyCon "CGuard")))
(DFunDef false "rGuard" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CGBool") (EApp (EVar "rExpr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat")) (EVar "e"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CGuard tag"))) (EApp (EVar "CGBool") (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rTree" (TyFun (TyCon "Reader") (TyCon "CTree")))
(DFunDef false "rTree" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CTFail") (EApp (EVar "rFailSite") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "CTLeaf") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "arm") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "onFail") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTGuard") (EVar "arm")) (EVar "onFail"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "branches") (EApp (EApp (EVar "rList") (EVar "rBranch")) (EVar "r"))) (DoLet false false (PVar "fallback") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EVar "branches")) (EVar "fallback"))))) (arm (PLit (LInt 4)) () (EApp (EVar "CTDrop") (EApp (EVar "rTree") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CTree tag"))) (EApp (EVar "CTLeaf") (ELit (LInt 0)))))))
(DTypeSig false "rFailSite" (TyFun (TyCon "Reader") (TyCon "FailSite")))
(DFunDef false "rFailSite" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "NoArm") (EApp (EVar "rLoc") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "LetRefuted") (EApp (EVar "rLoc") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "con") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "VariantMiss") (EVar "loc")) (EVar "con"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad FailSite tag"))) (EApp (EVar "NoArm") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTypeSig false "rBranch" (TyFun (TyCon "Reader") (TyCon "CTBranch")))
(DFunDef false "rBranch" ((PVar "r")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "tree") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTBranch") (EVar "head")) (EVar "tree")))))
(DTypeSig false "rHead" (TyFun (TyCon "Reader") (TyCon "CHead")))
(DFunDef false "rHead" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HCon") (EVar "name")) (EVar "arity"))))) (arm (PLit (LInt 1)) () (EApp (EVar "HTuple") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EVar "HCons")) (arm (PLit (LInt 3)) () (EVar "HNil")) (arm (PLit (LInt 4)) () (EVar "HUnit")) (arm (PLit (LInt 5)) () (EApp (EVar "HLit") (EApp (EVar "rLit") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CHead tag"))) (EVar "HUnit")))))
(DTypeSig false "rStmt" (TyFun (TyCon "Reader") (TyCon "CStmt")))
(DFunDef false "rStmt" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CSExpr") (EApp (EVar "rExpr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "isRec") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EVar "e"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CSAssign") (EVar "name")) (EVar "e"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CStmt tag"))) (EApp (EVar "CSExpr") (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig true "rBind" (TyFun (TyCon "Reader") (TyCon "CBind")))
(DFunDef false "rBind" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "clauses") (EApp (EApp (EVar "rList") (EVar "rClause")) (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses")) (EVar "site")) (EVar "bid")))))
(DTypeSig false "rClause" (TyFun (TyCon "Reader") (TyCon "CClause")))
(DFunDef false "rClause" ((PVar "r")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))
(DTypeSig true "rEntry" (TyFun (TyCon "Reader") (TyCon "CImplEntry")))
(DFunDef false "rEntry" ((PVar "r")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "score") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rImplBody") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "score")) (EVar "arity")) (EVar "body")))))
(DTypeSig false "rImplBody" (TyFun (TyCon "Reader") (TyCon "CImplBody")))
(DFunDef false "rImplBody" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "sym") (EApp (EVar "rImplSym") (EVar "r"))) (DoLet false false (PVar "positions") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EVar "body"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "sym") (EApp (EVar "rImplSym") (EVar "r"))) (DoLet false false (PVar "positions") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CImplBody tag"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "ImplSym") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")))) (EListLit)) (EListLit)) (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rImplSym" (TyFun (TyCon "Reader") (TyCon "ImplSym")))
(DFunDef false "rImplSym" ((PVar "r")) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ImplSym") (EVar "tag")) (EVar "iface")) (EVar "key")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "RoutesWritten" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false) (mem "RoutesRead" false) (mem "routesRead" false) (mem "readBack" false) (mem "noteRead" false))))
(DUse false (UseAlias ("byte_builder") "BB"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8Lossy" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "Ty" true) (mem "Constraint" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "Route" true) (mem "BinderId" true) (mem "Addr" true) (mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CallMode" true) (mem "CallSite" true) (mem "CField" true) (mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "FailSite" true) (mem "CTBranch" true) (mem "CHead" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true))))
(DTypeSig true "encodeBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "String"))))
(DFunDef false "encodeBodies" ((PVar "binds") (PVar "entries")) (EApp (EApp (EVar "encodeStream") (ELit (LString "mdkcore1"))) (EApp (EApp (EVar "writeBodies") (EVar "binds")) (EVar "entries"))))
(DTypeSig false "writeBodies" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "Writer") (TyCon "Unit")))))
(DFunDef false "writeBodies" ((PVar "binds") (PVar "entries") (PVar "w")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEntry")) (EVar "w")) (EVar "entries")))))
(DTypeSig true "decodeBodies" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "decodeBodies" ((PVar "text")) (EApp (EApp (EApp (EVar "decodeStream") (ELit (LString "mdkcore1"))) (EVar "readBodies")) (EVar "text")))
(DTypeSig false "readBodies" (TyFun (TyCon "Reader") (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "readBodies" ((PVar "r")) (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "rList") (EVar "rEntry")) (EVar "r"))) (DoExpr (ETuple (EVar "binds") (EVar "entries")))))
(DTypeSig true "encodeStream" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Writer") (TyCon "Unit")) (TyCon "String"))))
(DFunDef false "encodeStream" ((PVar "tag") (PVar "body")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EApp (EApp (EApp (EVar "Writer") (EApp (EVar "BB.new") (ELit LUnit))) (EApp (EVar "new") (ELit LUnit))) (EApp (EVar "Ref") (EListLit))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "routesWritten") (ELit LUnit)))) (DoExpr (EApp (EVar "body") (EVar "w"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "withTable") (EVar "tag")) (EVar "w")))))
(DTypeSig true "decodeStream" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "decodeStream" ((PVar "tag") (PVar "body") (PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "byteBlockFromString") (EVar "text"))) (DoLet false false (PVar "len") (EApp (EVar "byteBlockLength") (EVar "bytes"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Reader") (EVar "bytes")) (EVar "text")) (EVar "len")) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Ref") (ELit (LString "")))) (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (ELit (LInt 0))) (ELit (LString ""))))) (EApp (EVar "routesRead") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "readHeader") (EVar "tag")) (EVar "r"))) (DoLet false false (PVar "value") (EApp (EVar "body") (EVar "r"))) (DoExpr (EApp (EVar "readEnd") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Reader" PWild PWild PWild PWild PWild (PVar "err") PWild PWild) () (EIf (EBinOp "==" (EUnOp "!" (EVar "err")) (ELit (LString ""))) (EApp (EVar "Ok") (EVar "value")) (EApp (EVar "Err") (EUnOp "!" (EVar "err")))))))))
(DData Abstract "Writer" () ((variant "Writer" (ConPos (TyCon "BB.Builder") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "RoutesWritten")))) ())
(DTypeSig false "emitByte" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitByte" ((PVar "b") (PVar "c")) (EApp (EApp (EVar "BB.emitU8") (EApp (EVar "U8.truncate") (EVar "c"))) (EVar "b")))
(DTypeSig false "emitText" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitText" ((PVar "b") (PVar "s")) (EApp (EApp (EVar "BB.emitBytes") (EApp (EVar "encodeUtf8") (EVar "s"))) (EVar "b")))
(DTypeSig false "emitDigits" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitDigits" ((PVar "b") (PVar "n")) (EBlock (DoExpr (EIf (EBinOp "<=" (EVar "n") (EUnOp "-" (ELit (LInt 10)))) (EApp (EApp (EVar "emitDigits") (EVar "b")) (EBinOp "/" (EVar "n") (ELit (LInt 10)))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (EBinOp "-" (ELit (LInt 48)) (EBinOp "%" (EVar "n") (ELit (LInt 10))))))))
(DTypeSig false "emitDecimal" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitDecimal" ((PVar "b") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 45)))) (DoExpr (EApp (EApp (EVar "emitDigits") (EVar "b")) (EVar "n")))) (EApp (EApp (EVar "emitDigits") (EVar "b")) (EBinOp "-" (ELit (LInt 0)) (EVar "n")))))
(DTypeSig false "emitToken" (TyFun (TyCon "BB.Builder") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "emitToken" ((PVar "b") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 32)))) (DoExpr (EApp (EApp (EVar "emitDecimal") (EVar "b")) (EVar "n")))))
(DTypeSig false "withTable" (TyFun (TyCon "String") (TyFun (TyCon "Writer") (TyCon "String"))))
(DFunDef false "withTable" ((PVar "tag") (PCon "Writer" (PVar "body") PWild (PVar "strings") (PVar "count") PWild)) (EBlock (DoLet false false (PVar "head") (EApp (EVar "BB.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "emitText") (EVar "head")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "emitToken") (EVar "head")) (EUnOp "!" (EDictApp "count")))) (DoExpr (EApp (EApp (EVar "emitEntries") (EVar "head")) (EApp (EVar "reverse") (EUnOp "!" (EVar "strings"))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "BB.buildBytes") (EVar "head"))) (EApp (EVar "decodeUtf8Lossy") (EApp (EVar "BB.buildBytes") (EVar "body"))))))))
(DTypeSig false "emitEntries" (TyFun (TyCon "BB.Builder") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "emitEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitEntries" ((PVar "b") (PCons (PVar "s") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "emitToken") (EVar "b")) (EApp (EVar "stringByteLength") (EVar "s")))) (DoExpr (EApp (EApp (EVar "emitByte") (EVar "b")) (ELit (LInt 58)))) (DoExpr (EApp (EApp (EVar "emitText") (EVar "b")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "emitEntries") (EVar "b")) (EVar "rest")))))
(DTypeSig true "wInt" (TyFun (TyCon "Writer") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "wInt" ((PCon "Writer" (PVar "body") PWild PWild PWild PWild) (PVar "n")) (EApp (EApp (EVar "emitToken") (EVar "body")) (EVar "n")))
(DTypeSig true "wStr" (TyFun (TyCon "Writer") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "wStr" ((PVar "w") (PVar "s")) (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "intern") (EVar "w")) (EVar "s"))))
(DTypeSig false "intern" (TyFun (TyCon "Writer") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "intern" ((PCon "Writer" PWild (PVar "index") (PVar "strings") (PVar "count") PWild) (PVar "s")) (EMatch (EApp (EApp (EVar "get") (EVar "s")) (EMethodRef "index")) (arm (PCon "Some" (PVar "i")) () (EVar "i")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "i") (EUnOp "!" (EDictApp "count"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "s")) (EVar "i")) (EMethodRef "index"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "strings")) (EBinOp "::" (EVar "s") (EUnOp "!" (EVar "strings"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EVar "i"))))))
(DTypeSig true "wBool" (TyFun (TyCon "Writer") (TyFun (TyCon "Bool") (TyCon "Unit"))))
(DFunDef false "wBool" ((PVar "w") (PVar "b")) (EApp (EApp (EVar "wInt") (EVar "w")) (EIf (EVar "b") (ELit (LInt 1)) (ELit (LInt 0)))))
(DTypeSig false "wFloat" (TyFun (TyCon "Writer") (TyFun (TyCon "Float") (TyCon "Unit"))))
(DFunDef false "wFloat" ((PVar "w") (PVar "f")) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "word32At") (EVar "bs")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EApp (EVar "word32At") (EVar "bs")) (ELit (LInt 4)))))))
(DTypeSig false "word32At" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "word32At" ((PVar "bs") (PVar "i")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")) (ELit (LInt 16777216))) (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bs")) (ELit (LInt 65536)))) (EBinOp "*" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "bs")) (ELit (LInt 256)))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "bs"))))
(DTypeSig true "wList" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wList" ((PVar "f") (PVar "w") (PVar "xs")) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EApp (EMethodRef "length") (EVar "xs")))) (DoExpr (EApp (EApp (EApp (EVar "wEach") (EVar "f")) (EVar "w")) (EVar "xs")))))
(DTypeSig false "wEach" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wEach" ((PVar "f") (PVar "w") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig true "wOpt" (TyFun (TyFun (TyCon "Writer") (TyFun (TyVar "a") (TyCon "Unit"))) (TyFun (TyCon "Writer") (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "wOpt" (PWild (PVar "w") (PCon "None")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wOpt" ((PVar "f") (PVar "w") (PCon "Some" (PVar "x"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "f") (EVar "w")) (EVar "x")))))
(DTypeSig true "wLoc" (TyFun (TyCon "Writer") (TyFun (TyCon "Loc") (TyCon "Unit"))))
(DFunDef false "wLoc" ((PVar "w") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "file"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "col"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "endLine"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "endCol")))))
(DTypeSig true "wBinderId" (TyFun (TyCon "Writer") (TyFun (TyCon "BinderId") (TyCon "Unit"))))
(DFunDef false "wBinderId" ((PVar "w") (PCon "BinderId" (PVar "mid") (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DTypeSig true "wAddr" (TyFun (TyCon "Writer") (TyFun (TyCon "Addr") (TyCon "Unit"))))
(DFunDef false "wAddr" ((PVar "w") (PCon "ALocal" (PVar "frame") (PVar "slot"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "frame"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "slot")))))
(DFunDef false "wAddr" ((PVar "w") (PCon "AGlobal")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DTypeSig true "wLit" (TyFun (TyCon "Writer") (TyFun (TyCon "Lit") (TyCon "Unit"))))
(DFunDef false "wLit" ((PVar "w") (PCon "LInt" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LFloat" (PVar "f"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wFloat") (EVar "w")) (EVar "f")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LU64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "lo")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LI64" (PVar "hi") (PVar "lo"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "lo")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LString" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LChar" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LByte" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LBool" (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "b")))))
(DFunDef false "wLit" ((PVar "w") (PCon "LUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8))))
(DTypeSig false "wOrigin" (TyFun (TyCon "Writer") (TyFun (TyCon "TyConOrigin") (TyCon "Unit"))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginUnresolved")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginBuiltin")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wOrigin" ((PVar "w") (PCon "OriginModule" (PVar "mid"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "mid")))))
(DTypeSig true "wRoute" (TyFun (TyCon "Writer") (TyFun (TyCon "Route") (TyCon "Unit"))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RNone")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wRoute" ((PAs "w" (PCon "Writer" PWild PWild PWild PWild (PVar "routes"))) (PAs "route" (PCon "RKey" PWild (PVar "key") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "routes")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "number"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "reqs"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "sups"))) (DoExpr (EApp (EApp (EVar "noteWritten") (EVar "routes")) (EVar "route")))))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RDict" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RDictFwd" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RScalar" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wRoute" ((PVar "w") (PCon "RProj" (PVar "inner") (PVar "path"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wRoute") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "path")))))
(DTypeSig false "wPat" (TyFun (TyCon "Writer") (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "wPat" ((PVar "w") (PCon "PVar" (PVar "name") (PVar "loc") (PVar "bid"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PWild")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1))))
(DFunDef false "wPat" ((PVar "w") (PCon "PLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PCon" (PVar "name") (PVar "origin") (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PCons" (PVar "h") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "h"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "t")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PTuple" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PList" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PAs" (PVar "name") (PVar "loc") (PVar "bid") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner")))))
(DFunDef false "wPat" ((PVar "w") (PCon "POr" (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "ps")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PRec" (PVar "name") (PVar "origin") (PVar "fields") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRecField")) (EVar "w")) (EVar "fields"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "rest")))))
(DFunDef false "wPat" ((PVar "w") (PCon "PLoc" PWild (PVar "inner"))) (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner")))
(DFunDef false "wPat" ((PVar "w") (PCon "PAnn" (PVar "inner") (PVar "ty"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "ty")))))
(DTypeSig false "wRecField" (TyFun (TyCon "Writer") (TyFun (TyCon "RecPatField") (TyCon "Unit"))))
(DFunDef false "wRecField" ((PVar "w") (PCon "RecPatField" (PVar "name") (PVar "loc") (PVar "bid") (PVar "sub"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wPat")) (EVar "w")) (EMethodRef "sub")))))
(DTypeSig false "wTy" (TyFun (TyCon "Writer") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyCon" (PVar "name") (PVar "loc") (PVar "origin"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyVar" (PVar "name"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyApp" (PVar "f") (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "a")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "b")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyTuple" (PVar "tys"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wTy")) (EVar "w")) (EVar "tys")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyEffect" (PVar "atoms") (PVar "vars") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffAtom")) (EVar "w")) (EVar "atoms"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "vars"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyConstrained" (PVar "constraints") (PVar "inner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wConstraint")) (EVar "w")) (EVar "constraints"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyNamed" (PVar "name") (PVar "inner") (PVar "domain"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wEffAtom")) (EVar "w")) (EVar "domain")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyQual" (PVar "inner") (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffParam")) (EVar "w")) (EVar "terms"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyRow" (PVar "atoms") (PVar "vars") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffAtom")) (EVar "w")) (EVar "atoms"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "vars"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DFunDef false "wTy" ((PVar "w") (PCon "TyAuth" (PVar "terms") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffParam")) (EVar "w")) (EVar "terms"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DTypeSig false "wConstraint" (TyFun (TyCon "Writer") (TyFun (TyCon "Constraint") (TyCon "Unit"))))
(DFunDef false "wConstraint" ((PVar "w") (PCon "Constraint" (PVar "head") (PVar "args") (PVar "origin") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wTy")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc")))))
(DTypeSig false "wEffAtom" (TyFun (TyCon "Writer") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "wEffAtom" ((PVar "w") (PCon "EffAtomTy" (PVar "label") (PVar "origin") (PVar "param") (PVar "loc") (PVar "isPattern"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wEffParam") (EVar "w")) (EVar "param"))) (DoExpr (EApp (EApp (EApp (EVar "wOpt") (EVar "wLoc")) (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isPattern")))))
(DTypeSig false "wEffParam" (TyFun (TyCon "Writer") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPTop")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPLit" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPName" (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPSet" (PVar "ss"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStr")) (EVar "w")) (EVar "ss")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPProduct" (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wEffField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPIn" (PVar "label") (PVar "origin") (PVar "s"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "s")))))
(DFunDef false "wEffParam" ((PVar "w") (PCon "EPArg" (PVar "label") (PVar "origin") (PVar "isPattern") (PVar "arg"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wOrigin") (EVar "w")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isPattern"))) (DoExpr (EApp (EApp (EVar "wTy") (EVar "w")) (EVar "arg")))))
(DTypeSig false "wEffField" (TyFun (TyCon "Writer") (TyFun (TyTuple (TyCon "String") (TyCon "EffParamTy")) (TyCon "Unit"))))
(DFunDef false "wEffField" ((PVar "w") (PTuple (PVar "name") (PVar "param"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEffParam") (EVar "w")) (EVar "param")))))
(DTypeSig false "wExpr" (TyFun (TyCon "Writer") (TyFun (TyCon "CExpr") (TyCon "Unit"))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CVar" (PVar "name") (PVar "addr"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wAddr") (EVar "w")) (EVar "addr")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CApp" (PVar "f") (PVar "args") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "wCallSite") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLet" (PVar "isRec") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isRec"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "rhs"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBind")) (EVar "w")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wArm")) (EVar "w")) (EVar "arms")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wArm")) (EVar "w")) (EVar "arms"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "tree")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "cond"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "yes"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "no")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "op"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "l"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 10)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "op"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CTuple" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 11)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CList" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 12)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 13)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "record") (PVar "ordinal"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 14)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "record"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "ordinal")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 15)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 16)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "con"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wField")) (EVar "w")) (EVar "fields")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CArray" (PVar "es"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 17)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wExpr")) (EVar "w")) (EVar "es")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 18)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 19)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "lo"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "hi"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "inclusive")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CBlock" (PVar "stmts"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 20)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wStmt")) (EVar "w")) (EVar "stmts")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 21)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wEvidence") (EVar "w")) (EVar "ev")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CDict" (PVar "name") (PVar "routes"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 22)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "routes")))))
(DFunDef false "wExpr" ((PVar "w") (PCon "CStatic" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 23)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig true "wEvidence" (TyFun (TyCon "Writer") (TyFun (TyCon "MethodEvidence") (TyCon "Unit"))))
(DFunDef false "wEvidence" ((PVar "w") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "dispatch") (PVar "prereqs") (PVar "context"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wRoute") (EVar "w")) (EVar "dispatch"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "prereqs"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wRoute")) (EVar "w")) (EVar "context")))))
(DTypeSig false "wCallSite" (TyFun (TyCon "Writer") (TyFun (TyCon "CallSite") (TyCon "Unit"))))
(DFunDef false "wCallSite" ((PVar "w") (PCon "CallSite" (PVar "mode") (PVar "isTail") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wCallMode") (EVar "w")) (EVar "mode"))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isTail"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DTypeSig false "wCallMode" (TyFun (TyCon "Writer") (TyFun (TyCon "CallMode") (TyCon "Unit"))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallExact")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallPartial" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallOver" (PVar "n"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "n")))))
(DFunDef false "wCallMode" ((PVar "w") (PCon "CallDynamic")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DTypeSig false "wField" (TyFun (TyCon "Writer") (TyFun (TyCon "CField") (TyCon "Unit"))))
(DFunDef false "wField" ((PVar "w") (PCon "CField" (PVar "label") (PVar "ordinal") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "label"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "ordinal"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig false "wArm" (TyFun (TyCon "Writer") (TyFun (TyCon "CArm") (TyCon "Unit"))))
(DFunDef false "wArm" ((PVar "w") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wGuard")) (EVar "w")) (EVar "guards"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wArm" ((PVar "w") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wGuard")) (EVar "w")) (EVar "guards"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "owner")))))
(DTypeSig false "wGuard" (TyFun (TyCon "Writer") (TyFun (TyCon "CGuard") (TyCon "Unit"))))
(DFunDef false "wGuard" ((PVar "w") (PCon "CGBool" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wGuard" ((PVar "w") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig false "wTree" (TyFun (TyCon "Writer") (TyFun (TyCon "CTree") (TyCon "Unit"))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTFail" (PVar "site"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wFailSite") (EVar "w")) (EVar "site")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTLeaf" (PVar "arm"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arm")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTGuard" (PVar "arm") (PVar "onFail"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arm"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "onFail")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wBranch")) (EVar "w")) (EVar "branches"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "fallback")))))
(DFunDef false "wTree" ((PVar "w") (PCon "CTDrop" (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4)))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "rest")))))
(DTypeSig false "wFailSite" (TyFun (TyCon "Writer") (TyFun (TyCon "FailSite") (TyCon "Unit"))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "NoArm" (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "LetRefuted" (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc")))))
(DFunDef false "wFailSite" ((PVar "w") (PCon "VariantMiss" (PVar "loc") (PVar "con"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "loc"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "con")))))
(DTypeSig false "wBranch" (TyFun (TyCon "Writer") (TyFun (TyCon "CTBranch") (TyCon "Unit"))))
(DFunDef false "wBranch" ((PVar "w") (PCon "CTBranch" (PVar "head") (PVar "tree"))) (EBlock (DoExpr (EApp (EApp (EVar "wHead") (EVar "w")) (EVar "head"))) (DoExpr (EApp (EApp (EVar "wTree") (EVar "w")) (EVar "tree")))))
(DTypeSig false "wHead" (TyFun (TyCon "Writer") (TyFun (TyCon "CHead") (TyCon "Unit"))))
(DFunDef false "wHead" ((PVar "w") (PCon "HCon" (PVar "name") (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HTuple" (PVar "arity"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity")))))
(DFunDef false "wHead" ((PVar "w") (PCon "HCons")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2))))
(DFunDef false "wHead" ((PVar "w") (PCon "HNil")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 3))))
(DFunDef false "wHead" ((PVar "w") (PCon "HUnit")) (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 4))))
(DFunDef false "wHead" ((PVar "w") (PCon "HLit" (PVar "lit"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "wLit") (EVar "w")) (EVar "lit")))))
(DTypeSig false "wStmt" (TyFun (TyCon "Writer") (TyFun (TyCon "CStmt") (TyCon "Unit"))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSExpr" (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSLet" (PVar "isRec") (PVar "pat") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wBool") (EVar "w")) (EVar "isRec"))) (DoExpr (EApp (EApp (EVar "wPat") (EVar "w")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DFunDef false "wStmt" ((PVar "w") (PCon "CSAssign" (PVar "name") (PVar "e"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "e")))))
(DTypeSig true "wBind" (TyFun (TyCon "Writer") (TyFun (TyCon "CBind") (TyCon "Unit"))))
(DFunDef false "wBind" ((PVar "w") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wClause")) (EVar "w")) (EVar "clauses"))) (DoExpr (EApp (EApp (EVar "wLoc") (EVar "w")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "wBinderId") (EVar "w")) (EVar "bid")))))
(DTypeSig false "wClause" (TyFun (TyCon "Writer") (TyFun (TyCon "CClause") (TyCon "Unit"))))
(DFunDef false "wClause" ((PVar "w") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DTypeSig true "wEntry" (TyFun (TyCon "Writer") (TyFun (TyCon "CImplEntry") (TyCon "Unit"))))
(DFunDef false "wEntry" ((PVar "w") (PCon "CImplEntry" (PVar "method") (PVar "score") (PVar "arity") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "method"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "score"))) (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (EVar "arity"))) (DoExpr (EApp (EApp (EVar "wImplBody") (EVar "w")) (EVar "body")))))
(DTypeSig false "wImplBody" (TyFun (TyCon "Writer") (TyFun (TyCon "CImplBody") (TyCon "Unit"))))
(DFunDef false "wImplBody" ((PVar "w") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wImplSym") (EVar "w")) (EVar "sym"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "positions"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DFunDef false "wImplBody" ((PVar "w") (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") (PVar "sym") (PVar "positions") (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "wInt") (EVar "w")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "wImplSym") (EVar "w")) (EVar "sym"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wInt")) (EVar "w")) (EVar "positions"))) (DoExpr (EApp (EApp (EApp (EVar "wList") (EVar "wPat")) (EVar "w")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "wExpr") (EVar "w")) (EVar "body")))))
(DTypeSig false "wImplSym" (TyFun (TyCon "Writer") (TyFun (TyCon "ImplSym") (TyCon "Unit"))))
(DFunDef false "wImplSym" ((PVar "w") (PCon "ImplSym" (PVar "tag") (PVar "iface") (PVar "key"))) (EBlock (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "tag"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "iface"))) (DoExpr (EApp (EApp (EVar "wStr") (EVar "w")) (EVar "key")))))
(DData Abstract "Reader" () ((variant "Reader" (ConPos (TyCon "ByteBlock") (TyCon "String") (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "String")) (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyCon "String"))) (TyCon "RoutesRead")))) ())
(DTypeSig true "refuse" (TyFun (TyCon "Reader") (TyFun (TyCon "String") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "refuse" ((PCon "Reader" PWild PWild (PVar "len") (PVar "pos") (PVar "tokens") (PVar "err") PWild PWild) (PVar "what") (PVar "placeholder")) (EBlock (DoExpr (EIf (EBinOp "==" (EUnOp "!" (EVar "err")) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " at token "))) (EApp (EVar "$core.display") (EUnOp "!" (EVar "tokens")))) (ELit (LString " (byte "))) (EApp (EVar "$core.display") (EUnOp "!" (EVar "pos")))) (ELit (LString ")"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "len")))) (ELit LUnit))) (DoExpr (EVar "placeholder"))))
(DTypeSig false "byteAt" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "byteAt" ((PCon "Reader" (PVar "bytes") PWild (PVar "len") PWild PWild PWild PWild PWild) (PVar "p")) (EIf (EBinOp "<" (EVar "p") (EVar "len")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "p")) (EVar "bytes")) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "isTokenEnd" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isTokenEnd" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LInt 32))) (EBinOp "==" (EVar "c") (EUnOp "-" (ELit (LInt 1))))))
(DTypeSig false "isDigit" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))))
(DTypeSig true "rInt" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "rInt" ((PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "start") (EUnOp "!" (EVar "pos"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "start")) (ELit (LInt 32))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "truncated text or a missing separator"))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "neg") (EBinOp "==" (EApp (EApp (EVar "byteAt") (EVar "r")) (EBinOp "+" (EVar "start") (ELit (LInt 1)))) (ELit (LInt 45)))) (DoLet false false (PVar "first") (EIf (EVar "neg") (EBinOp "+" (EVar "start") (ELit (LInt 2))) (EBinOp "+" (EVar "start") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isDigit") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "first")))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "expected an integer"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "rDigits") (EVar "r")) (EVar "first")) (ELit (LInt 0))) (EVar "neg")))))))))
(DTypeSig false "rDigits" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))
(DFunDef false "rDigits" ((PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") (PVar "tokens") PWild PWild PWild)) (PVar "p") (PVar "acc") (PVar "neg")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "p"))) (DoExpr (EIf (EApp (EVar "isDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp "&&" (EBinOp "==" (EVar "acc") (EBinOp "/" (EVar "intMinBound") (ELit (LInt 10)))) (EBinOp ">" (EVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "intMinBound") (ELit (LInt 10))))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "integer out of range"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "rDigits") (EVar "r")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "d"))) (EVar "neg"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "neg")) (EBinOp "==" (EVar "acc") (EVar "intMinBound"))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "integer out of range"))) (ELit (LInt 0))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokens")) (EBinOp "+" (EUnOp "!" (EVar "tokens")) (ELit (LInt 1))))) (DoExpr (EIf (EVar "neg") (EVar "acc") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))
(DTypeSig false "readHeader" (TyFun (TyCon "String") (TyFun (TyCon "Reader") (TyCon "Unit"))))
(DFunDef false "readHeader" ((PVar "tag") (PAs "r" (PCon "Reader" PWild PWild PWild (PVar "pos") (PVar "tokens") PWild (PVar "strings") PWild))) (EBlock (DoLet false false (PVar "magic") (EApp (EVar "byteBlockFromString") (EVar "tag"))) (DoLet false false (PVar "after") (EApp (EVar "byteBlockLength") (EVar "magic"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "matchesAt") (EVar "r")) (EVar "magic")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EVar "isTokenEnd") (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "after"))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString "not an ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " text")))) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EVar "after"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tokens")) (ELit (LInt 1)))) (DoLet false false (PVar "count") (EApp (EVar "rLength") (EVar "r"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "strings")) (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "rStrings") (EVar "r")) (EDictApp "count")) (EListLit))))))))))
(DTypeSig false "matchesAt" (TyFun (TyCon "Reader") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "r") (PVar "magic") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "magic"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "i")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "magic"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "rLength" (TyFun (TyCon "Reader") (TyCon "Int")))
(DFunDef false "rLength" ((PAs "r" (PCon "Reader" PWild PWild (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EBinOp "/" (EBinOp "-" (EVar "len") (EUnOp "!" (EVar "pos"))) (ELit (LInt 2))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "impossible length"))) (ELit (LInt 0))) (EVar "n")))))
(DTypeSig false "rStrings" (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rStrings" ((PVar "r") (PVar "n") (PVar "acc")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "reverse") (EVar "acc")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "rTableEntry") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "rStrings") (EVar "r")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "s") (EVar "acc")))))))
(DTypeSig false "rTableEntry" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "rTableEntry" ((PAs "r" (PCon "Reader" PWild (PVar "text") (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "colon") (EUnOp "!" (EVar "pos"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "byteAt") (EVar "r")) (EVar "colon")) (ELit (LInt 58))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "expected `:` after a string length"))) (ELit (LString ""))) (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "colon") (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp ">" (EVar "n") (EBinOp "-" (EVar "len") (EVar "start")))) (EApp (EVar "not") (EApp (EVar "isTokenEnd") (EApp (EApp (EVar "byteAt") (EVar "r")) (EBinOp "+" (EVar "start") (EVar "n")))))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad string length"))) (ELit (LString ""))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pos")) (EBinOp "+" (EVar "start") (EVar "n")))) (DoExpr (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EBinOp "+" (EVar "start") (EVar "n"))) (EVar "text")))))))))))
(DTypeSig false "readEnd" (TyFun (TyCon "Reader") (TyCon "Unit")))
(DFunDef false "readEnd" ((PAs "r" (PCon "Reader" PWild PWild (PVar "len") (PVar "pos") PWild PWild PWild PWild))) (EIf (EBinOp "/=" (EApp (EVar "rInt") (EVar "r")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "missing end marker"))) (ELit LUnit)) (EIf (EBinOp "/=" (EUnOp "!" (EVar "pos")) (EVar "len")) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "trailing text"))) (ELit LUnit)) (ELit LUnit))))
(DTypeSig true "rStr" (TyFun (TyCon "Reader") (TyCon "String")))
(DFunDef false "rStr" ((PAs "r" (PCon "Reader" PWild PWild PWild PWild PWild PWild (PVar "strings") PWild))) (EBlock (DoLet false false (PVar "i") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "table") (EUnOp "!" (EVar "strings"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "table")))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "string index out of range"))) (ELit (LString ""))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "table"))))))
(DTypeSig true "rBool" (TyFun (TyCon "Reader") (TyCon "Bool")))
(DFunDef false "rBool" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "False")) (arm (PLit (LInt 1)) () (EVar "True")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Bool"))) (EVar "False")))))
(DTypeSig false "rFloat" (TyFun (TyCon "Reader") (TyCon "Float")))
(DFunDef false "rFloat" ((PVar "r")) (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "hi") (ELit (LInt 0))) (EBinOp ">" (EVar "hi") (ELit (LInt 4294967295)))) (EBinOp "<" (EVar "lo") (ELit (LInt 0)))) (EBinOp ">" (EVar "lo") (ELit (LInt 4294967295)))) (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Float"))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "bytesToFloat64") (EArrayLit (EBinOp "/" (EVar "hi") (ELit (LInt 16777216))) (EBinOp "%" (EBinOp "/" (EVar "hi") (ELit (LInt 65536))) (ELit (LInt 256))) (EBinOp "%" (EBinOp "/" (EVar "hi") (ELit (LInt 256))) (ELit (LInt 256))) (EBinOp "%" (EVar "hi") (ELit (LInt 256))) (EBinOp "/" (EVar "lo") (ELit (LInt 16777216))) (EBinOp "%" (EBinOp "/" (EVar "lo") (ELit (LInt 65536))) (ELit (LInt 256))) (EBinOp "%" (EBinOp "/" (EVar "lo") (ELit (LInt 256))) (ELit (LInt 256))) (EBinOp "%" (EVar "lo") (ELit (LInt 256))))) (ELit (LInt 0)))))))
(DTypeSig true "rList" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "rList" ((PVar "f") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "rLength") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "rItems") (EVar "f")) (EVar "r")) (EVar "n")) (EListLit)))))
(DTypeSig false "rItems" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "rItems" ((PVar "f") (PAs "r" (PCon "Reader" PWild PWild PWild PWild PWild (PVar "err") PWild PWild)) (PVar "count") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EBinOp "/=" (EUnOp "!" (EVar "err")) (ELit (LString "")))) (EApp (EVar "reverse") (EVar "acc")) (EBlock (DoLet false false (PVar "x") (EApp (EVar "f") (EVar "r"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "acc"))))))))) (EApp (EApp (EVar "go") (EDictApp "count")) (EVar "items"))))
(DTypeSig true "rOpt" (TyFun (TyFun (TyCon "Reader") (TyVar "a")) (TyFun (TyCon "Reader") (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "rOpt" ((PVar "f") (PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "None")) (arm (PLit (LInt 1)) () (EApp (EVar "Some") (EApp (EVar "f") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Option"))) (EVar "None")))))
(DTypeSig true "rLoc" (TyFun (TyCon "Reader") (TyCon "Loc")))
(DFunDef false "rLoc" ((PVar "r")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "line") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "col") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "endLine") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "endCol") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")))))
(DTypeSig true "rBinderId" (TyFun (TyCon "Reader") (TyCon "BinderId")))
(DFunDef false "rBinderId" ((PVar "r")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "n") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "BinderId") (EVar "mid")) (EVar "n")))))
(DTypeSig true "rAddr" (TyFun (TyCon "Reader") (TyCon "Addr")))
(DFunDef false "rAddr" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "frame") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "slot") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "ALocal") (EVar "frame")) (EVar "slot"))))) (arm (PLit (LInt 1)) () (EVar "AGlobal")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Addr tag"))) (EVar "AGlobal")))))
(DTypeSig true "rLit" (TyFun (TyCon "Reader") (TyCon "Lit")))
(DFunDef false "rLit" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "LInt") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "LFloat") (EApp (EVar "rFloat") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "hi") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "lo") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "LI64") (EVar "hi")) (EVar "lo"))))) (arm (PLit (LInt 4)) () (EApp (EVar "LString") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 5)) () (EApp (EVar "LChar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 6)) () (EApp (EVar "LByte") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 7)) () (EApp (EVar "LBool") (EApp (EVar "rBool") (EVar "r")))) (arm (PLit (LInt 8)) () (EVar "LUnit")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Lit tag"))) (EVar "LUnit")))))
(DTypeSig false "rOrigin" (TyFun (TyCon "Reader") (TyCon "TyConOrigin")))
(DFunDef false "rOrigin" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "OriginUnresolved")) (arm (PLit (LInt 1)) () (EVar "OriginBuiltin")) (arm (PLit (LInt 2)) () (EApp (EVar "OriginModule") (EApp (EVar "rStr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad TyConOrigin tag"))) (EVar "OriginUnresolved")))))
(DTypeSig true "rRoute" (TyFun (TyCon "Reader") (TyCon "Route")))
(DFunDef false "rRoute" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "RNone")) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "reqs") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoLet false false (PVar "sups") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EVar "rRoutes") (EVar "r"))) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "reqs")) (EVar "sups")))))) (arm (PLit (LInt 2)) () (EApp (EVar "RDict") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "RDictFwd") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "RScalar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rRoute") (EVar "r"))) (DoLet false false (PVar "path") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "RProj") (EVar "inner")) (EVar "path"))))) (arm (PLit (LInt 6)) () (EMatch (EApp (EApp (EVar "readBack") (EApp (EVar "rRoutes") (EVar "r"))) (EApp (EVar "rInt") (EVar "r"))) (arm (PCon "Some" (PVar "route")) () (EVar "route")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Route number"))) (EVar "RNone"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Route tag"))) (EVar "RNone")))))
(DTypeSig false "rRoutes" (TyFun (TyCon "Reader") (TyCon "RoutesRead")))
(DFunDef false "rRoutes" ((PCon "Reader" PWild PWild PWild PWild PWild PWild PWild (PVar "routes"))) (EVar "routes"))
(DTypeSig false "rPat" (TyFun (TyCon "Reader") (TyCon "Pat")))
(DFunDef false "rPat" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "loc")) (EVar "bid"))))) (arm (PLit (LInt 1)) () (EVar "PWild")) (arm (PLit (LInt 2)) () (EApp (EVar "PLit") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "origin")) (EVar "ps"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "h") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "t") (EApp (EVar "rPat") (EVar "r"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "h")) (EVar "t"))))) (arm (PLit (LInt 5)) () (EApp (EVar "PTuple") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 6)) () (EApp (EVar "PList") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rPat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "name")) (EVar "loc")) (EVar "bid")) (EVar "inner"))))) (arm (PLit (LInt 8)) () (EApp (EVar "POr") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r")))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rLit") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rRecField")) (EVar "r"))) (DoLet false false (PVar "rest") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "origin")) (EVar "fields")) (EVar "rest"))))) (arm (PLit (LInt 11)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "ty") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "PAnn") (EVar "inner")) (EVar "ty"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Pat tag"))) (EVar "PWild")))))
(DTypeSig false "rRecField" (TyFun (TyCon "Reader") (TyCon "RecPatField")))
(DFunDef false "rRecField" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoLet false false (PVar "sub") (EApp (EApp (EVar "rOpt") (EVar "rPat")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "name")) (EVar "loc")) (EVar "bid")) (EMethodRef "sub")))))
(DTypeSig false "rTy" (TyFun (TyCon "Reader") (TyCon "Ty")))
(DFunDef false "rTy" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoExpr (ERecordCreate "TyCon" ((fa "tyConName" (EVar "name")) (fa "tyConLoc" (EVar "loc")) (fa "tyConOrigin" (EVar "origin"))))))) (arm (PLit (LInt 1)) () (EApp (EVar "TyVar") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "f") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "a") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyApp") (EVar "f")) (EVar "a"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "b") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b"))))) (arm (PLit (LInt 4)) () (EApp (EVar "TyTuple") (EApp (EApp (EVar "rList") (EVar "rTy")) (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "rList") (EVar "rEffAtom")) (EVar "r"))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms")) (EVar "vars")) (EVar "inner"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "constraints") (EApp (EApp (EVar "rList") (EVar "rConstraint")) (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyConstrained") (EVar "constraints")) (EVar "inner"))))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "domain") (EApp (EApp (EVar "rOpt") (EVar "rEffAtom")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EVar "inner")) (EVar "domain"))))) (arm (PLit (LInt 8)) () (EBlock (DoLet false false (PVar "inner") (EApp (EVar "rTy") (EVar "r"))) (DoLet false false (PVar "terms") (EApp (EApp (EVar "rList") (EVar "rEffParam")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyQual") (EVar "inner")) (EVar "terms")) (EVar "loc"))))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "rList") (EVar "rEffAtom")) (EVar "r"))) (DoLet false false (PVar "vars") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "TyRow") (EVar "atoms")) (EVar "vars")) (EVar "loc"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "terms") (EApp (EApp (EVar "rList") (EVar "rEffParam")) (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "TyAuth") (EVar "terms")) (EVar "loc"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad Ty tag"))) (EApp (EVar "TyVar") (ELit (LString "")))))))
(DTypeSig false "rConstraint" (TyFun (TyCon "Reader") (TyCon "Constraint")))
(DFunDef false "rConstraint" ((PVar "r")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "rList") (EVar "rTy")) (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoExpr (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "head")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EVar "origin")) (fa "constraintLoc" (EVar "loc")))))))
(DTypeSig false "rEffAtom" (TyFun (TyCon "Reader") (TyCon "EffAtomTy")))
(DFunDef false "rEffAtom" ((PVar "r")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "param") (EApp (EVar "rEffParam") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "rOpt") (EVar "rLoc")) (EVar "r"))) (DoLet false false (PVar "isPattern") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (ERecordCreate "EffAtomTy" ((fa "eatLabel" (EVar "label")) (fa "eatOrigin" (EVar "origin")) (fa "eatParam" (EVar "param")) (fa "eatLoc" (EVar "loc")) (fa "eatPattern" (EVar "isPattern")))))))
(DTypeSig false "rEffParam" (TyFun (TyCon "Reader") (TyCon "EffParamTy")))
(DFunDef false "rEffParam" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "EPTop")) (arm (PLit (LInt 1)) () (EApp (EVar "EPLit") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "EPName") (EApp (EVar "rStr") (EVar "r")))) (arm (PLit (LInt 3)) () (EApp (EVar "EPSet") (EApp (EApp (EVar "rList") (EVar "rStr")) (EVar "r")))) (arm (PLit (LInt 4)) () (EApp (EVar "EPProduct") (EApp (EApp (EVar "rList") (EVar "rEffField")) (EVar "r")))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "EPIn") (EVar "label")) (EVar "origin")) (EApp (EVar "rStr") (EVar "r")))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "origin") (EApp (EVar "rOrigin") (EVar "r"))) (DoLet false false (PVar "isPattern") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "EPArg") (EVar "label")) (EVar "origin")) (EVar "isPattern")) (EApp (EVar "rTy") (EVar "r")))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad EffParamTy tag"))) (EVar "EPTop")))))
(DTypeSig false "rEffField" (TyFun (TyCon "Reader") (TyTuple (TyCon "String") (TyCon "EffParamTy"))))
(DFunDef false "rEffField" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "param") (EApp (EVar "rEffParam") (EVar "r"))) (DoExpr (ETuple (EVar "name") (EVar "param")))))
(DTypeSig false "rExpr" (TyFun (TyCon "Reader") (TyCon "CExpr")))
(DFunDef false "rExpr" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CLit") (EApp (EVar "rLit") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "addr") (EApp (EVar "rAddr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "addr"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "f") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rCallSite") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "site"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats")) (EVar "body"))))) (arm (PLit (LInt 4)) () (EBlock (DoLet false false (PVar "isRec") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "rhs") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "isRec")) (EVar "pat")) (EVar "rhs")) (EVar "body"))))) (arm (PLit (LInt 5)) () (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EVar "rList") (EVar "rBind")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body"))))) (arm (PLit (LInt 6)) () (EBlock (DoLet false false (PVar "scrut") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "arms") (EApp (EApp (EVar "rList") (EVar "rArm")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut")) (EVar "arms"))))) (arm (PLit (LInt 7)) () (EBlock (DoLet false false (PVar "scrut") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "arms") (EApp (EApp (EVar "rList") (EVar "rArm")) (EVar "r"))) (DoLet false false (PVar "tree") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EVar "tree"))))) (arm (PLit (LInt 8)) () (EBlock (DoLet false false (PVar "cond") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "yes") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "no") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EVar "yes")) (EVar "no"))))) (arm (PLit (LInt 9)) () (EBlock (DoLet false false (PVar "op") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "left") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "right") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "left")) (EVar "right")) (EVar "tag")) (EVar "site"))))) (arm (PLit (LInt 10)) () (EBlock (DoLet false false (PVar "op") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "x") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "site"))))) (arm (PLit (LInt 11)) () (EApp (EVar "CTuple") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 12)) () (EApp (EVar "CList") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 13)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))))) (arm (PLit (LInt 14)) () (EBlock (DoLet false false (PVar "x") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "record") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ordinal") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "x")) (EVar "label")) (EVar "record")) (EVar "ordinal"))))) (arm (PLit (LInt 15)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "base") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))))) (arm (PLit (LInt 16)) () (EBlock (DoLet false false (PVar "con") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "base") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "fields") (EApp (EApp (EVar "rList") (EVar "rField")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))))) (arm (PLit (LInt 17)) () (EApp (EVar "CArray") (EApp (EApp (EVar "rList") (EVar "rExpr")) (EVar "r")))) (arm (PLit (LInt 18)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 19)) () (EBlock (DoLet false false (PVar "lo") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "hi") (EApp (EVar "rExpr") (EVar "r"))) (DoLet false false (PVar "inclusive") (EApp (EVar "rBool") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo")) (EVar "hi")) (EVar "inclusive"))))) (arm (PLit (LInt 20)) () (EApp (EVar "CBlock") (EApp (EApp (EVar "rList") (EVar "rStmt")) (EVar "r")))) (arm (PLit (LInt 21)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ev") (EApp (EVar "rEvidence") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))))) (arm (PLit (LInt 22)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "routes") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))))) (arm (PLit (LInt 23)) () (EApp (EVar "CStatic") (EApp (EVar "rExpr") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CExpr tag"))) (EApp (EVar "CLit") (EVar "LUnit"))))))
(DTypeSig true "rEvidence" (TyFun (TyCon "Reader") (TyCon "MethodEvidence")))
(DFunDef false "rEvidence" ((PVar "r")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "dispatch") (EApp (EVar "rRoute") (EVar "r"))) (DoLet false false (PVar "prereqs") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoLet false false (PVar "context") (EApp (EApp (EVar "rList") (EVar "rRoute")) (EVar "r"))) (DoExpr (ERecordCreate "MethodEvidence" ((fa "meIface" (EVar "iface")) (fa "meArity" (EVar "arity")) (fa "meDispatch" (EVar "dispatch")) (fa "mePrereqs" (EVar "prereqs")) (fa "meContext" (EVar "context")))))))
(DTypeSig false "rCallSite" (TyFun (TyCon "Reader") (TyCon "CallSite")))
(DFunDef false "rCallSite" ((PVar "r")) (EBlock (DoLet false false (PVar "mode") (EApp (EVar "rCallMode") (EVar "r"))) (DoLet false false (PVar "isTail") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EVar "isTail")) (EVar "loc")))))
(DTypeSig false "rCallMode" (TyFun (TyCon "Reader") (TyCon "CallMode")))
(DFunDef false "rCallMode" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EVar "CallExact")) (arm (PLit (LInt 1)) () (EApp (EVar "CallPartial") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EApp (EVar "CallOver") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 3)) () (EVar "CallDynamic")) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CallMode tag"))) (EVar "CallDynamic")))))
(DTypeSig false "rField" (TyFun (TyCon "Reader") (TyCon "CField")))
(DFunDef false "rField" ((PVar "r")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "ordinal") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EVar "ordinal")) (EVar "e")))))
(DTypeSig false "rArm" (TyFun (TyCon "Reader") (TyCon "CArm")))
(DFunDef false "rArm" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "guards") (EApp (EApp (EVar "rList") (EVar "rGuard")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EVar "body"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "guards") (EApp (EApp (EVar "rList") (EVar "rGuard")) (EVar "r"))) (DoLet false false (PVar "owner") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards")) (EVar "owner"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CArm tag"))) (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rGuard" (TyFun (TyCon "Reader") (TyCon "CGuard")))
(DFunDef false "rGuard" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CGBool") (EApp (EVar "rExpr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat")) (EVar "e"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CGuard tag"))) (EApp (EVar "CGBool") (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rTree" (TyFun (TyCon "Reader") (TyCon "CTree")))
(DFunDef false "rTree" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CTFail") (EApp (EVar "rFailSite") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "CTLeaf") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "arm") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "onFail") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTGuard") (EVar "arm")) (EVar "onFail"))))) (arm (PLit (LInt 3)) () (EBlock (DoLet false false (PVar "branches") (EApp (EApp (EVar "rList") (EVar "rBranch")) (EVar "r"))) (DoLet false false (PVar "fallback") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EVar "branches")) (EVar "fallback"))))) (arm (PLit (LInt 4)) () (EApp (EVar "CTDrop") (EApp (EVar "rTree") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CTree tag"))) (EApp (EVar "CTLeaf") (ELit (LInt 0)))))))
(DTypeSig false "rFailSite" (TyFun (TyCon "Reader") (TyCon "FailSite")))
(DFunDef false "rFailSite" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "NoArm") (EApp (EVar "rLoc") (EVar "r")))) (arm (PLit (LInt 1)) () (EApp (EVar "LetRefuted") (EApp (EVar "rLoc") (EVar "r")))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "loc") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "con") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "VariantMiss") (EVar "loc")) (EVar "con"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad FailSite tag"))) (EApp (EVar "NoArm") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTypeSig false "rBranch" (TyFun (TyCon "Reader") (TyCon "CTBranch")))
(DFunDef false "rBranch" ((PVar "r")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "rHead") (EVar "r"))) (DoLet false false (PVar "tree") (EApp (EVar "rTree") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CTBranch") (EVar "head")) (EVar "tree")))))
(DTypeSig false "rHead" (TyFun (TyCon "Reader") (TyCon "CHead")))
(DFunDef false "rHead" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoExpr (EApp (EApp (EVar "HCon") (EVar "name")) (EVar "arity"))))) (arm (PLit (LInt 1)) () (EApp (EVar "HTuple") (EApp (EVar "rInt") (EVar "r")))) (arm (PLit (LInt 2)) () (EVar "HCons")) (arm (PLit (LInt 3)) () (EVar "HNil")) (arm (PLit (LInt 4)) () (EVar "HUnit")) (arm (PLit (LInt 5)) () (EApp (EVar "HLit") (EApp (EVar "rLit") (EVar "r")))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CHead tag"))) (EVar "HUnit")))))
(DTypeSig false "rStmt" (TyFun (TyCon "Reader") (TyCon "CStmt")))
(DFunDef false "rStmt" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EApp (EVar "CSExpr") (EApp (EVar "rExpr") (EVar "r")))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "isRec") (EApp (EVar "rBool") (EVar "r"))) (DoLet false false (PVar "pat") (EApp (EVar "rPat") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "isRec")) (EVar "pat")) (EVar "e"))))) (arm (PLit (LInt 2)) () (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "e") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CSAssign") (EVar "name")) (EVar "e"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CStmt tag"))) (EApp (EVar "CSExpr") (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig true "rBind" (TyFun (TyCon "Reader") (TyCon "CBind")))
(DFunDef false "rBind" ((PVar "r")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "clauses") (EApp (EApp (EVar "rList") (EVar "rClause")) (EVar "r"))) (DoLet false false (PVar "site") (EApp (EVar "rLoc") (EVar "r"))) (DoLet false false (PVar "bid") (EApp (EVar "rBinderId") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses")) (EVar "site")) (EVar "bid")))))
(DTypeSig false "rClause" (TyFun (TyCon "Reader") (TyCon "CClause")))
(DFunDef false "rClause" ((PVar "r")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))
(DTypeSig true "rEntry" (TyFun (TyCon "Reader") (TyCon "CImplEntry")))
(DFunDef false "rEntry" ((PVar "r")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "score") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "arity") (EApp (EVar "rInt") (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rImplBody") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "method")) (EVar "score")) (EVar "arity")) (EVar "body")))))
(DTypeSig false "rImplBody" (TyFun (TyCon "Reader") (TyCon "CImplBody")))
(DFunDef false "rImplBody" ((PVar "r")) (EMatch (EApp (EVar "rInt") (EVar "r")) (arm (PLit (LInt 0)) () (EBlock (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "sym") (EApp (EVar "rImplSym") (EVar "r"))) (DoLet false false (PVar "positions") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EVar "body"))))) (arm (PLit (LInt 1)) () (EBlock (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "sym") (EApp (EVar "rImplSym") (EVar "r"))) (DoLet false false (PVar "positions") (EApp (EApp (EVar "rList") (EVar "rInt")) (EVar "r"))) (DoLet false false (PVar "pats") (EApp (EApp (EVar "rList") (EVar "rPat")) (EVar "r"))) (DoLet false false (PVar "body") (EApp (EVar "rExpr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "iface")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "positions")) (EVar "pats")) (EVar "body"))))) (arm PWild () (EApp (EApp (EApp (EVar "refuse") (EVar "r")) (ELit (LString "bad CImplBody tag"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "ImplSym") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")))) (EListLit)) (EListLit)) (EApp (EVar "CLit") (EVar "LUnit")))))))
(DTypeSig false "rImplSym" (TyFun (TyCon "Reader") (TyCon "ImplSym")))
(DFunDef false "rImplSym" ((PVar "r")) (EBlock (DoLet false false (PVar "tag") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "iface") (EApp (EVar "rStr") (EVar "r"))) (DoLet false false (PVar "key") (EApp (EVar "rStr") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ImplSym") (EVar "tag")) (EVar "iface")) (EVar "key")))))
