# META
source_lines=904
stages=DESUGAR,MARK
# SOURCE
import types.symbol_origins.{SymbolOrigin(..), CoreSymbolOrigins(..)}
import frontend.route.{instanceRoute}
import types.capability_manifest.{
  EntryKey(..),
  ManifestRequest(..),
  InvocationProtocol(..),
  CapabilityManifest(..),
  FrozenAtom(..),
  FrozenAuthority(..),
  FrozenVariable(..),
}
import types.effect_domain.{Param(..)}
import frontend.ast.{TyConOrigin(..)}
import ir.extern_lower.{externFactIndex}
-- Round-trip deserializer for the Core IR S-expression format produced by
-- core_ir_sexp.mdk.  Parses the output of cprogramToSexp back into a CProgram
-- so the round-trip gate can evaluate it and compare against the original.
--
-- The format is fully-parenthesized S-expressions (the same style sexp.mdk
-- emits for the AST).  Every node is `(Tag fields...)` where fields are
-- sub-sexps or quoted atoms.  Bare (unparenthesized) atoms are: AGlobal,
-- CTFail, HCons, HNil, HUnit, RNone, true, false, LUnit, PWild, CallExact,
-- CallDynamic.

import frontend.ast.{
  noBinderId,
  BinderId(..),
  Lit(..),
  Pat(..),
  RecPatField(..),
  Addr(..),
  Route(..),
  Loc(..),
  noDeclLoc,
}
import ir.extern_types.{ExternDeclFact(..)}
import types.extern_source.{ExternBindingKind(..), ExternProvenance(..)}
import types.runtime_abi_types.{CallableShape(..)}
import support.ordmap.{OrdMap, omEmpty, omLookup, omInsert}
import ir.core_ir.{
  CExpr(..),
  MethodEvidence(..),
  CArm(..),
  CGuard(..),
  CStmt(..),
  CField(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  CImplBody(..),
  ImplSym(..),
  CProgram(..),
  DeclFacts(..),
  EntryFact(..),
  MethodResultFact(..),
  noDeclFacts,
  CallMode(..),
  CallSite(..),
  CTree(..),
  CTBranch(..),
  CHead(..),
  FailSite(..),
  mapProgramBinders,
  withBinderRows,
}
import types.runtime_types.{BinderRow(..), RuntimeType, runtimeTypeFromName}
import map as BM
import support.util.{reverseL}
import support.char.{isHexDigit}
import int as Int

-- ── tokenizer ─────────────────────────────────────────────────────────────────

public export data SToken = TOpen | TClose | TAtom String

tokenize : String -> List SToken
tokenize s = tokFrom (stringToChars s) 0

-- build the slice [start..end) from the char array as a String
buildSlice : Array Char -> Int -> Int -> String
buildSlice cs i end = stringConcat (sliceChars cs i end)

sliceChars : Array Char -> Int -> Int -> List String
sliceChars cs i0 end = go i0
  where
    go i
      | i >= end = []
      | otherwise = charToStr (arrayGetUnsafe i cs) :: go (i + 1)

isSpaceChar : Char -> Bool
isSpaceChar ' ' = True
isSpaceChar '\n' = True
isSpaceChar '\t' = True
isSpaceChar '\r' = True
isSpaceChar _ = False

tokFrom : Array Char -> Int -> List SToken
tokFrom cs i
  | i >= arrayLength cs = []
  | otherwise =
    let c = arrayGetUnsafe i cs
    if c == '(' then
      TOpen :: tokFrom cs (i + 1)
    else if c == ')' then
      TClose :: tokFrom cs (i + 1)
    else if c == '"' then
      tokQuoted cs (i + 1) []
    else if isSpaceChar c then
      tokFrom cs (i + 1)
    else
      tokWord cs i (i + 1)

tokWord : Array Char -> Int -> Int -> List SToken
tokWord cs start i0 = go i0
  where
    go i
      | i >= arrayLength cs = [TAtom (buildSlice cs start i)]
      | otherwise =
        let c = arrayGetUnsafe i cs
        if c == '(' then
          TAtom (buildSlice cs start i) :: TOpen :: tokFrom cs (i + 1)
        else if c == ')' then
          TAtom (buildSlice cs start i) :: TClose :: tokFrom cs (i + 1)
        else if isSpaceChar c then
          TAtom (buildSlice cs start i) :: tokFrom cs (i + 1)
        else
          go (i + 1)

-- tokQuoted: accumulate a quoted string (without the outer quotes, which we
-- add back so unquote can strip them; this preserves the escStr-escaped form).
tokQuoted : Array Char -> Int -> List String -> List SToken
tokQuoted cs i acc
  | i >= arrayLength cs = [TAtom ("\"" ++ stringConcat (reverseL acc) ++ "\"")]
  | otherwise =
    let c = arrayGetUnsafe i cs
    if c == '"' then
      TAtom ("\"" ++ stringConcat (reverseL acc) ++ "\"") :: tokFrom cs (i + 1)
    else if c == '\\' && i + 1 < arrayLength cs then
      let next = arrayGetUnsafe (i + 1) cs
      tokQuoted cs (i + 2) (escPair next :: acc)
    else
      tokQuoted cs (i + 1) (charToStr c :: acc)

escPair : Char -> String
escPair 'n' = "\\n"
escPair 't' = "\\t"
escPair 'r' = "\\r"
escPair '"' = "\\\""
escPair '\\' = "\\\\"
escPair c = "\\" ++ charToStr c

-- ── generic S-expression tree ─────────────────────────────────────────────────

public export data SExp = SAtom String | SList (List SExp)

parseSexp : List SToken -> (SExp, List SToken)
parseSexp (TOpen :: rest) =
  let (children, rest2) = parseList rest
  (SList children, rest2)
parseSexp ((TAtom s) :: rest) = (SAtom s, rest)
parseSexp (TClose :: _) = panic "core_ir_sexp_parse: unexpected ')'"
parseSexp [] = panic "core_ir_sexp_parse: unexpected end of input"

parseList : List SToken -> (List SExp, List SToken)
parseList (TClose :: rest) = ([], rest)
parseList ts =
  let (s, rest) = parseSexp ts
  let (more, rest2) = parseList rest
  (s :: more, rest2)

parseAll : String -> SExp
parseAll s = match parseSexp (tokenize s)
  (sexp, _) => sexp

-- ── string unescaping ─────────────────────────────────────────────────────────
-- The serializer wraps strings with `escStr`, producing `"..."` with backslash
-- escapes.  unquote strips the outer `"..."` and decodes the escapes.

unquote : String -> String
unquote s =
  let cs = stringToChars s
  let n = arrayLength cs
  if n < 2 then s else stringConcat (unqFrom cs 1 (n - 1))

unqFrom : Array Char -> Int -> Int -> List String
unqFrom cs i0 lim = go i0
  where
    go i
      | i >= lim = []
      | otherwise =
        let c = arrayGetUnsafe i cs
        if c == '\\' && i + 1 < lim then match unescBraced cs i lim
          Some (str, j) => str :: go j
          None =>
            let next = arrayGetUnsafe (i + 1) cs
            unescOne next :: go (i + 2)
        else
          charToStr c :: go (i + 1)

-- `\u{H...}` at index i (the backslash): the decoded character and the index after the
-- closing brace.  `None` when malformed (no brace, a non-hex digit, no digits, or not a
-- scalar value), so the caller keeps the plain one-character decoding.
unescBraced : Array Char -> Int -> Int -> Option (String, Int)
unescBraced cs i lim
  | i + 2 < lim
    && arrayGetUnsafe (i + 1) cs == 'u'
    && arrayGetUnsafe (i + 2) cs == '{' =
    let close = hexRunEnd cs (i + 3) lim
    if close > i + 3 && close < lim && arrayGetUnsafe close cs == '}' then do
      code <- Int.parseRadix 16 (buildSlice cs (i + 3) close)
      ch <- charFromCode code
      Some (charToStr ch, close + 1)
    else
      None
  | otherwise = None

-- The index of the first character at or after j that is not a hex digit (lim if none).
hexRunEnd : Array Char -> Int -> Int -> Int
hexRunEnd cs j0 lim = go j0
  where
    go j
      | j >= lim = lim
      | isHexDigit (arrayGetUnsafe j cs) = go (j + 1)
      | otherwise = j

unescOne : Char -> String
unescOne 'n' = "\n"
unescOne 't' = "\t"
unescOne 'r' = "\r"
unescOne '"' = "\""
unescOne '\\' = "\\"
unescOne '0' = "\0"
unescOne c = charToStr c

-- ── typed converters: SExp → Core IR types ───────────────────────────────────

toStr : SExp -> String
toStr (SAtom s) = unquote s
toStr other =
  panic ("core_ir_sexp_parse: expected atom, got list: " ++ sexprToStr other)

toBool : SExp -> Bool
toBool (SAtom "true") = True
toBool (SAtom "false") = False
toBool other = panic ("core_ir_sexp_parse: expected bool: " ++ sexprToStr other)

-- parse a decimal integer (possibly negative) from a string
parseIntStr : String -> Int
parseIntStr s =
  let cs = stringToChars s
  let n = arrayLength cs
  if n == 0 then
    panic "core_ir_sexp_parse: empty int"
  else if arrayGetUnsafe 0 cs == '-' then
    negDigits cs 1 n 0
  else
    0 - negDigits cs 0 n 0

-- The digits of [cs] from [i], negated.  It accumulates downward because the
-- least Int has no positive counterpart.
negDigits : Array Char -> Int -> Int -> Int -> Int
negDigits cs i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = acc
      | otherwise =
        go (i + 1) (acc * 10 - (charCode (arrayGetUnsafe i cs) - charCode '0'))

toInt : SExp -> Int
toInt (SAtom s) = parseIntStr s
toInt other =
  panic ("core_ir_sexp_parse: expected int atom: " ++ sexprToStr other)

toLit : SExp -> Lit
toLit (SList ((SAtom "LInt") :: [n])) = LInt (toInt n)
toLit (SList ((SAtom "LFloat") :: [SAtom f])) = match stringToFloat f
  Some x => LFloat x
  None => panic "core_ir_sexp_parse: bad float"
toLit (SList ((SAtom "LString") :: [s])) = LString (toStr s)
toLit (SList ((SAtom "LChar") :: [c])) = LChar (toStr c)
toLit (SList ((SAtom "LByte") :: [n])) = LByte (toInt n)
toLit (SList ((SAtom "LBool") :: [b])) = LBool (toBool b)
toLit (SAtom "LUnit") = LUnit
toLit (SList ((SAtom "LU64") :: [hi, lo])) = LU64 (toInt hi) (toInt lo)
toLit (SList ((SAtom "LI64") :: [hi, lo])) = LI64 (toInt hi) (toInt lo)
toLit other = panic ("core_ir_sexp_parse: bad Lit: " ++ sexprToStr other)

toRecPatField : SExp -> RecPatField
toRecPatField (SList ((SAtom "rf") :: [f, SAtom "None"])) =
  RecPatField (toStr f) (Loc "" 0 0 0 0) noBinderId None
toRecPatField (SList ((SAtom "rf") :: [f, p])) =
  RecPatField (toStr f) (Loc "" 0 0 0 0) noBinderId (Some (toPat p))
toRecPatField other =
  panic ("core_ir_sexp_parse: bad RecPatField: " ++ sexprToStr other)

toPat : SExp -> Pat
toPat (SList ((SAtom "PVar") :: [n])) =
  PVar (toStr n) (Loc "" 0 0 0 0) noBinderId
toPat (SAtom "PWild") = PWild
toPat (SList ((SAtom "PLit") :: [l])) = PLit (toLit l)
toPat (SList ((SAtom "PCon") :: name :: args)) =
  PCon (toStr name) OriginUnresolved (map toPat args)
toPat (SList ((SAtom "PCons") :: [h, t])) = PCons (toPat h) (toPat t)
toPat (SList ((SAtom "PTuple") :: ps)) = PTuple (map toPat ps)
toPat (SList ((SAtom "PList") :: ps)) = PList (map toPat ps)
toPat (SList ((SAtom "PAs") :: [n, p])) =
  PAs (toStr n) (Loc "" 0 0 0 0) noBinderId (toPat p)
toPat (SList ((SAtom "PRng") :: [lo, hi, incl])) =
  PRng (toLit lo) (toLit hi) (toBool incl)
toPat (SList ((SAtom "PRec") :: [name, SList fields, rest])) =
  PRec (toStr name) OriginUnresolved (map toRecPatField fields) (toBool rest)
toPat (SList ((SAtom "POr") :: ps)) = POr (map toPat ps)
toPat other = panic ("core_ir_sexp_parse: bad Pat: " ++ sexprToStr other)

toAddr : SExp -> Addr
toAddr (SAtom "AGlobal") = AGlobal
toAddr (SList ((SAtom "ALocal") :: [frame, slot])) =
  ALocal (toInt frame) (toInt slot)
toAddr other = panic ("core_ir_sexp_parse: bad Addr: " ++ sexprToStr other)

toRoute : SExp -> Route
toRoute (SAtom "RNone") = RNone
toRoute (SList ((SAtom "RKey") :: [k])) = instanceRoute (toStr k) [] []
toRoute (SList ((SAtom "RDict") :: [d])) = RDict (toStr d)
toRoute (SList ((SAtom "RDictFwd") :: [d])) = RDictFwd (toStr d)
toRoute (SList ((SAtom "RScalar") :: [s])) = RScalar (toStr s)
toRoute (SList ((SAtom "RProj") :: r :: path)) =
  RProj (toRoute r) (map toInt path)
toRoute other = panic ("core_ir_sexp_parse: bad Route: " ++ sexprToStr other)

toCField : SExp -> CField
toCField (SList ((SAtom "cf") :: [name, o, e])) =
  CField (toStr name) (toInt o) (toCExpr e)
toCField other = panic ("core_ir_sexp_parse: bad CField: " ++ sexprToStr other)

toCGuard : SExp -> CGuard
toCGuard (SList ((SAtom "CGBool") :: [e])) = CGBool (toCExpr e)
toCGuard (SList ((SAtom "CGBind") :: [p, e])) = CGBind (toPat p) (toCExpr e)
toCGuard other = panic ("core_ir_sexp_parse: bad CGuard: " ++ sexprToStr other)

toArm : SExp -> CArm
toArm (SList ((SAtom "arm") :: [pat, SList guards, body])) =
  CArm (toPat pat) (map toCGuard guards) (toCExpr body)
toArm (SList ((SAtom "armalt") :: [pat, SList guards, owner])) =
  CArmAlt (toPat pat) (map toCGuard guards) (toInt owner)
toArm other = panic ("core_ir_sexp_parse: bad CArm: " ++ sexprToStr other)

toCStmt : SExp -> CStmt
toCStmt (SList ((SAtom "CSExpr") :: [e])) = CSExpr (toCExpr e)
toCStmt (SList ((SAtom "CSLet") :: [isRec, pat, e])) =
  CSLet (toBool isRec) (toPat pat) (toCExpr e)
toCStmt (SList ((SAtom "CSAssign") :: [x, e])) = CSAssign (toStr x) (toCExpr e)
toCStmt other = panic ("core_ir_sexp_parse: bad CStmt: " ++ sexprToStr other)

toCHead : SExp -> CHead
toCHead (SList ((SAtom "HCon") :: [name, arity])) =
  HCon (toStr name) (toInt arity)
toCHead (SList ((SAtom "HTuple") :: [arity])) = HTuple (toInt arity)
toCHead (SAtom "HCons") = HCons
toCHead (SAtom "HNil") = HNil
toCHead (SAtom "HUnit") = HUnit
toCHead (SList ((SAtom "HLit") :: [l])) = HLit (toLit l)
toCHead other = panic ("core_ir_sexp_parse: bad CHead: " ++ sexprToStr other)

toCTree : SExp -> CTree
toCTree (SAtom "CTFail") = CTFail (NoArm noDeclLoc)
toCTree (SList ((SAtom "CTLeaf") :: [i])) = CTLeaf (toInt i)
toCTree (SList ((SAtom "CTGuard") :: [i, fail])) =
  CTGuard (toInt i) (toCTree fail)
toCTree (SList ((SAtom "CTSwitch") :: [SList branches, dflt])) =
  CTSwitch (map toCTBranch branches) (toCTree dflt)
toCTree (SList ((SAtom "CTDrop") :: [tree])) = CTDrop (toCTree tree)
toCTree other = panic ("core_ir_sexp_parse: bad CTree: " ++ sexprToStr other)

toCTBranch : SExp -> CTBranch
toCTBranch (SList ((SAtom "CTBranch") :: [head, tree])) =
  CTBranch (toCHead head) (toCTree tree)
toCTBranch other =
  panic ("core_ir_sexp_parse: bad CTBranch: " ++ sexprToStr other)

toCallMode : SExp -> CallMode
toCallMode (SAtom "CallExact") = CallExact
toCallMode (SList ((SAtom "CallPartial") :: [n])) = CallPartial (toInt n)
toCallMode (SList ((SAtom "CallOver") :: [n])) = CallOver (toInt n)
toCallMode (SAtom "CallDynamic") = CallDynamic
toCallMode other =
  panic ("core_ir_sexp_parse: bad CallMode: " ++ sexprToStr other)

toCExpr : SExp -> CExpr
toCExpr (SList ((SAtom "CLit") :: [l])) = CLit (toLit l)
toCExpr (SList ((SAtom "CVar") :: [name, addr])) =
  CVar (toStr name) (toAddr addr)
toCExpr (SList ((SAtom "CApp") :: [f, SList args, mode, tailPos])) =
  CApp
    (toCExpr f)
    (map toCExpr args)
    (CallSite (toCallMode mode) (toBool tailPos) noDeclLoc)
toCExpr (SList ((SAtom "CLam") :: [SList pats, body])) =
  CLam (map toPat pats) (toCExpr body)
toCExpr (SList ((SAtom "CLet") :: [isRec, pat, e1, e2])) =
  CLet (toBool isRec) (toPat pat) (toCExpr e1) (toCExpr e2)
toCExpr (SList ((SAtom "CLetGroup") :: [SList binds, body])) =
  CLetGroup (map toCBind binds) (toCExpr body)
toCExpr (SList ((SAtom "CMatch") :: scrut :: arms)) =
  CMatch (toCExpr scrut) (map toArm arms)
toCExpr (SList ((SAtom "CDecision") :: [scrut, SList arms, tree])) =
  CDecision (toCExpr scrut) (map toArm arms) (toCTree tree)
toCExpr (SList ((SAtom "CIf") :: [c, t, e])) =
  CIf (toCExpr c) (toCExpr t) (toCExpr e)
toCExpr (SList ((SAtom "CBinPrim") :: [op, l, r])) =
  CBinPrim (toStr op) (toCExpr l) (toCExpr r) "" noDeclLoc
toCExpr (SList ((SAtom "CBinPrim") :: [op, l, r, tag])) =
  CBinPrim (toStr op) (toCExpr l) (toCExpr r) (toStr tag) noDeclLoc
toCExpr (SList ((SAtom "CUnOp") :: [op, e])) =
  CUnOp (toStr op) (toCExpr e) "" noDeclLoc
toCExpr (SList ((SAtom "CUnOp") :: [op, e, tag])) =
  CUnOp (toStr op) (toCExpr e) (toStr tag) noDeclLoc
toCExpr (SList ((SAtom "CTuple") :: es)) = CTuple (map toCExpr es)
toCExpr (SList ((SAtom "CList") :: es)) = CList (map toCExpr es)
toCExpr (SList ((SAtom "CRecord") :: name :: fields)) =
  CRecord (toStr name) (map toCField fields)
toCExpr (SList ((SAtom "CFieldAccess") :: [e, f, n, o])) =
  CFieldAccess (toCExpr e) (toStr f) (toStr n) (toInt o)
toCExpr (SList ((SAtom "CRecordUpdate") :: name :: base :: fields)) =
  CRecordUpdate (toStr name) (toCExpr base) (map toCField fields)
toCExpr (SList ((SAtom "CVariantUpdate") :: con :: base :: fields)) =
  CVariantUpdate (toStr con) (toCExpr base) (map toCField fields)
toCExpr (SList ((SAtom "CArray") :: es)) = CArray (map toCExpr es)
toCExpr (SList ((SAtom "CRangeList") :: [lo, hi, incl])) =
  CRangeList (toCExpr lo) (toCExpr hi) (toBool incl)
toCExpr (SList ((SAtom "CRangeArray") :: [lo, hi, incl])) =
  CRangeArray (toCExpr lo) (toCExpr hi) (toBool incl)
toCExpr (SList ((SAtom "CBlock") :: stmts)) = CBlock (map toCStmt stmts)
toCExpr (SList ((SAtom "CMethod") :: [name, iface, arity, route, SList implRoutes, SList methRoutes])) =
  CMethod
    (toStr name)
    (MethodEvidence
      (toStr iface)
      (toInt arity)
      (toRoute route)
      (map toRoute implRoutes)
      (map toRoute methRoutes))
toCExpr (SList ((SAtom "CDict") :: [name, SList routes])) =
  CDict (toStr name) (map toRoute routes)
toCExpr (SList ((SAtom "CStatic") :: [e])) = CStatic (toCExpr e)
toCExpr other = panic ("core_ir_sexp_parse: bad CExpr: " ++ sexprToStr other)

toCClause : SExp -> CClause
toCClause (SList ((SAtom "CClause") :: [SList pats, body])) =
  CClause (map toPat pats) (toCExpr body)
toCClause other =
  panic ("core_ir_sexp_parse: bad CClause: " ++ sexprToStr other)

toCBind : SExp -> CBind
toCBind (SList ((SAtom "CBind") :: name :: clauses)) =
  CBind (toStr name) (map toCClause clauses) noDeclLoc noBinderId
toCBind other = panic ("core_ir_sexp_parse: bad CBind: " ++ sexprToStr other)

toImplSym : SExp -> ImplSym
toImplSym (SList [tag, ifaceTag, keyTag]) =
  ImplSym (toStr tag) (toStr ifaceTag) (toStr keyTag)
toImplSym other =
  panic ("core_ir_sexp_parse: bad ImplSym: " ++ sexprToStr other)

toCImplBody : SExp -> CImplBody
toCImplBody (SList ((SAtom "CImplTagged") :: [tag, key, iface, sym, SList positions, SList pats, body])) =
  CImplTagged
    (toStr tag)
    (toStr key)
    (toStr iface)
    (toImplSym sym)
    (map toInt positions)
    (map toPat pats)
    (toCExpr body)
toCImplBody (SList ((SAtom "CImplDefault") :: [ifaceId, tag, key, sym, SList positions, SList pats, body])) =
  CImplDefault
    (toStr ifaceId)
    (toStr tag)
    (toStr key)
    (toImplSym sym)
    (map toInt positions)
    (map toPat pats)
    (toCExpr body)
toCImplBody other =
  panic ("core_ir_sexp_parse: bad CImplBody: " ++ sexprToStr other)

toCImplEntry : SExp -> CImplEntry
toCImplEntry (SList ((SAtom "CImplEntry") :: [name, score, declared, body])) =
  CImplEntry (toStr name) (toInt score) (toInt declared) (toCImplBody body)
toCImplEntry other =
  panic ("core_ir_sexp_parse: bad CImplEntry: " ++ sexprToStr other)

toCtorArity : SExp -> (String, Int)
toCtorArity (SList ((SAtom "ca") :: [name, arity])) = (toStr name, toInt arity)
toCtorArity other =
  panic ("core_ir_sexp_parse: bad ctor-arity: " ++ sexprToStr other)

toCtorType : SExp -> (String, String)
toCtorType (SList ((SAtom "ct") :: [ctor, ty])) = (toStr ctor, toStr ty)
toCtorType other =
  panic ("core_ir_sexp_parse: bad ctor-type: " ++ sexprToStr other)

export
parseCProgram : String -> CProgram
parseCProgram s = match parseAll s
  SList ((SAtom "CProgram") :: [SList binds, SList ctorArities, SList ctorTypes, SList impls]) =>
    buildProgram binds ctorArities ctorTypes impls [] noDeclFacts
  SList ((SAtom "CProgram") :: [SList binds, SList ctorArities, SList ctorTypes, SList impls, SList mctx]) =>
    buildProgram binds ctorArities ctorTypes impls mctx noDeclFacts
  SList ((SAtom "CProgram") :: [SList binds, SList ctorArities, SList ctorTypes, SList impls, SList mctx, facts]) =>
    buildProgram binds ctorArities ctorTypes impls mctx (toDeclFacts facts)
  SList ((SAtom "CProgram") :: [SList binds, SList ctorArities, SList ctorTypes, SList impls, SList mctx, facts, SList ((SAtom "binder-types") :: items)]) =>
    restoreBinders
      items
      (buildProgram binds ctorArities ctorTypes impls mctx (toDeclFacts facts))
  other => panic ("core_ir_sexp_parse: bad CProgram: " ++ sexprToStr other)

buildProgram : List SExp ->
  List SExp ->
  List SExp ->
  List SExp ->
  List SExp ->
  DeclFacts ->
  CProgram
buildProgram binds ctorArities ctorTypes impls mctx facts =
  CProgram
    (map toCBind binds)
    (map toCtorArity ctorArities)
    (map toCtorType ctorTypes)
    (map toCImplEntry impls)
    (map toMethodContext mctx)
    facts

-- Give each binder the id the dump's `binder-types` section lists for it, in the
-- walk order `core_ir_sexp.binderTypesSexp` listed them in, and put the rows in
-- the program's facts.  The ids are the dump's own numbering, not the original
-- process's ordinals.
restoreBinders : List SExp -> CProgram -> CProgram
restoreBinders items prog =
  let rows = BM.fromList (map toBinderRow (filter isRowItem items))
  let queue = Ref (occurrenceIds items)
  let next = Ref 0
  let restored =
    mapProgramBinders
      (_ _ _ =>
        let d = match !queue
          Some (d :: rest) =>
            queue := Some rest
            d
          _ =>
            let k = !next
            next := k + 1
            k
        if d < 0 then
          noBinderId
        else match BM.get d rows
          Some row => row.brId
          None => BinderId "" d)
      prog
  withBinderRows (BM.values rows) restored

isRowItem : SExp -> Bool
isRowItem (SList ((SAtom "b") :: _)) = True
isRowItem _ = False

occurrenceIds : List SExp -> Option (List Int)
occurrenceIds [] = None
occurrenceIds ((SList ((SAtom "ids") :: ds)) :: _) = Some (map toInt ds)
occurrenceIds (_ :: rest) = occurrenceIds rest

toBinderRow : SExp -> (Int, BinderRow)
toBinderRow (SList ((SAtom "b") :: d :: m :: name :: ty :: rest)) =
  let i = toInt d
  (
    i,
    BinderRow {
      brId = BinderId (toStr m) i,
      brName = toStr name,
      brType = toRuntimeType ty,
      brReturns = match rest
        [] => None
        r :: _ => Some (toRuntimeType r),
      brSigned = match rest
        [] => False
        [_] => False
        [_, SAtom "signed"] => True
        _ => panic "core_ir_sexp_parse: bad binder row",
    },
  )
toBinderRow other =
  panic ("core_ir_sexp_parse: bad binder row: " ++ sexprToStr other)

toRuntimeType : SExp -> RuntimeType
toRuntimeType (SAtom s) = match runtimeTypeFromName s
  Some t => t
  None => panic ("core_ir_sexp_parse: bad runtime type: " ++ s)
toRuntimeType other =
  panic ("core_ir_sexp_parse: bad runtime type: " ++ sexprToStr other)

toOrigin : SExp -> SymbolOrigin
toOrigin (SList [SAtom "module", mid, name]) =
  ModuleOrigin (toStr mid) (toStr name)
toOrigin (SList [SAtom "single", name]) = SingleOrigin (toStr name)
toOrigin (SList [SAtom "generated", family, SList parts]) =
  GeneratedOrigin (toStr family) (map toStr parts)
toOrigin (SList [SAtom "builtin", tag]) = BuiltinOrigin (toStr tag)
toOrigin other = panic ("core_ir_sexp_parse: bad origin: " ++ sexprToStr other)

toOriginRow : String -> SExp -> (String, SymbolOrigin)
toOriginRow tag (SList [SAtom actual, name, origin]) =
  if tag == actual then
    (toStr name, toOrigin origin)
  else
    panic "core_ir_sexp_parse: bad origin row"
toOriginRow _ _ = panic "core_ir_sexp_parse: bad origin row"

toImplRow : OrdMap String -> SExp -> OrdMap String
toImplRow acc (SList [SAtom "impl", key, mid]) = match omLookup (toStr key) acc
  None => omInsert (toStr key) (toStr mid) acc
  Some prior =>
    if prior == toStr mid then
      acc
    else
      panic "core_ir_sexp_parse: conflicting impl owner for \{toStr key}"
toImplRow _ _ = panic "core_ir_sexp_parse: bad impl row"

toOriginOwner : SExp -> (String, OrdMap SymbolOrigin)
toOriginOwner (SList [SAtom "owner", owner, SList rows]) =
  (toStr owner, originRows (map (toOriginRow "constructor") rows))
toOriginOwner _ = panic "core_ir_sexp_parse: bad origin owner"

originRows : List (String, SymbolOrigin) -> OrdMap SymbolOrigin
originRows rows =
  fold
    (acc (name, origin) => match omLookup name acc
      None => omInsert name origin acc
      Some old =>
        if old == origin then
          acc
        else
          panic "core_ir_sexp_parse: conflicting origin")
    omEmpty
    rows

originOwners : List (String, OrdMap SymbolOrigin) ->
  OrdMap (OrdMap SymbolOrigin)
originOwners rows =
  fold
    (acc (owner, names) =>
      let old = optionOr omEmpty (omLookup owner acc)
      let merged =
        BM.foldWithKey
          (next name origin => match omLookup name next
            None => omInsert name origin next
            Some prior =>
              if prior == origin then
                next
              else
                panic "core_ir_sexp_parse: conflicting origin")
          old
          names
      omInsert owner merged acc)
    omEmpty
    rows

toOrigins : SExp -> CoreSymbolOrigins
toOrigins (SList [SAtom "origins", SList functions, SList constructors]) =
  originsOf functions constructors omEmpty
toOrigins (SList [SAtom "origins", SList functions, SList constructors, SList [SAtom "impls", SList impls]]) =
  originsOf functions constructors (fold toImplRow omEmpty impls)
toOrigins _ = panic "core_ir_sexp_parse: bad origins"

originsOf : List SExp -> List SExp -> OrdMap String -> CoreSymbolOrigins
originsOf functions constructors impls = CoreSymbolOrigins {
  functions = originRows (map (toOriginRow "function") functions),
  constructors = originOwners (map toOriginOwner constructors),
  impls = impls,
}

toInitModule : SExp -> (String, List String)
toInitModule (SList [SAtom "module", mid, SList names]) =
  (toStr mid, map toStr names)
toInitModule other =
  panic ("core_ir_sexp_parse: bad init-order module: " ++ sexprToStr other)

toDeclFacts : SExp -> DeclFacts
toDeclFacts (SList ((SAtom "facts") :: [reqs, sups, results, outcome, externs, manifests, origins, SList ((SAtom "init-order") :: rows)])) =
  let facts =
    toDeclFacts
      (SList [
        SAtom "facts",
        reqs,
        sups,
        results,
        outcome,
        externs,
        manifests,
        origins,
      ])
  { facts | factInitOrder = Some (map toInitModule rows) }
toDeclFacts (SList ((SAtom "facts") :: [reqs, sups, results, outcome, externs, manifests, origins])) =
  let facts =
    toDeclFacts
      (SList [SAtom "facts", reqs, sups, results, outcome, externs, manifests])
  { facts | factSymbolOrigins = Some (toOrigins origins) }
toDeclFacts (SList ((SAtom "facts") :: [SList reqs, SList sups, SList results, outcome, externs, SList ((SAtom "manifests") :: manifests)])) =
  let facts =
    toDeclFacts
      (SList [
        SAtom "facts",
        SList reqs,
        SList sups,
        SList results,
        outcome,
        externs,
      ])
  { facts | factManifests = map toManifest manifests }
toDeclFacts (SList ((SAtom "facts") :: [SList reqs, SList sups])) = { noDeclFacts |
  factRequires = map (toFactPair "rq") reqs,
  factSupers = map (toFactPair "sp") sups,
}
toDeclFacts (SList ((SAtom "facts") :: [SList reqs, SList sups, SList results])) = { noDeclFacts |
  factRequires = map (toFactPair "rq") reqs,
  factSupers = map (toFactPair "sp") sups,
  factMethodResults = map toMethodResult results,
}
toDeclFacts (SList ((SAtom "facts") :: [SList reqs, SList sups, SList results, outcome])) = { noDeclFacts |
  factRequires = map (toFactPair "rq") reqs,
  factSupers = map (toFactPair "sp") sups,
  factMethodResults = map toMethodResult results,
  factEntryOutcome = Some (toEntryOutcome outcome),
}
toDeclFacts (SList ((SAtom "facts") :: [SList reqs, SList sups, SList results, outcome, SList ((SAtom "externs") :: rows)])) = { noDeclFacts |
  factRequires = map (toFactPair "rq") reqs,
  factSupers = map (toFactPair "sp") sups,
  factMethodResults = map toMethodResult results,
  factEntryOutcome = match outcome
    SAtom "none" => None
    _ => Some (toEntryOutcome outcome),
  factExterns = externFactIndex (map toExtern rows),
}
toDeclFacts other =
  panic ("core_ir_sexp_parse: bad declaration facts: " ++ sexprToStr other)

toMethodResult : SExp -> MethodResultFact
toMethodResult (SList ((SAtom "mr") :: [iface, method, returnsHead, SList positions, arity])) = MethodResultFact {
  iface = toStr iface,
  method = toStr method,
  returnsHead = toBool returnsHead,
  callbackPositions = map toInt positions,
  valueArity = toInt arity,
}
toMethodResult other =
  panic ("core_ir_sexp_parse: bad method result fact: " ++ sexprToStr other)

toEntryOutcome : SExp -> EntryFact
toEntryOutcome (SList ((SAtom "entry") :: [unit, float])) = EntryFact {
  entryMainIsUnit = toBool unit,
  entryMainIsFloat = toBool float,
}
toEntryOutcome other =
  panic ("core_ir_sexp_parse: bad entry outcome: " ++ sexprToStr other)

toFactPair : String -> SExp -> (String, Int)
toFactPair tag (row@(SList ((SAtom t) :: [key, n]))) =
  if t == tag then
    (toStr key, toInt n)
  else
    panic ("core_ir_sexp_parse: bad declaration fact: " ++ sexprToStr row)
toFactPair _ other =
  panic ("core_ir_sexp_parse: bad declaration fact: " ++ sexprToStr other)

toMethodContext : SExp -> (String, Int)
toMethodContext (SList ((SAtom "mc") :: [key, n])) = (toStr key, toInt n)
toMethodContext other =
  panic ("core_ir_sexp_parse: bad method context: " ++ sexprToStr other)

-- ── debug helper ─────────────────────────────────────────────────────────────

sexprToStr : SExp -> String
sexprToStr (SAtom s) = s
sexprToStr (SList xs) = "(" ++ joinSexps xs ++ ")"

joinSexps : List SExp -> String
joinSexps [] = ""
joinSexps [x] = sexprToStr x
joinSexps (x :: rest) = "\{sexprToStr x} \{joinSexps rest}"

toExtern : SExp -> ExternDeclFact
toExtern (SList ((SAtom "extern") :: [symbol, origin, name, binding, SList hosts, abi, provenance])) = ExternDeclFact {
  symbol = toStr symbol,
  originModule = toStr origin,
  declaredName = toStr name,
  bindingKind = match binding
    SAtom "foreign" => ForeignBinding
    SList [SAtom "runtime", key] => RuntimeBinding (toStr key)
    _ => panic "core_ir_sexp_parse: bad extern binding",
  hostBindings = map toExternHost hosts,
  callableShape = toShape abi,
  provenance = match provenance
    SAtom "checked" => CheckedSource
    SAtom "raw" => RawSource
    SAtom "no-source-signature" => NoSourceSignature
    _ => panic "core_ir_sexp_parse: bad extern provenance",
}
toExtern _ = panic "core_ir_sexp_parse: bad extern declaration"

toExternHost : SExp -> (String, String)
toExternHost (SList [host, symbol]) = (toStr host, toStr symbol)
toExternHost _ = panic "core_ir_sexp_parse: bad extern host binding"

toShape : SExp -> Option CallableShape
toShape (SAtom "missing-abi") = None
toShape (SList ((SAtom "abi") :: [written, core, SList params, result, signature])) = Some
  CallableShape {
    writtenValueArity = toInt written,
    loweredCoreArity = toInt core,
    parameterHeads = map toStr params,
    resultHead = toStr result,
    canonicalSignature = toStr signature,
  }
toShape _ = panic "core_ir_sexp_parse: bad extern ABI"

toManifest : SExp -> CapabilityManifest
toManifest (SList ((SAtom "manifest") :: mid :: binding :: protocol :: (SList atoms) :: rest)) = CapabilityManifest {
  request = ManifestRequest {
    entry = EntryKey { moduleId = toStr mid, binding = toStr binding },
    protocol = match protocol
      SAtom "host" => HostInvocation
      SAtom "executed" => ExecutedMain
      _ => panic "core_ir_sexp_parse: bad manifest protocol",
  },
  atoms = map toFrozenAtom atoms,
  unanswered = match rest
    [SList goals, _] => map toStr goals
    _ => [],
  answered = match rest
    [_, SList goals] => map toStr goals
    _ => [],
}
toManifest other =
  panic ("core_ir_sexp_parse: bad manifest: " ++ sexprToStr other)

toFrozenAtom : SExp -> FrozenAtom
toFrozenAtom (SList [SAtom "atom", label, origin, top, authority]) = FrozenAtom {
  label = toStr label,
  origin = match origin
    SAtom "builtin" => OriginBuiltin
    SAtom "unresolved" => OriginUnresolved
    SList [SAtom "module", mid] => OriginModule (toStr mid)
    _ => panic "core_ir_sexp_parse: bad manifest origin",
  domainTop = toManifestParam top,
  authority = toFrozenAuthority authority,
}
toFrozenAtom other =
  panic ("core_ir_sexp_parse: bad manifest atom: " ++ sexprToStr other)

toFrozenAuthority : SExp -> FrozenAuthority
toFrozenAuthority (SList [SAtom "const", value]) =
  FrozenConst (toManifestParam value)
toFrozenAuthority (SList [SAtom "var", id, top, pattern, name]) = FrozenVar
  FrozenVariable {
    localId = toInt id,
    domainTop = toManifestParam top,
    patternOnly = toBool pattern,
    sourceName = toManifestString name,
  }
toFrozenAuthority (SList ((SAtom "join") :: members)) =
  FrozenJoin (map toFrozenAuthority members)
toFrozenAuthority (SList ((SAtom "product") :: axes)) =
  FrozenProduct
    (map
      (axis => match axis
        SList [name, authority] => (toStr name, toFrozenAuthority authority)
        _ => panic "core_ir_sexp_parse: bad frozen product axis")
      axes)
toFrozenAuthority other =
  panic ("core_ir_sexp_parse: bad frozen authority: " ++ sexprToStr other)

toManifestParam : SExp -> Param
toManifestParam (SAtom "unit") = PUnit
toManifestParam (SList [SAtom "prefix", value]) =
  PPrefix (toManifestString value)
toManifestParam (SList [SAtom "path", value]) = PPath (toManifestString value)
toManifestParam (SList [SAtom "program", value]) =
  PProgram (toManifestString value)
toManifestParam (SList [SAtom "set", SAtom "none"]) = PSet None
toManifestParam (SList [SAtom "set", SList ((SAtom "some") :: members)]) =
  PSet (Some (map toStr members))
toManifestParam (SList ((SAtom "axes") :: axes)) =
  PProduct
    (map
      (axis => match axis
        SList [name, value] => (toStr name, toManifestParam value)
        _ => panic "core_ir_sexp_parse: bad manifest domain axis")
      axes)
toManifestParam other =
  panic ("core_ir_sexp_parse: bad manifest parameter: " ++ sexprToStr other)

toManifestString : SExp -> Option String
toManifestString (SAtom "none") = None
toManifestString (SList [SAtom "some", value]) = Some (toStr value)
toManifestString other =
  panic ("core_ir_sexp_parse: bad manifest string: " ++ sexprToStr other)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externFactIndex" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" true) (mem "Route" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true) (mem "ExternProvenance" true))))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "MethodResultFact" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "mapProgramBinders" false) (mem "withBinderRows" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" false) (mem "runtimeTypeFromName" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseAlias ("int") "Int"))
(DData Public "SToken" () ((variant "TOpen" (ConPos)) (variant "TClose" (ConPos)) (variant "TAtom" (ConPos (TyCon "String")))) ())
(DTypeSig false "tokenize" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SToken"))))
(DFunDef false "tokenize" ((PVar "s")) (EApp (EApp (EVar "tokFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "buildSlice" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "buildSlice" ((PVar "cs") (PVar "i") (PVar "end")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "sliceChars") (EVar "cs")) (EVar "i")) (EVar "end"))))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sliceChars" ((PVar "cs") (PVar "i0") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isSpaceChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpaceChar" ((PLit (LChar " "))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\n"))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\t"))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\r"))) (EVar "True"))
(DFunDef false "isSpaceChar" (PWild) (EVar "False"))
(DTypeSig false "tokFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "tokFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "::" (EVar "TOpen") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "::" (EVar "TClose") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EApp (EVar "isSpaceChar") (EVar "c")) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "tokWord") (EVar "cs")) (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tokWord" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SToken"))))))
(DFunDef false "tokWord" ((PVar "cs") (PVar "start") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EBinOp "::" (EVar "TOpen") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EBinOp "::" (EVar "TClose") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EApp (EVar "isSpaceChar") (EVar "c")) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "tokQuoted" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SToken"))))))
(DFunDef false "tokQuoted" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit (EApp (EVar "TAtom") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "acc")))) (ELit (LString "\""))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "::" (EApp (EVar "TAtom") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "acc")))) (ELit (LString "\"")))) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "cs")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EApp (EVar "escPair") (EVar "next")) (EVar "acc"))))) (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "charToStr") (EVar "c")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escPair" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escPair" ((PLit (LChar "n"))) (ELit (LString "\\n")))
(DFunDef false "escPair" ((PLit (LChar "t"))) (ELit (LString "\\t")))
(DFunDef false "escPair" ((PLit (LChar "r"))) (ELit (LString "\\r")))
(DFunDef false "escPair" ((PLit (LChar "\""))) (ELit (LString "\\\"")))
(DFunDef false "escPair" ((PLit (LChar "\\"))) (ELit (LString "\\\\")))
(DFunDef false "escPair" ((PVar "c")) (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "charToStr") (EVar "c"))))
(DData Public "SExp" () ((variant "SAtom" (ConPos (TyCon "String"))) (variant "SList" (ConPos (TyApp (TyCon "List") (TyCon "SExp"))))) ())
(DTypeSig false "parseSexp" (TyFun (TyApp (TyCon "List") (TyCon "SToken")) (TyTuple (TyCon "SExp") (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "parseSexp" ((PCons (PCon "TOpen") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "children") (PVar "rest2")) (EApp (EVar "parseList") (EVar "rest"))) (DoExpr (ETuple (EApp (EVar "SList") (EVar "children")) (EVar "rest2")))))
(DFunDef false "parseSexp" ((PCons (PCon "TAtom" (PVar "s")) (PVar "rest"))) (ETuple (EApp (EVar "SAtom") (EVar "s")) (EVar "rest")))
(DFunDef false "parseSexp" ((PCons (PCon "TClose") PWild)) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: unexpected ')'"))))
(DFunDef false "parseSexp" ((PList)) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: unexpected end of input"))))
(DTypeSig false "parseList" (TyFun (TyApp (TyCon "List") (TyCon "SToken")) (TyTuple (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "parseList" ((PCons (PCon "TClose") (PVar "rest"))) (ETuple (EListLit) (EVar "rest")))
(DFunDef false "parseList" ((PVar "ts")) (EBlock (DoLet false false (PTuple (PVar "s") (PVar "rest")) (EApp (EVar "parseSexp") (EVar "ts"))) (DoLet false false (PTuple (PVar "more") (PVar "rest2")) (EApp (EVar "parseList") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "s") (EVar "more")) (EVar "rest2")))))
(DTypeSig false "parseAll" (TyFun (TyCon "String") (TyCon "SExp")))
(DFunDef false "parseAll" ((PVar "s")) (EMatch (EApp (EVar "parseSexp") (EApp (EVar "tokenize") (EVar "s"))) (arm (PTuple (PVar "sexp") PWild) () (EVar "sexp"))))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "unqFrom") (EVar "cs")) (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))
(DTypeSig false "unqFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unqFrom" ((PVar "cs") (PVar "i0") (PVar "lim")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "lim")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "lim"))) (EMatch (EApp (EApp (EApp (EVar "unescBraced") (EVar "cs")) (EVar "i")) (EVar "lim")) (arm (PCon "Some" (PTuple (PVar "str") (PVar "j"))) () (EBinOp "::" (EVar "str") (EApp (EVar "go") (EVar "j")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (DoExpr (EBinOp "::" (EApp (EVar "unescOne") (EVar "next")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))))))) (EBinOp "::" (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unescBraced" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "unescBraced" ((PVar "cs") (PVar "i") (PVar "lim")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "lim")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "u")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "{")))) (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EVar "hexRunEnd") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "lim"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "close") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "<" (EVar "close") (EVar "lim"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "close")) (EVar "cs")) (ELit (LChar "}")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "close")))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "charFromCode") (EVar "code"))) (ELam ((PVar "ch")) (EApp (EVar "Some") (ETuple (EApp (EVar "charToStr") (EVar "ch")) (EBinOp "+" (EVar "close") (ELit (LInt 1))))))))) (EVar "None")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexRunEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hexRunEnd" ((PVar "cs") (PVar "j0") (PVar "lim")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EVar "lim")) (EVar "lim") (EIf (EApp (EVar "isHexDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "unescOne" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "unescOne" ((PLit (LChar "n"))) (ELit (LString "\n")))
(DFunDef false "unescOne" ((PLit (LChar "t"))) (ELit (LString "\t")))
(DFunDef false "unescOne" ((PLit (LChar "r"))) (ELit (LString "\r")))
(DFunDef false "unescOne" ((PLit (LChar "\""))) (ELit (LString "\"")))
(DFunDef false "unescOne" ((PLit (LChar "\\"))) (ELit (LString "\\")))
(DFunDef false "unescOne" ((PLit (LChar "0"))) (ELit (LString "\0")))
(DFunDef false "unescOne" ((PVar "c")) (EApp (EVar "charToStr") (EVar "c")))
(DTypeSig false "toStr" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "toStr" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "unquote") (EVar "s")))
(DFunDef false "toStr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected atom, got list: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toBool" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "toBool" ((PCon "SAtom" (PLit (LString "true")))) (EVar "True"))
(DFunDef false "toBool" ((PCon "SAtom" (PLit (LString "false")))) (EVar "False"))
(DFunDef false "toBool" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected bool: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "parseIntStr" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "parseIntStr" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: empty int"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EVar "negDigits") (EVar "cs")) (ELit (LInt 1))) (EVar "n")) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EApp (EApp (EApp (EApp (EVar "negDigits") (EVar "cs")) (ELit (LInt 0))) (EVar "n")) (ELit (LInt 0)))))))))
(DTypeSig false "negDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "negDigits" ((PVar "cs") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "charCode") (ELit (LChar "0")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "toInt" (TyFun (TyCon "SExp") (TyCon "Int")))
(DFunDef false "toInt" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "parseIntStr") (EVar "s")))
(DFunDef false "toInt" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected int atom: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toLit" (TyFun (TyCon "SExp") (TyCon "Lit")))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LInt"))) (PList (PVar "n"))))) (EApp (EVar "LInt") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LFloat"))) (PList (PCon "SAtom" (PVar "f")))))) (EMatch (EApp (EVar "stringToFloat") (EVar "f")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "LFloat") (EVar "x"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad float"))))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LString"))) (PList (PVar "s"))))) (EApp (EVar "LString") (EApp (EVar "toStr") (EVar "s"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LChar"))) (PList (PVar "c"))))) (EApp (EVar "LChar") (EApp (EVar "toStr") (EVar "c"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LByte"))) (PList (PVar "n"))))) (EApp (EVar "LByte") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LBool"))) (PList (PVar "b"))))) (EApp (EVar "LBool") (EApp (EVar "toBool") (EVar "b"))))
(DFunDef false "toLit" ((PCon "SAtom" (PLit (LString "LUnit")))) (EVar "LUnit"))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LU64"))) (PList (PVar "hi") (PVar "lo"))))) (EApp (EApp (EVar "LU64") (EApp (EVar "toInt") (EVar "hi"))) (EApp (EVar "toInt") (EVar "lo"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LI64"))) (PList (PVar "hi") (PVar "lo"))))) (EApp (EApp (EVar "LI64") (EApp (EVar "toInt") (EVar "hi"))) (EApp (EVar "toInt") (EVar "lo"))))
(DFunDef false "toLit" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Lit: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRecPatField" (TyFun (TyCon "SExp") (TyCon "RecPatField")))
(DFunDef false "toRecPatField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "rf"))) (PList (PVar "f") (PCon "SAtom" (PLit (LString "None"))))))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EApp (EVar "toStr") (EVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "None")))
(DFunDef false "toRecPatField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "rf"))) (PList (PVar "f") (PVar "p"))))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EApp (EVar "toStr") (EVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "toPat") (EVar "p")))))
(DFunDef false "toRecPatField" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad RecPatField: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toPat" (TyFun (TyCon "SExp") (TyCon "Pat")))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PVar"))) (PList (PVar "n"))))) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "toStr") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DFunDef false "toPat" ((PCon "SAtom" (PLit (LString "PWild")))) (EVar "PWild"))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PLit"))) (PList (PVar "l"))))) (EApp (EVar "PLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PCon"))) (PCons (PVar "name") (PVar "args"))))) (EApp (EApp (EApp (EVar "PCon") (EApp (EVar "toStr") (EVar "name"))) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "args"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PCons"))) (PList (PVar "h") (PVar "t"))))) (EApp (EApp (EVar "PCons") (EApp (EVar "toPat") (EVar "h"))) (EApp (EVar "toPat") (EVar "t"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PTuple"))) (PVar "ps")))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PList"))) (PVar "ps")))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PAs"))) (PList (PVar "n") (PVar "p"))))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EVar "toStr") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "toPat") (EVar "p"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PRng"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "toLit") (EVar "lo"))) (EApp (EVar "toLit") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PRec"))) (PList (PVar "name") (PCon "SList" (PVar "fields")) (PVar "rest"))))) (EApp (EApp (EApp (EApp (EVar "PRec") (EApp (EVar "toStr") (EVar "name"))) (EVar "OriginUnresolved")) (EApp (EApp (EVar "map") (EVar "toRecPatField")) (EVar "fields"))) (EApp (EVar "toBool") (EVar "rest"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "POr"))) (PVar "ps")))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Pat: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toAddr" (TyFun (TyCon "SExp") (TyCon "Addr")))
(DFunDef false "toAddr" ((PCon "SAtom" (PLit (LString "AGlobal")))) (EVar "AGlobal"))
(DFunDef false "toAddr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ALocal"))) (PList (PVar "frame") (PVar "slot"))))) (EApp (EApp (EVar "ALocal") (EApp (EVar "toInt") (EVar "frame"))) (EApp (EVar "toInt") (EVar "slot"))))
(DFunDef false "toAddr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Addr: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRoute" (TyFun (TyCon "SExp") (TyCon "Route")))
(DFunDef false "toRoute" ((PCon "SAtom" (PLit (LString "RNone")))) (EVar "RNone"))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RKey"))) (PList (PVar "k"))))) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "toStr") (EVar "k"))) (EListLit)) (EListLit)))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RDict"))) (PList (PVar "d"))))) (EApp (EVar "RDict") (EApp (EVar "toStr") (EVar "d"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RDictFwd"))) (PList (PVar "d"))))) (EApp (EVar "RDictFwd") (EApp (EVar "toStr") (EVar "d"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RScalar"))) (PList (PVar "s"))))) (EApp (EVar "RScalar") (EApp (EVar "toStr") (EVar "s"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RProj"))) (PCons (PVar "r") (PVar "path"))))) (EApp (EApp (EVar "RProj") (EApp (EVar "toRoute") (EVar "r"))) (EApp (EApp (EVar "map") (EVar "toInt")) (EVar "path"))))
(DFunDef false "toRoute" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Route: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCField" (TyFun (TyCon "SExp") (TyCon "CField")))
(DFunDef false "toCField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "cf"))) (PList (PVar "name") (PVar "o") (PVar "e"))))) (EApp (EApp (EApp (EVar "CField") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "o"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCField" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CField: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCGuard" (TyFun (TyCon "SExp") (TyCon "CGuard")))
(DFunDef false "toCGuard" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CGBool"))) (PList (PVar "e"))))) (EApp (EVar "CGBool") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCGuard" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CGBind"))) (PList (PVar "p") (PVar "e"))))) (EApp (EApp (EVar "CGBind") (EApp (EVar "toPat") (EVar "p"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCGuard" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CGuard: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toArm" (TyFun (TyCon "SExp") (TyCon "CArm")))
(DFunDef false "toArm" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "arm"))) (PList (PVar "pat") (PCon "SList" (PVar "guards")) (PVar "body"))))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "toPat") (EVar "pat"))) (EApp (EApp (EVar "map") (EVar "toCGuard")) (EVar "guards"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toArm" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "armalt"))) (PList (PVar "pat") (PCon "SList" (PVar "guards")) (PVar "owner"))))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EVar "toPat") (EVar "pat"))) (EApp (EApp (EVar "map") (EVar "toCGuard")) (EVar "guards"))) (EApp (EVar "toInt") (EVar "owner"))))
(DFunDef false "toArm" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CArm: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCStmt" (TyFun (TyCon "SExp") (TyCon "CStmt")))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSExpr"))) (PList (PVar "e"))))) (EApp (EVar "CSExpr") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSLet"))) (PList (PVar "isRec") (PVar "pat") (PVar "e"))))) (EApp (EApp (EApp (EVar "CSLet") (EApp (EVar "toBool") (EVar "isRec"))) (EApp (EVar "toPat") (EVar "pat"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSAssign"))) (PList (PVar "x") (PVar "e"))))) (EApp (EApp (EVar "CSAssign") (EApp (EVar "toStr") (EVar "x"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CStmt: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCHead" (TyFun (TyCon "SExp") (TyCon "CHead")))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HCon"))) (PList (PVar "name") (PVar "arity"))))) (EApp (EApp (EVar "HCon") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HTuple"))) (PList (PVar "arity"))))) (EApp (EVar "HTuple") (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HCons")))) (EVar "HCons"))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HNil")))) (EVar "HNil"))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HUnit")))) (EVar "HUnit"))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HLit"))) (PList (PVar "l"))))) (EApp (EVar "HLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toCHead" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CHead: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCTree" (TyFun (TyCon "SExp") (TyCon "CTree")))
(DFunDef false "toCTree" ((PCon "SAtom" (PLit (LString "CTFail")))) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTLeaf"))) (PList (PVar "i"))))) (EApp (EVar "CTLeaf") (EApp (EVar "toInt") (EVar "i"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTGuard"))) (PList (PVar "i") (PVar "fail"))))) (EApp (EApp (EVar "CTGuard") (EApp (EVar "toInt") (EVar "i"))) (EApp (EVar "toCTree") (EVar "fail"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTSwitch"))) (PList (PCon "SList" (PVar "branches")) (PVar "dflt"))))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EVar "toCTBranch")) (EVar "branches"))) (EApp (EVar "toCTree") (EVar "dflt"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTDrop"))) (PList (PVar "tree"))))) (EApp (EVar "CTDrop") (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCTree" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CTree: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCTBranch" (TyFun (TyCon "SExp") (TyCon "CTBranch")))
(DFunDef false "toCTBranch" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTBranch"))) (PList (PVar "head") (PVar "tree"))))) (EApp (EApp (EVar "CTBranch") (EApp (EVar "toCHead") (EVar "head"))) (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCTBranch" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CTBranch: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCallMode" (TyFun (TyCon "SExp") (TyCon "CallMode")))
(DFunDef false "toCallMode" ((PCon "SAtom" (PLit (LString "CallExact")))) (EVar "CallExact"))
(DFunDef false "toCallMode" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CallPartial"))) (PList (PVar "n"))))) (EApp (EVar "CallPartial") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toCallMode" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CallOver"))) (PList (PVar "n"))))) (EApp (EVar "CallOver") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toCallMode" ((PCon "SAtom" (PLit (LString "CallDynamic")))) (EVar "CallDynamic"))
(DFunDef false "toCallMode" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CallMode: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCExpr" (TyFun (TyCon "SExp") (TyCon "CExpr")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLit"))) (PList (PVar "l"))))) (EApp (EVar "CLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CVar"))) (PList (PVar "name") (PVar "addr"))))) (EApp (EApp (EVar "CVar") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toAddr") (EVar "addr"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CApp"))) (PList (PVar "f") (PCon "SList" (PVar "args")) (PVar "mode") (PVar "tailPos"))))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "toCExpr") (EVar "f"))) (EApp (EApp (EVar "map") (EVar "toCExpr")) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EApp (EVar "toCallMode") (EVar "mode"))) (EApp (EVar "toBool") (EVar "tailPos"))) (EVar "noDeclLoc"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLam"))) (PList (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EVar "CLam") (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLet"))) (PList (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))))) (EApp (EApp (EApp (EApp (EVar "CLet") (EApp (EVar "toBool") (EVar "isRec"))) (EApp (EVar "toPat") (EVar "pat"))) (EApp (EVar "toCExpr") (EVar "e1"))) (EApp (EVar "toCExpr") (EVar "e2"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLetGroup"))) (PList (PCon "SList" (PVar "binds")) (PVar "body"))))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EVar "toCBind")) (EVar "binds"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CMatch"))) (PCons (PVar "scrut") (PVar "arms"))))) (EApp (EApp (EVar "CMatch") (EApp (EVar "toCExpr") (EVar "scrut"))) (EApp (EApp (EVar "map") (EVar "toArm")) (EVar "arms"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CDecision"))) (PList (PVar "scrut") (PCon "SList" (PVar "arms")) (PVar "tree"))))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "toCExpr") (EVar "scrut"))) (EApp (EApp (EVar "map") (EVar "toArm")) (EVar "arms"))) (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CIf"))) (PList (PVar "c") (PVar "t") (PVar "e"))))) (EApp (EApp (EApp (EVar "CIf") (EApp (EVar "toCExpr") (EVar "c"))) (EApp (EVar "toCExpr") (EVar "t"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBinPrim"))) (PList (PVar "op") (PVar "l") (PVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "l"))) (EApp (EVar "toCExpr") (EVar "r"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBinPrim"))) (PList (PVar "op") (PVar "l") (PVar "r") (PVar "tag"))))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "l"))) (EApp (EVar "toCExpr") (EVar "r"))) (EApp (EVar "toStr") (EVar "tag"))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CUnOp"))) (PList (PVar "op") (PVar "e"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "e"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CUnOp"))) (PList (PVar "op") (PVar "e") (PVar "tag"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "e"))) (EApp (EVar "toStr") (EVar "tag"))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTuple"))) (PVar "es")))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CList"))) (PVar "es")))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRecord"))) (PCons (PVar "name") (PVar "fields"))))) (EApp (EApp (EVar "CRecord") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EVar "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CFieldAccess"))) (PList (PVar "e") (PVar "f") (PVar "n") (PVar "o"))))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EVar "toCExpr") (EVar "e"))) (EApp (EVar "toStr") (EVar "f"))) (EApp (EVar "toStr") (EVar "n"))) (EApp (EVar "toInt") (EVar "o"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRecordUpdate"))) (PCons (PVar "name") (PCons (PVar "base") (PVar "fields")))))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toCExpr") (EVar "base"))) (EApp (EApp (EVar "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CVariantUpdate"))) (PCons (PVar "con") (PCons (PVar "base") (PVar "fields")))))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EApp (EVar "toStr") (EVar "con"))) (EApp (EVar "toCExpr") (EVar "base"))) (EApp (EApp (EVar "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CArray"))) (PVar "es")))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRangeList"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EVar "toCExpr") (EVar "lo"))) (EApp (EVar "toCExpr") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRangeArray"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EVar "toCExpr") (EVar "lo"))) (EApp (EVar "toCExpr") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBlock"))) (PVar "stmts")))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EVar "toCStmt")) (EVar "stmts"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CMethod"))) (PList (PVar "name") (PVar "iface") (PVar "arity") (PVar "route") (PCon "SList" (PVar "implRoutes")) (PCon "SList" (PVar "methRoutes")))))) (EApp (EApp (EVar "CMethod") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EApp (EVar "toStr") (EVar "iface"))) (EApp (EVar "toInt") (EVar "arity"))) (EApp (EVar "toRoute") (EVar "route"))) (EApp (EApp (EVar "map") (EVar "toRoute")) (EVar "implRoutes"))) (EApp (EApp (EVar "map") (EVar "toRoute")) (EVar "methRoutes")))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CDict"))) (PList (PVar "name") (PCon "SList" (PVar "routes")))))) (EApp (EApp (EVar "CDict") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EVar "map") (EVar "toRoute")) (EVar "routes"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CStatic"))) (PList (PVar "e"))))) (EApp (EVar "CStatic") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCExpr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CExpr: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCClause" (TyFun (TyCon "SExp") (TyCon "CClause")))
(DFunDef false "toCClause" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CClause"))) (PList (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCClause" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CClause: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCBind" (TyFun (TyCon "SExp") (TyCon "CBind")))
(DFunDef false "toCBind" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBind"))) (PCons (PVar "name") (PVar "clauses"))))) (EApp (EApp (EApp (EApp (EVar "CBind") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EVar "map") (EVar "toCClause")) (EVar "clauses"))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DFunDef false "toCBind" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CBind: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toImplSym" (TyFun (TyCon "SExp") (TyCon "ImplSym")))
(DFunDef false "toImplSym" ((PCon "SList" (PList (PVar "tag") (PVar "ifaceTag") (PVar "keyTag")))) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "ifaceTag"))) (EApp (EVar "toStr") (EVar "keyTag"))))
(DFunDef false "toImplSym" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ImplSym: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCImplBody" (TyFun (TyCon "SExp") (TyCon "CImplBody")))
(DFunDef false "toCImplBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplTagged"))) (PList (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PCon "SList" (PVar "positions")) (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toStr") (EVar "iface"))) (EApp (EVar "toImplSym") (EVar "sym"))) (EApp (EApp (EVar "map") (EVar "toInt")) (EVar "positions"))) (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCImplBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplDefault"))) (PList (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PCon "SList" (PVar "positions")) (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EApp (EVar "toStr") (EVar "ifaceId"))) (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toImplSym") (EVar "sym"))) (EApp (EApp (EVar "map") (EVar "toInt")) (EVar "positions"))) (EApp (EApp (EVar "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCImplBody" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CImplBody: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCImplEntry" (TyFun (TyCon "SExp") (TyCon "CImplEntry")))
(DFunDef false "toCImplEntry" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplEntry"))) (PList (PVar "name") (PVar "score") (PVar "declared") (PVar "body"))))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "score"))) (EApp (EVar "toInt") (EVar "declared"))) (EApp (EVar "toCImplBody") (EVar "body"))))
(DFunDef false "toCImplEntry" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CImplEntry: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCtorArity" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "toCtorArity" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ca"))) (PList (PVar "name") (PVar "arity"))))) (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCtorArity" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ctor-arity: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCtorType" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "toCtorType" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ct"))) (PList (PVar "ctor") (PVar "ty"))))) (ETuple (EApp (EVar "toStr") (EVar "ctor")) (EApp (EVar "toStr") (EVar "ty"))))
(DFunDef false "toCtorType" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ctor-type: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig true "parseCProgram" (TyFun (TyCon "String") (TyCon "CProgram")))
(DFunDef false "parseCProgram" ((PVar "s")) (EMatch (EApp (EVar "parseAll") (EVar "s")) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls"))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EListLit)) (EVar "noDeclFacts"))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx"))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "noDeclFacts"))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx")) (PVar "facts")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EApp (EVar "toDeclFacts") (EVar "facts")))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx")) (PVar "facts") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "binder-types"))) (PVar "items")))))) () (EApp (EApp (EVar "restoreBinders") (EVar "items")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EApp (EVar "toDeclFacts") (EVar "facts"))))) (arm (PVar "other") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CProgram: ")) (EApp (EVar "sexprToStr") (EVar "other")))))))
(DTypeSig false "buildProgram" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "DeclFacts") (TyCon "CProgram"))))))))
(DFunDef false "buildProgram" ((PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EVar "toCBind")) (EVar "binds"))) (EApp (EApp (EVar "map") (EVar "toCtorArity")) (EVar "ctorArities"))) (EApp (EApp (EVar "map") (EVar "toCtorType")) (EVar "ctorTypes"))) (EApp (EApp (EVar "map") (EVar "toCImplEntry")) (EVar "impls"))) (EApp (EApp (EVar "map") (EVar "toMethodContext")) (EVar "mctx"))) (EVar "facts")))
(DTypeSig false "restoreBinders" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "restoreBinders" ((PVar "items") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "BM.fromList") (EApp (EApp (EVar "map") (EVar "toBinderRow")) (EApp (EApp (EVar "filter") (EVar "isRowItem")) (EVar "items"))))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EApp (EVar "occurrenceIds") (EVar "items")))) (DoLet false false (PVar "next") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "mapProgramBinders") (ELam (PWild PWild PWild) (EBlock (DoLet false false (PVar "d") (EMatch (EUnOp "!" (EVar "queue")) (arm (PCon "Some" (PCons (PVar "d") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EVar "Some") (EVar "rest")))) (DoExpr (EVar "d")))) (arm PWild () (EBlock (DoLet false false (PVar "k") (EUnOp "!" (EVar "next"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "next")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (DoExpr (EVar "k")))))) (DoExpr (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EVar "noBinderId") (EMatch (EApp (EApp (EVar "BM.get") (EVar "d")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brId")) (arm (PCon "None") () (EApp (EApp (EVar "BinderId") (ELit (LString ""))) (EVar "d"))))))))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EVar "rows"))) (EVar "restored")))))
(DTypeSig false "isRowItem" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "isRowItem" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "b"))) PWild))) (EVar "True"))
(DFunDef false "isRowItem" (PWild) (EVar "False"))
(DTypeSig false "occurrenceIds" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "occurrenceIds" ((PList)) (EVar "None"))
(DFunDef false "occurrenceIds" ((PCons (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ids"))) (PVar "ds"))) PWild)) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "toInt")) (EVar "ds"))))
(DFunDef false "occurrenceIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "occurrenceIds") (EVar "rest")))
(DTypeSig false "toBinderRow" (TyFun (TyCon "SExp") (TyTuple (TyCon "Int") (TyCon "BinderRow"))))
(DFunDef false "toBinderRow" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "b"))) (PCons (PVar "d") (PCons (PVar "m") (PCons (PVar "name") (PCons (PVar "ty") (PVar "rest")))))))) (EBlock (DoLet false false (PVar "i") (EApp (EVar "toInt") (EVar "d"))) (DoExpr (ETuple (EVar "i") (ERecordCreate "BinderRow" ((fa "brId" (EApp (EApp (EVar "BinderId") (EApp (EVar "toStr") (EVar "m"))) (EVar "i"))) (fa "brName" (EApp (EVar "toStr") (EVar "name"))) (fa "brType" (EApp (EVar "toRuntimeType") (EVar "ty"))) (fa "brReturns" (EMatch (EVar "rest") (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EVar "toRuntimeType") (EVar "r")))))) (fa "brSigned" (EMatch (EVar "rest") (arm (PList) () (EVar "False")) (arm (PList PWild) () (EVar "False")) (arm (PList PWild (PCon "SAtom" (PLit (LString "signed")))) () (EVar "True")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad binder row"))))))))))))
(DFunDef false "toBinderRow" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad binder row: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRuntimeType" (TyFun (TyCon "SExp") (TyCon "RuntimeType")))
(DFunDef false "toRuntimeType" ((PCon "SAtom" (PVar "s"))) (EMatch (EApp (EVar "runtimeTypeFromName") (EVar "s")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad runtime type: ")) (EVar "s"))))))
(DFunDef false "toRuntimeType" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad runtime type: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toOrigin" (TyFun (TyCon "SExp") (TyCon "SymbolOrigin")))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid") (PVar "name")))) (EApp (EApp (EVar "ModuleOrigin") (EApp (EVar "toStr") (EVar "mid"))) (EApp (EVar "toStr") (EVar "name"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "single"))) (PVar "name")))) (EApp (EVar "SingleOrigin") (EApp (EVar "toStr") (EVar "name"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "generated"))) (PVar "family") (PCon "SList" (PVar "parts"))))) (EApp (EApp (EVar "GeneratedOrigin") (EApp (EVar "toStr") (EVar "family"))) (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "parts"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "builtin"))) (PVar "tag")))) (EApp (EVar "BuiltinOrigin") (EApp (EVar "toStr") (EVar "tag"))))
(DFunDef false "toOrigin" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad origin: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toOriginRow" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "SymbolOrigin")))))
(DFunDef false "toOriginRow" ((PVar "tag") (PCon "SList" (PList (PCon "SAtom" (PVar "actual")) (PVar "name") (PVar "origin")))) (EIf (EBinOp "==" (EVar "tag") (EVar "actual")) (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toOrigin") (EVar "origin"))) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin row")))))
(DFunDef false "toOriginRow" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin row"))))
(DTypeSig false "toImplRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SExp") (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "toImplRow" ((PVar "acc") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "impl"))) (PVar "key") (PVar "mid")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "toStr") (EVar "key"))) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toStr") (EVar "mid"))) (EVar "acc"))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "==" (EVar "prior") (EApp (EVar "toStr") (EVar "mid"))) (EVar "acc") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "core_ir_sexp_parse: conflicting impl owner for ")) (EApp (EVar "$core.display") (EApp (EVar "toStr") (EVar "key")))) (ELit (LString ""))))))))
(DFunDef false "toImplRow" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad impl row"))))
(DTypeSig false "toOriginOwner" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))))
(DFunDef false "toOriginOwner" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "owner"))) (PVar "owner") (PCon "SList" (PVar "rows"))))) (ETuple (EApp (EVar "toStr") (EVar "owner")) (EApp (EVar "originRows") (EApp (EApp (EVar "map") (EApp (EVar "toOriginRow") (ELit (LString "constructor")))) (EVar "rows")))))
(DFunDef false "toOriginOwner" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin owner"))))
(DTypeSig false "originRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SymbolOrigin"))) (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin"))))
(DFunDef false "originRows" ((PVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "origin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc"))) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: conflicting origin")))))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "originOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))))
(DFunDef false "originOwners" ((PVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "owner") (PVar "names"))) (EBlock (DoLet false false (PVar "old") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "BM.foldWithKey") (ELam ((PVar "next") (PVar "name") (PVar "origin")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "next"))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "==" (EVar "prior") (EVar "origin")) (EVar "next") (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: conflicting origin")))))))) (EVar "old")) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EVar "merged")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "toOrigins" (TyFun (TyCon "SExp") (TyCon "CoreSymbolOrigins")))
(DFunDef false "toOrigins" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "origins"))) (PCon "SList" (PVar "functions")) (PCon "SList" (PVar "constructors"))))) (EApp (EApp (EApp (EVar "originsOf") (EVar "functions")) (EVar "constructors")) (EVar "omEmpty")))
(DFunDef false "toOrigins" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "origins"))) (PCon "SList" (PVar "functions")) (PCon "SList" (PVar "constructors")) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "impls"))) (PCon "SList" (PVar "impls"))))))) (EApp (EApp (EApp (EVar "originsOf") (EVar "functions")) (EVar "constructors")) (EApp (EApp (EApp (EVar "fold") (EVar "toImplRow")) (EVar "omEmpty")) (EVar "impls"))))
(DFunDef false "toOrigins" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origins"))))
(DTypeSig false "originsOf" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "CoreSymbolOrigins")))))
(DFunDef false "originsOf" ((PVar "functions") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EVar "originRows") (EApp (EApp (EVar "map") (EApp (EVar "toOriginRow") (ELit (LString "function")))) (EVar "functions")))) (fa "constructors" (EApp (EVar "originOwners") (EApp (EApp (EVar "map") (EVar "toOriginOwner")) (EVar "constructors")))) (fa "impls" (EVar "impls")))))
(DTypeSig false "toInitModule" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toInitModule" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid") (PCon "SList" (PVar "names"))))) (ETuple (EApp (EVar "toStr") (EVar "mid")) (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "names"))))
(DFunDef false "toInitModule" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad init-order module: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toDeclFacts" (TyFun (TyCon "SExp") (TyCon "DeclFacts")))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PVar "reqs") (PVar "sups") (PVar "results") (PVar "outcome") (PVar "externs") (PVar "manifests") (PVar "origins") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "init-order"))) (PVar "rows"))))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EVar "reqs") (EVar "sups") (EVar "results") (EVar "outcome") (EVar "externs") (EVar "manifests") (EVar "origins"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factInitOrder" (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "toInitModule")) (EVar "rows")))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PVar "reqs") (PVar "sups") (PVar "results") (PVar "outcome") (PVar "externs") (PVar "manifests") (PVar "origins"))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EVar "reqs") (EVar "sups") (EVar "results") (EVar "outcome") (EVar "externs") (EVar "manifests"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EApp (EVar "toOrigins") (EVar "origins")))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome") (PVar "externs") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "manifests"))) (PVar "manifests"))))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EApp (EVar "SList") (EVar "reqs")) (EApp (EVar "SList") (EVar "sups")) (EApp (EVar "SList") (EVar "results")) (EVar "outcome") (EVar "externs"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factManifests" (EApp (EApp (EVar "map") (EVar "toManifest")) (EVar "manifests"))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EVar "map") (EVar "toMethodResult")) (EVar "results"))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome"))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EVar "map") (EVar "toMethodResult")) (EVar "results"))) (fa "factEntryOutcome" (EApp (EVar "Some") (EApp (EVar "toEntryOutcome") (EVar "outcome")))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "externs"))) (PVar "rows"))))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EVar "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EVar "map") (EVar "toMethodResult")) (EVar "results"))) (fa "factEntryOutcome" (EMatch (EVar "outcome") (arm (PCon "SAtom" (PLit (LString "none"))) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "toEntryOutcome") (EVar "outcome")))))) (fa "factExterns" (EApp (EVar "externFactIndex") (EApp (EApp (EVar "map") (EVar "toExtern")) (EVar "rows")))))))
(DFunDef false "toDeclFacts" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration facts: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toMethodResult" (TyFun (TyCon "SExp") (TyCon "MethodResultFact")))
(DFunDef false "toMethodResult" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "mr"))) (PList (PVar "iface") (PVar "method") (PVar "returnsHead") (PCon "SList" (PVar "positions")) (PVar "arity"))))) (ERecordCreate "MethodResultFact" ((fa "iface" (EApp (EVar "toStr") (EVar "iface"))) (fa "method" (EApp (EVar "toStr") (EVar "method"))) (fa "returnsHead" (EApp (EVar "toBool") (EVar "returnsHead"))) (fa "callbackPositions" (EApp (EApp (EVar "map") (EVar "toInt")) (EVar "positions"))) (fa "valueArity" (EApp (EVar "toInt") (EVar "arity"))))))
(DFunDef false "toMethodResult" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad method result fact: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toEntryOutcome" (TyFun (TyCon "SExp") (TyCon "EntryFact")))
(DFunDef false "toEntryOutcome" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "entry"))) (PList (PVar "unit") (PVar "float"))))) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EApp (EVar "toBool") (EVar "unit"))) (fa "entryMainIsFloat" (EApp (EVar "toBool") (EVar "float"))))))
(DFunDef false "toEntryOutcome" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad entry outcome: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFactPair" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "toFactPair" ((PVar "tag") (PAs "row" (PCon "SList" (PCons (PCon "SAtom" (PVar "t")) (PList (PVar "key") (PVar "n")))))) (EIf (EBinOp "==" (EVar "t") (EVar "tag")) (ETuple (EApp (EVar "toStr") (EVar "key")) (EApp (EVar "toInt") (EVar "n"))) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration fact: ")) (EApp (EVar "sexprToStr") (EVar "row"))))))
(DFunDef false "toFactPair" (PWild (PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration fact: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toMethodContext" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "toMethodContext" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "mc"))) (PList (PVar "key") (PVar "n"))))) (ETuple (EApp (EVar "toStr") (EVar "key")) (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toMethodContext" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad method context: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "sexprToStr" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "sexprToStr" ((PCon "SAtom" (PVar "s"))) (EVar "s"))
(DFunDef false "sexprToStr" ((PCon "SList" (PVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSexps") (EVar "xs"))) (ELit (LString ")"))))
(DTypeSig false "joinSexps" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "String")))
(DFunDef false "joinSexps" ((PList)) (ELit (LString "")))
(DFunDef false "joinSexps" ((PList (PVar "x"))) (EApp (EVar "sexprToStr") (EVar "x")))
(DFunDef false "joinSexps" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sexprToStr") (EVar "x")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinSexps") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "toExtern" (TyFun (TyCon "SExp") (TyCon "ExternDeclFact")))
(DFunDef false "toExtern" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "extern"))) (PList (PVar "symbol") (PVar "origin") (PVar "name") (PVar "binding") (PCon "SList" (PVar "hosts")) (PVar "abi") (PVar "provenance"))))) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EApp (EVar "toStr") (EVar "symbol"))) (fa "originModule" (EApp (EVar "toStr") (EVar "origin"))) (fa "declaredName" (EApp (EVar "toStr") (EVar "name"))) (fa "bindingKind" (EMatch (EVar "binding") (arm (PCon "SAtom" (PLit (LString "foreign"))) () (EVar "ForeignBinding")) (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "runtime"))) (PVar "key"))) () (EApp (EVar "RuntimeBinding") (EApp (EVar "toStr") (EVar "key")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern binding")))))) (fa "hostBindings" (EApp (EApp (EVar "map") (EVar "toExternHost")) (EVar "hosts"))) (fa "callableShape" (EApp (EVar "toShape") (EVar "abi"))) (fa "provenance" (EMatch (EVar "provenance") (arm (PCon "SAtom" (PLit (LString "checked"))) () (EVar "CheckedSource")) (arm (PCon "SAtom" (PLit (LString "raw"))) () (EVar "RawSource")) (arm (PCon "SAtom" (PLit (LString "no-source-signature"))) () (EVar "NoSourceSignature")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern provenance")))))))))
(DFunDef false "toExtern" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern declaration"))))
(DTypeSig false "toExternHost" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "toExternHost" ((PCon "SList" (PList (PVar "host") (PVar "symbol")))) (ETuple (EApp (EVar "toStr") (EVar "host")) (EApp (EVar "toStr") (EVar "symbol"))))
(DFunDef false "toExternHost" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern host binding"))))
(DTypeSig false "toShape" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyCon "CallableShape"))))
(DFunDef false "toShape" ((PCon "SAtom" (PLit (LString "missing-abi")))) (EVar "None"))
(DFunDef false "toShape" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "abi"))) (PList (PVar "written") (PVar "core") (PCon "SList" (PVar "params")) (PVar "result") (PVar "signature"))))) (EApp (EVar "Some") (ERecordCreate "CallableShape" ((fa "writtenValueArity" (EApp (EVar "toInt") (EVar "written"))) (fa "loweredCoreArity" (EApp (EVar "toInt") (EVar "core"))) (fa "parameterHeads" (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "params"))) (fa "resultHead" (EApp (EVar "toStr") (EVar "result"))) (fa "canonicalSignature" (EApp (EVar "toStr") (EVar "signature")))))))
(DFunDef false "toShape" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern ABI"))))
(DTypeSig false "toManifest" (TyFun (TyCon "SExp") (TyCon "CapabilityManifest")))
(DFunDef false "toManifest" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "manifest"))) (PCons (PVar "mid") (PCons (PVar "binding") (PCons (PVar "protocol") (PCons (PCon "SList" (PVar "atoms")) (PVar "rest")))))))) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (EApp (EVar "toStr") (EVar "mid"))) (fa "binding" (EApp (EVar "toStr") (EVar "binding")))))) (fa "protocol" (EMatch (EVar "protocol") (arm (PCon "SAtom" (PLit (LString "host"))) () (EVar "HostInvocation")) (arm (PCon "SAtom" (PLit (LString "executed"))) () (EVar "ExecutedMain")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest protocol"))))))))) (fa "atoms" (EApp (EApp (EVar "map") (EVar "toFrozenAtom")) (EVar "atoms"))) (fa "unanswered" (EMatch (EVar "rest") (arm (PList (PCon "SList" (PVar "goals")) PWild) () (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "goals"))) (arm PWild () (EListLit)))) (fa "answered" (EMatch (EVar "rest") (arm (PList PWild (PCon "SList" (PVar "goals"))) () (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "goals"))) (arm PWild () (EListLit)))))))
(DFunDef false "toManifest" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFrozenAtom" (TyFun (TyCon "SExp") (TyCon "FrozenAtom")))
(DFunDef false "toFrozenAtom" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "atom"))) (PVar "label") (PVar "origin") (PVar "top") (PVar "authority")))) (ERecordCreate "FrozenAtom" ((fa "label" (EApp (EVar "toStr") (EVar "label"))) (fa "origin" (EMatch (EVar "origin") (arm (PCon "SAtom" (PLit (LString "builtin"))) () (EVar "OriginBuiltin")) (arm (PCon "SAtom" (PLit (LString "unresolved"))) () (EVar "OriginUnresolved")) (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid"))) () (EApp (EVar "OriginModule") (EApp (EVar "toStr") (EVar "mid")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest origin")))))) (fa "domainTop" (EApp (EVar "toManifestParam") (EVar "top"))) (fa "authority" (EApp (EVar "toFrozenAuthority") (EVar "authority"))))))
(DFunDef false "toFrozenAtom" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest atom: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFrozenAuthority" (TyFun (TyCon "SExp") (TyCon "FrozenAuthority")))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "const"))) (PVar "value")))) (EApp (EVar "FrozenConst") (EApp (EVar "toManifestParam") (EVar "value"))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "var"))) (PVar "id") (PVar "top") (PVar "pattern") (PVar "name")))) (EApp (EVar "FrozenVar") (ERecordCreate "FrozenVariable" ((fa "localId" (EApp (EVar "toInt") (EVar "id"))) (fa "domainTop" (EApp (EVar "toManifestParam") (EVar "top"))) (fa "patternOnly" (EApp (EVar "toBool") (EVar "pattern"))) (fa "sourceName" (EApp (EVar "toManifestString") (EVar "name")))))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "join"))) (PVar "members")))) (EApp (EVar "FrozenJoin") (EApp (EApp (EVar "map") (EVar "toFrozenAuthority")) (EVar "members"))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "product"))) (PVar "axes")))) (EApp (EVar "FrozenProduct") (EApp (EApp (EVar "map") (ELam ((PVar "axis")) (EMatch (EVar "axis") (arm (PCon "SList" (PList (PVar "name") (PVar "authority"))) () (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toFrozenAuthority") (EVar "authority")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad frozen product axis"))))))) (EVar "axes"))))
(DFunDef false "toFrozenAuthority" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad frozen authority: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toManifestParam" (TyFun (TyCon "SExp") (TyCon "Param")))
(DFunDef false "toManifestParam" ((PCon "SAtom" (PLit (LString "unit")))) (EVar "PUnit"))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "prefix"))) (PVar "value")))) (EApp (EVar "PPrefix") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "path"))) (PVar "value")))) (EApp (EVar "PPath") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "program"))) (PVar "value")))) (EApp (EVar "PProgram") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "set"))) (PCon "SAtom" (PLit (LString "none")))))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "set"))) (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "some"))) (PVar "members")))))) (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "toStr")) (EVar "members")))))
(DFunDef false "toManifestParam" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "axes"))) (PVar "axes")))) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (ELam ((PVar "axis")) (EMatch (EVar "axis") (arm (PCon "SList" (PList (PVar "name") (PVar "value"))) () (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toManifestParam") (EVar "value")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest domain axis"))))))) (EVar "axes"))))
(DFunDef false "toManifestParam" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest parameter: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toManifestString" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "toManifestString" ((PCon "SAtom" (PLit (LString "none")))) (EVar "None"))
(DFunDef false "toManifestString" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "some"))) (PVar "value")))) (EApp (EVar "Some") (EApp (EVar "toStr") (EVar "value"))))
(DFunDef false "toManifestString" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest string: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true) (mem "FrozenAuthority" true) (mem "FrozenVariable" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externFactIndex" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" true) (mem "Route" true) (mem "Loc" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternBindingKind" true) (mem "ExternProvenance" true))))
(DUse false (UseGroup ("types" "runtime_abi_types") ((mem "CallableShape" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omLookup" false) (mem "omInsert" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "ImplSym" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "MethodResultFact" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "mapProgramBinders" false) (mem "withBinderRows" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" false) (mem "runtimeTypeFromName" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseAlias ("int") "Int"))
(DData Public "SToken" () ((variant "TOpen" (ConPos)) (variant "TClose" (ConPos)) (variant "TAtom" (ConPos (TyCon "String")))) ())
(DTypeSig false "tokenize" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "SToken"))))
(DFunDef false "tokenize" ((PVar "s")) (EApp (EApp (EVar "tokFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "buildSlice" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "buildSlice" ((PVar "cs") (PVar "i") (PVar "end")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "sliceChars") (EVar "cs")) (EVar "i")) (EVar "end"))))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sliceChars" ((PVar "cs") (PVar "i0") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "charToStr") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isSpaceChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpaceChar" ((PLit (LChar " "))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\n"))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\t"))) (EVar "True"))
(DFunDef false "isSpaceChar" ((PLit (LChar "\r"))) (EVar "True"))
(DFunDef false "isSpaceChar" (PWild) (EVar "False"))
(DTypeSig false "tokFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "tokFrom" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "::" (EVar "TOpen") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "::" (EVar "TClose") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EListLit)) (EIf (EApp (EVar "isSpaceChar") (EVar "c")) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "tokWord") (EVar "cs")) (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tokWord" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "SToken"))))))
(DFunDef false "tokWord" ((PVar "cs") (PVar "start") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EBinOp "::" (EVar "TOpen") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EBinOp "::" (EVar "TClose") (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EApp (EVar "isSpaceChar") (EVar "c")) (EBinOp "::" (EApp (EVar "TAtom") (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EVar "start")) (EVar "i"))) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "tokQuoted" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "SToken"))))))
(DFunDef false "tokQuoted" ((PVar "cs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit (EApp (EVar "TAtom") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "acc")))) (ELit (LString "\""))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "::" (EApp (EVar "TAtom") (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EVar "reverseL") (EVar "acc")))) (ELit (LString "\"")))) (EApp (EApp (EVar "tokFrom") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "cs")))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "::" (EApp (EVar "escPair") (EVar "next")) (EVar "acc"))))) (EApp (EApp (EApp (EVar "tokQuoted") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "charToStr") (EVar "c")) (EVar "acc"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "escPair" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escPair" ((PLit (LChar "n"))) (ELit (LString "\\n")))
(DFunDef false "escPair" ((PLit (LChar "t"))) (ELit (LString "\\t")))
(DFunDef false "escPair" ((PLit (LChar "r"))) (ELit (LString "\\r")))
(DFunDef false "escPair" ((PLit (LChar "\""))) (ELit (LString "\\\"")))
(DFunDef false "escPair" ((PLit (LChar "\\"))) (ELit (LString "\\\\")))
(DFunDef false "escPair" ((PVar "c")) (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "charToStr") (EVar "c"))))
(DData Public "SExp" () ((variant "SAtom" (ConPos (TyCon "String"))) (variant "SList" (ConPos (TyApp (TyCon "List") (TyCon "SExp"))))) ())
(DTypeSig false "parseSexp" (TyFun (TyApp (TyCon "List") (TyCon "SToken")) (TyTuple (TyCon "SExp") (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "parseSexp" ((PCons (PCon "TOpen") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "children") (PVar "rest2")) (EApp (EVar "parseList") (EVar "rest"))) (DoExpr (ETuple (EApp (EVar "SList") (EVar "children")) (EVar "rest2")))))
(DFunDef false "parseSexp" ((PCons (PCon "TAtom" (PVar "s")) (PVar "rest"))) (ETuple (EApp (EVar "SAtom") (EVar "s")) (EVar "rest")))
(DFunDef false "parseSexp" ((PCons (PCon "TClose") PWild)) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: unexpected ')'"))))
(DFunDef false "parseSexp" ((PList)) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: unexpected end of input"))))
(DTypeSig false "parseList" (TyFun (TyApp (TyCon "List") (TyCon "SToken")) (TyTuple (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SToken")))))
(DFunDef false "parseList" ((PCons (PCon "TClose") (PVar "rest"))) (ETuple (EListLit) (EVar "rest")))
(DFunDef false "parseList" ((PVar "ts")) (EBlock (DoLet false false (PTuple (PVar "s") (PVar "rest")) (EApp (EVar "parseSexp") (EVar "ts"))) (DoLet false false (PTuple (PVar "more") (PVar "rest2")) (EApp (EVar "parseList") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "s") (EVar "more")) (EVar "rest2")))))
(DTypeSig false "parseAll" (TyFun (TyCon "String") (TyCon "SExp")))
(DFunDef false "parseAll" ((PVar "s")) (EMatch (EApp (EVar "parseSexp") (EApp (EVar "tokenize") (EVar "s"))) (arm (PTuple (PVar "sexp") PWild) () (EVar "sexp"))))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "s") (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "unqFrom") (EVar "cs")) (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))
(DTypeSig false "unqFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unqFrom" ((PVar "cs") (PVar "i0") (PVar "lim")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "lim")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "lim"))) (EMatch (EApp (EApp (EApp (EVar "unescBraced") (EVar "cs")) (EVar "i")) (EVar "lim")) (arm (PCon "Some" (PTuple (PVar "str") (PVar "j"))) () (EBinOp "::" (EVar "str") (EApp (EVar "go") (EVar "j")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs"))) (DoExpr (EBinOp "::" (EApp (EVar "unescOne") (EVar "next")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))))))) (EBinOp "::" (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "unescBraced" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "unescBraced" ((PVar "cs") (PVar "i") (PVar "lim")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "lim")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "cs")) (ELit (LChar "u")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "cs")) (ELit (LChar "{")))) (EBlock (DoLet false false (PVar "close") (EApp (EApp (EApp (EVar "hexRunEnd") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "lim"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "close") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EBinOp "<" (EVar "close") (EVar "lim"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "close")) (EVar "cs")) (ELit (LChar "}")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "buildSlice") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "close")))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "charFromCode") (EVar "code"))) (ELam ((PVar "ch")) (EApp (EVar "Some") (ETuple (EApp (EVar "charToStr") (EVar "ch")) (EBinOp "+" (EVar "close") (ELit (LInt 1))))))))) (EVar "None")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexRunEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hexRunEnd" ((PVar "cs") (PVar "j0") (PVar "lim")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EVar "lim")) (EVar "lim") (EIf (EApp (EVar "isHexDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "j") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "unescOne" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "unescOne" ((PLit (LChar "n"))) (ELit (LString "\n")))
(DFunDef false "unescOne" ((PLit (LChar "t"))) (ELit (LString "\t")))
(DFunDef false "unescOne" ((PLit (LChar "r"))) (ELit (LString "\r")))
(DFunDef false "unescOne" ((PLit (LChar "\""))) (ELit (LString "\"")))
(DFunDef false "unescOne" ((PLit (LChar "\\"))) (ELit (LString "\\")))
(DFunDef false "unescOne" ((PLit (LChar "0"))) (ELit (LString "\0")))
(DFunDef false "unescOne" ((PVar "c")) (EApp (EVar "charToStr") (EVar "c")))
(DTypeSig false "toStr" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "toStr" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "unquote") (EVar "s")))
(DFunDef false "toStr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected atom, got list: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toBool" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "toBool" ((PCon "SAtom" (PLit (LString "true")))) (EVar "True"))
(DFunDef false "toBool" ((PCon "SAtom" (PLit (LString "false")))) (EVar "False"))
(DFunDef false "toBool" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected bool: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "parseIntStr" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "parseIntStr" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: empty int"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EVar "negDigits") (EVar "cs")) (ELit (LInt 1))) (EVar "n")) (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EApp (EApp (EApp (EApp (EVar "negDigits") (EVar "cs")) (ELit (LInt 0))) (EVar "n")) (ELit (LInt 0)))))))))
(DTypeSig false "negDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "negDigits" ((PVar "cs") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "charCode") (ELit (LChar "0")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "toInt" (TyFun (TyCon "SExp") (TyCon "Int")))
(DFunDef false "toInt" ((PCon "SAtom" (PVar "s"))) (EApp (EVar "parseIntStr") (EVar "s")))
(DFunDef false "toInt" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: expected int atom: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toLit" (TyFun (TyCon "SExp") (TyCon "Lit")))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LInt"))) (PList (PVar "n"))))) (EApp (EVar "LInt") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LFloat"))) (PList (PCon "SAtom" (PVar "f")))))) (EMatch (EApp (EVar "stringToFloat") (EVar "f")) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "LFloat") (EVar "x"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad float"))))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LString"))) (PList (PVar "s"))))) (EApp (EVar "LString") (EApp (EVar "toStr") (EVar "s"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LChar"))) (PList (PVar "c"))))) (EApp (EVar "LChar") (EApp (EVar "toStr") (EVar "c"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LByte"))) (PList (PVar "n"))))) (EApp (EVar "LByte") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LBool"))) (PList (PVar "b"))))) (EApp (EVar "LBool") (EApp (EVar "toBool") (EVar "b"))))
(DFunDef false "toLit" ((PCon "SAtom" (PLit (LString "LUnit")))) (EVar "LUnit"))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LU64"))) (PList (PVar "hi") (PVar "lo"))))) (EApp (EApp (EVar "LU64") (EApp (EVar "toInt") (EVar "hi"))) (EApp (EVar "toInt") (EVar "lo"))))
(DFunDef false "toLit" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "LI64"))) (PList (PVar "hi") (PVar "lo"))))) (EApp (EApp (EVar "LI64") (EApp (EVar "toInt") (EVar "hi"))) (EApp (EVar "toInt") (EVar "lo"))))
(DFunDef false "toLit" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Lit: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRecPatField" (TyFun (TyCon "SExp") (TyCon "RecPatField")))
(DFunDef false "toRecPatField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "rf"))) (PList (PVar "f") (PCon "SAtom" (PLit (LString "None"))))))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EApp (EVar "toStr") (EVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EVar "None")))
(DFunDef false "toRecPatField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "rf"))) (PList (PVar "f") (PVar "p"))))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EApp (EVar "toStr") (EVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "Some") (EApp (EVar "toPat") (EVar "p")))))
(DFunDef false "toRecPatField" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad RecPatField: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toPat" (TyFun (TyCon "SExp") (TyCon "Pat")))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PVar"))) (PList (PVar "n"))))) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "toStr") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))
(DFunDef false "toPat" ((PCon "SAtom" (PLit (LString "PWild")))) (EVar "PWild"))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PLit"))) (PList (PVar "l"))))) (EApp (EVar "PLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PCon"))) (PCons (PVar "name") (PVar "args"))))) (EApp (EApp (EApp (EVar "PCon") (EApp (EVar "toStr") (EVar "name"))) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "args"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PCons"))) (PList (PVar "h") (PVar "t"))))) (EApp (EApp (EVar "PCons") (EApp (EVar "toPat") (EVar "h"))) (EApp (EVar "toPat") (EVar "t"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PTuple"))) (PVar "ps")))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PList"))) (PVar "ps")))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PAs"))) (PList (PVar "n") (PVar "p"))))) (EApp (EApp (EApp (EApp (EVar "PAs") (EApp (EVar "toStr") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EApp (EVar "toPat") (EVar "p"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PRng"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "toLit") (EVar "lo"))) (EApp (EVar "toLit") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "PRec"))) (PList (PVar "name") (PCon "SList" (PVar "fields")) (PVar "rest"))))) (EApp (EApp (EApp (EApp (EVar "PRec") (EApp (EVar "toStr") (EVar "name"))) (EVar "OriginUnresolved")) (EApp (EApp (EMethodRef "map") (EVar "toRecPatField")) (EVar "fields"))) (EApp (EVar "toBool") (EVar "rest"))))
(DFunDef false "toPat" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "POr"))) (PVar "ps")))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "ps"))))
(DFunDef false "toPat" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Pat: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toAddr" (TyFun (TyCon "SExp") (TyCon "Addr")))
(DFunDef false "toAddr" ((PCon "SAtom" (PLit (LString "AGlobal")))) (EVar "AGlobal"))
(DFunDef false "toAddr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ALocal"))) (PList (PVar "frame") (PVar "slot"))))) (EApp (EApp (EVar "ALocal") (EApp (EVar "toInt") (EVar "frame"))) (EApp (EVar "toInt") (EVar "slot"))))
(DFunDef false "toAddr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Addr: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRoute" (TyFun (TyCon "SExp") (TyCon "Route")))
(DFunDef false "toRoute" ((PCon "SAtom" (PLit (LString "RNone")))) (EVar "RNone"))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RKey"))) (PList (PVar "k"))))) (EApp (EApp (EApp (EVar "instanceRoute") (EApp (EVar "toStr") (EVar "k"))) (EListLit)) (EListLit)))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RDict"))) (PList (PVar "d"))))) (EApp (EVar "RDict") (EApp (EVar "toStr") (EVar "d"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RDictFwd"))) (PList (PVar "d"))))) (EApp (EVar "RDictFwd") (EApp (EVar "toStr") (EVar "d"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RScalar"))) (PList (PVar "s"))))) (EApp (EVar "RScalar") (EApp (EVar "toStr") (EVar "s"))))
(DFunDef false "toRoute" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "RProj"))) (PCons (PVar "r") (PVar "path"))))) (EApp (EApp (EVar "RProj") (EApp (EVar "toRoute") (EVar "r"))) (EApp (EApp (EMethodRef "map") (EVar "toInt")) (EVar "path"))))
(DFunDef false "toRoute" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad Route: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCField" (TyFun (TyCon "SExp") (TyCon "CField")))
(DFunDef false "toCField" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "cf"))) (PList (PVar "name") (PVar "o") (PVar "e"))))) (EApp (EApp (EApp (EVar "CField") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "o"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCField" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CField: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCGuard" (TyFun (TyCon "SExp") (TyCon "CGuard")))
(DFunDef false "toCGuard" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CGBool"))) (PList (PVar "e"))))) (EApp (EVar "CGBool") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCGuard" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CGBind"))) (PList (PVar "p") (PVar "e"))))) (EApp (EApp (EVar "CGBind") (EApp (EVar "toPat") (EVar "p"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCGuard" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CGuard: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toArm" (TyFun (TyCon "SExp") (TyCon "CArm")))
(DFunDef false "toArm" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "arm"))) (PList (PVar "pat") (PCon "SList" (PVar "guards")) (PVar "body"))))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "toPat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EVar "toCGuard")) (EVar "guards"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toArm" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "armalt"))) (PList (PVar "pat") (PCon "SList" (PVar "guards")) (PVar "owner"))))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EVar "toPat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EVar "toCGuard")) (EVar "guards"))) (EApp (EVar "toInt") (EVar "owner"))))
(DFunDef false "toArm" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CArm: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCStmt" (TyFun (TyCon "SExp") (TyCon "CStmt")))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSExpr"))) (PList (PVar "e"))))) (EApp (EVar "CSExpr") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSLet"))) (PList (PVar "isRec") (PVar "pat") (PVar "e"))))) (EApp (EApp (EApp (EVar "CSLet") (EApp (EVar "toBool") (EVar "isRec"))) (EApp (EVar "toPat") (EVar "pat"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CSAssign"))) (PList (PVar "x") (PVar "e"))))) (EApp (EApp (EVar "CSAssign") (EApp (EVar "toStr") (EVar "x"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCStmt" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CStmt: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCHead" (TyFun (TyCon "SExp") (TyCon "CHead")))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HCon"))) (PList (PVar "name") (PVar "arity"))))) (EApp (EApp (EVar "HCon") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HTuple"))) (PList (PVar "arity"))))) (EApp (EVar "HTuple") (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HCons")))) (EVar "HCons"))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HNil")))) (EVar "HNil"))
(DFunDef false "toCHead" ((PCon "SAtom" (PLit (LString "HUnit")))) (EVar "HUnit"))
(DFunDef false "toCHead" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "HLit"))) (PList (PVar "l"))))) (EApp (EVar "HLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toCHead" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CHead: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCTree" (TyFun (TyCon "SExp") (TyCon "CTree")))
(DFunDef false "toCTree" ((PCon "SAtom" (PLit (LString "CTFail")))) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTLeaf"))) (PList (PVar "i"))))) (EApp (EVar "CTLeaf") (EApp (EVar "toInt") (EVar "i"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTGuard"))) (PList (PVar "i") (PVar "fail"))))) (EApp (EApp (EVar "CTGuard") (EApp (EVar "toInt") (EVar "i"))) (EApp (EVar "toCTree") (EVar "fail"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTSwitch"))) (PList (PCon "SList" (PVar "branches")) (PVar "dflt"))))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EVar "toCTBranch")) (EVar "branches"))) (EApp (EVar "toCTree") (EVar "dflt"))))
(DFunDef false "toCTree" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTDrop"))) (PList (PVar "tree"))))) (EApp (EVar "CTDrop") (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCTree" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CTree: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCTBranch" (TyFun (TyCon "SExp") (TyCon "CTBranch")))
(DFunDef false "toCTBranch" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTBranch"))) (PList (PVar "head") (PVar "tree"))))) (EApp (EApp (EVar "CTBranch") (EApp (EVar "toCHead") (EVar "head"))) (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCTBranch" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CTBranch: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCallMode" (TyFun (TyCon "SExp") (TyCon "CallMode")))
(DFunDef false "toCallMode" ((PCon "SAtom" (PLit (LString "CallExact")))) (EVar "CallExact"))
(DFunDef false "toCallMode" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CallPartial"))) (PList (PVar "n"))))) (EApp (EVar "CallPartial") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toCallMode" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CallOver"))) (PList (PVar "n"))))) (EApp (EVar "CallOver") (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toCallMode" ((PCon "SAtom" (PLit (LString "CallDynamic")))) (EVar "CallDynamic"))
(DFunDef false "toCallMode" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CallMode: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCExpr" (TyFun (TyCon "SExp") (TyCon "CExpr")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLit"))) (PList (PVar "l"))))) (EApp (EVar "CLit") (EApp (EVar "toLit") (EVar "l"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CVar"))) (PList (PVar "name") (PVar "addr"))))) (EApp (EApp (EVar "CVar") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toAddr") (EVar "addr"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CApp"))) (PList (PVar "f") (PCon "SList" (PVar "args")) (PVar "mode") (PVar "tailPos"))))) (EApp (EApp (EApp (EVar "CApp") (EApp (EVar "toCExpr") (EVar "f"))) (EApp (EApp (EMethodRef "map") (EVar "toCExpr")) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EApp (EVar "toCallMode") (EVar "mode"))) (EApp (EVar "toBool") (EVar "tailPos"))) (EVar "noDeclLoc"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLam"))) (PList (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EVar "CLam") (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLet"))) (PList (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))))) (EApp (EApp (EApp (EApp (EVar "CLet") (EApp (EVar "toBool") (EVar "isRec"))) (EApp (EVar "toPat") (EVar "pat"))) (EApp (EVar "toCExpr") (EVar "e1"))) (EApp (EVar "toCExpr") (EVar "e2"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CLetGroup"))) (PList (PCon "SList" (PVar "binds")) (PVar "body"))))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EVar "toCBind")) (EVar "binds"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CMatch"))) (PCons (PVar "scrut") (PVar "arms"))))) (EApp (EApp (EVar "CMatch") (EApp (EVar "toCExpr") (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EVar "toArm")) (EVar "arms"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CDecision"))) (PList (PVar "scrut") (PCon "SList" (PVar "arms")) (PVar "tree"))))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EVar "toCExpr") (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EVar "toArm")) (EVar "arms"))) (EApp (EVar "toCTree") (EVar "tree"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CIf"))) (PList (PVar "c") (PVar "t") (PVar "e"))))) (EApp (EApp (EApp (EVar "CIf") (EApp (EVar "toCExpr") (EVar "c"))) (EApp (EVar "toCExpr") (EVar "t"))) (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBinPrim"))) (PList (PVar "op") (PVar "l") (PVar "r"))))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "l"))) (EApp (EVar "toCExpr") (EVar "r"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBinPrim"))) (PList (PVar "op") (PVar "l") (PVar "r") (PVar "tag"))))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "l"))) (EApp (EVar "toCExpr") (EVar "r"))) (EApp (EVar "toStr") (EVar "tag"))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CUnOp"))) (PList (PVar "op") (PVar "e"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "e"))) (ELit (LString ""))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CUnOp"))) (PList (PVar "op") (PVar "e") (PVar "tag"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EApp (EVar "toStr") (EVar "op"))) (EApp (EVar "toCExpr") (EVar "e"))) (EApp (EVar "toStr") (EVar "tag"))) (EVar "noDeclLoc")))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CTuple"))) (PVar "es")))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CList"))) (PVar "es")))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRecord"))) (PCons (PVar "name") (PVar "fields"))))) (EApp (EApp (EVar "CRecord") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CFieldAccess"))) (PList (PVar "e") (PVar "f") (PVar "n") (PVar "o"))))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EVar "toCExpr") (EVar "e"))) (EApp (EVar "toStr") (EVar "f"))) (EApp (EVar "toStr") (EVar "n"))) (EApp (EVar "toInt") (EVar "o"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRecordUpdate"))) (PCons (PVar "name") (PCons (PVar "base") (PVar "fields")))))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toCExpr") (EVar "base"))) (EApp (EApp (EMethodRef "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CVariantUpdate"))) (PCons (PVar "con") (PCons (PVar "base") (PVar "fields")))))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EApp (EVar "toStr") (EVar "con"))) (EApp (EVar "toCExpr") (EVar "base"))) (EApp (EApp (EMethodRef "map") (EVar "toCField")) (EVar "fields"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CArray"))) (PVar "es")))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EVar "toCExpr")) (EVar "es"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRangeList"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EVar "toCExpr") (EVar "lo"))) (EApp (EVar "toCExpr") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CRangeArray"))) (PList (PVar "lo") (PVar "hi") (PVar "incl"))))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EVar "toCExpr") (EVar "lo"))) (EApp (EVar "toCExpr") (EVar "hi"))) (EApp (EVar "toBool") (EVar "incl"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBlock"))) (PVar "stmts")))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EVar "toCStmt")) (EVar "stmts"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CMethod"))) (PList (PVar "name") (PVar "iface") (PVar "arity") (PVar "route") (PCon "SList" (PVar "implRoutes")) (PCon "SList" (PVar "methRoutes")))))) (EApp (EApp (EVar "CMethod") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EApp (EVar "toStr") (EVar "iface"))) (EApp (EVar "toInt") (EVar "arity"))) (EApp (EVar "toRoute") (EVar "route"))) (EApp (EApp (EMethodRef "map") (EVar "toRoute")) (EVar "implRoutes"))) (EApp (EApp (EMethodRef "map") (EVar "toRoute")) (EVar "methRoutes")))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CDict"))) (PList (PVar "name") (PCon "SList" (PVar "routes")))))) (EApp (EApp (EVar "CDict") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "toRoute")) (EVar "routes"))))
(DFunDef false "toCExpr" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CStatic"))) (PList (PVar "e"))))) (EApp (EVar "CStatic") (EApp (EVar "toCExpr") (EVar "e"))))
(DFunDef false "toCExpr" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CExpr: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCClause" (TyFun (TyCon "SExp") (TyCon "CClause")))
(DFunDef false "toCClause" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CClause"))) (PList (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCClause" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CClause: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCBind" (TyFun (TyCon "SExp") (TyCon "CBind")))
(DFunDef false "toCBind" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CBind"))) (PCons (PVar "name") (PVar "clauses"))))) (EApp (EApp (EApp (EApp (EVar "CBind") (EApp (EVar "toStr") (EVar "name"))) (EApp (EApp (EMethodRef "map") (EVar "toCClause")) (EVar "clauses"))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DFunDef false "toCBind" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CBind: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toImplSym" (TyFun (TyCon "SExp") (TyCon "ImplSym")))
(DFunDef false "toImplSym" ((PCon "SList" (PList (PVar "tag") (PVar "ifaceTag") (PVar "keyTag")))) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "ifaceTag"))) (EApp (EVar "toStr") (EVar "keyTag"))))
(DFunDef false "toImplSym" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ImplSym: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCImplBody" (TyFun (TyCon "SExp") (TyCon "CImplBody")))
(DFunDef false "toCImplBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplTagged"))) (PList (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PCon "SList" (PVar "positions")) (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toStr") (EVar "iface"))) (EApp (EVar "toImplSym") (EVar "sym"))) (EApp (EApp (EMethodRef "map") (EVar "toInt")) (EVar "positions"))) (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCImplBody" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplDefault"))) (PList (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PCon "SList" (PVar "positions")) (PCon "SList" (PVar "pats")) (PVar "body"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EApp (EVar "toStr") (EVar "ifaceId"))) (EApp (EVar "toStr") (EVar "tag"))) (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toImplSym") (EVar "sym"))) (EApp (EApp (EMethodRef "map") (EVar "toInt")) (EVar "positions"))) (EApp (EApp (EMethodRef "map") (EVar "toPat")) (EVar "pats"))) (EApp (EVar "toCExpr") (EVar "body"))))
(DFunDef false "toCImplBody" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CImplBody: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCImplEntry" (TyFun (TyCon "SExp") (TyCon "CImplEntry")))
(DFunDef false "toCImplEntry" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CImplEntry"))) (PList (PVar "name") (PVar "score") (PVar "declared") (PVar "body"))))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EApp (EVar "toStr") (EVar "name"))) (EApp (EVar "toInt") (EVar "score"))) (EApp (EVar "toInt") (EVar "declared"))) (EApp (EVar "toCImplBody") (EVar "body"))))
(DFunDef false "toCImplEntry" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CImplEntry: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCtorArity" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "toCtorArity" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ca"))) (PList (PVar "name") (PVar "arity"))))) (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toInt") (EVar "arity"))))
(DFunDef false "toCtorArity" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ctor-arity: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toCtorType" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "toCtorType" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ct"))) (PList (PVar "ctor") (PVar "ty"))))) (ETuple (EApp (EVar "toStr") (EVar "ctor")) (EApp (EVar "toStr") (EVar "ty"))))
(DFunDef false "toCtorType" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad ctor-type: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig true "parseCProgram" (TyFun (TyCon "String") (TyCon "CProgram")))
(DFunDef false "parseCProgram" ((PVar "s")) (EMatch (EApp (EVar "parseAll") (EVar "s")) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls"))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EListLit)) (EVar "noDeclFacts"))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx"))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "noDeclFacts"))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx")) (PVar "facts")))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EApp (EVar "toDeclFacts") (EVar "facts")))) (arm (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "CProgram"))) (PList (PCon "SList" (PVar "binds")) (PCon "SList" (PVar "ctorArities")) (PCon "SList" (PVar "ctorTypes")) (PCon "SList" (PVar "impls")) (PCon "SList" (PVar "mctx")) (PVar "facts") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "binder-types"))) (PVar "items")))))) () (EApp (EApp (EVar "restoreBinders") (EVar "items")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EApp (EVar "toDeclFacts") (EVar "facts"))))) (arm (PVar "other") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad CProgram: ")) (EApp (EVar "sexprToStr") (EVar "other")))))))
(DTypeSig false "buildProgram" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "DeclFacts") (TyCon "CProgram"))))))))
(DFunDef false "buildProgram" ((PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EVar "toCBind")) (EVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "toCtorArity")) (EVar "ctorArities"))) (EApp (EApp (EMethodRef "map") (EVar "toCtorType")) (EVar "ctorTypes"))) (EApp (EApp (EMethodRef "map") (EVar "toCImplEntry")) (EVar "impls"))) (EApp (EApp (EMethodRef "map") (EVar "toMethodContext")) (EVar "mctx"))) (EVar "facts")))
(DTypeSig false "restoreBinders" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "restoreBinders" ((PVar "items") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "BM.fromList") (EApp (EApp (EMethodRef "map") (EVar "toBinderRow")) (EApp (EApp (EMethodRef "filter") (EVar "isRowItem")) (EVar "items"))))) (DoLet false false (PVar "queue") (EApp (EVar "Ref") (EApp (EVar "occurrenceIds") (EVar "items")))) (DoLet false false (PVar "next") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "restored") (EApp (EApp (EVar "mapProgramBinders") (ELam (PWild PWild PWild) (EBlock (DoLet false false (PVar "d") (EMatch (EUnOp "!" (EVar "queue")) (arm (PCon "Some" (PCons (PVar "d") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "queue")) (EApp (EVar "Some") (EVar "rest")))) (DoExpr (EVar "d")))) (arm PWild () (EBlock (DoLet false false (PVar "k") (EUnOp "!" (EVar "next"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "next")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (DoExpr (EVar "k")))))) (DoExpr (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EVar "noBinderId") (EMatch (EApp (EApp (EVar "BM.get") (EVar "d")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EFieldAccess (EVar "row") "brId")) (arm (PCon "None") () (EApp (EApp (EVar "BinderId") (ELit (LString ""))) (EVar "d"))))))))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EVar "rows"))) (EVar "restored")))))
(DTypeSig false "isRowItem" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "isRowItem" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "b"))) PWild))) (EVar "True"))
(DFunDef false "isRowItem" (PWild) (EVar "False"))
(DTypeSig false "occurrenceIds" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "occurrenceIds" ((PList)) (EVar "None"))
(DFunDef false "occurrenceIds" ((PCons (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "ids"))) (PVar "ds"))) PWild)) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "toInt")) (EVar "ds"))))
(DFunDef false "occurrenceIds" ((PCons PWild (PVar "rest"))) (EApp (EVar "occurrenceIds") (EVar "rest")))
(DTypeSig false "toBinderRow" (TyFun (TyCon "SExp") (TyTuple (TyCon "Int") (TyCon "BinderRow"))))
(DFunDef false "toBinderRow" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "b"))) (PCons (PVar "d") (PCons (PVar "m") (PCons (PVar "name") (PCons (PVar "ty") (PVar "rest")))))))) (EBlock (DoLet false false (PVar "i") (EApp (EVar "toInt") (EVar "d"))) (DoExpr (ETuple (EVar "i") (ERecordCreate "BinderRow" ((fa "brId" (EApp (EApp (EVar "BinderId") (EApp (EVar "toStr") (EVar "m"))) (EVar "i"))) (fa "brName" (EApp (EVar "toStr") (EVar "name"))) (fa "brType" (EApp (EVar "toRuntimeType") (EVar "ty"))) (fa "brReturns" (EMatch (EVar "rest") (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EVar "toRuntimeType") (EVar "r")))))) (fa "brSigned" (EMatch (EVar "rest") (arm (PList) () (EVar "False")) (arm (PList PWild) () (EVar "False")) (arm (PList PWild (PCon "SAtom" (PLit (LString "signed")))) () (EVar "True")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad binder row"))))))))))))
(DFunDef false "toBinderRow" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad binder row: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toRuntimeType" (TyFun (TyCon "SExp") (TyCon "RuntimeType")))
(DFunDef false "toRuntimeType" ((PCon "SAtom" (PVar "s"))) (EMatch (EApp (EVar "runtimeTypeFromName") (EVar "s")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad runtime type: ")) (EVar "s"))))))
(DFunDef false "toRuntimeType" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad runtime type: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toOrigin" (TyFun (TyCon "SExp") (TyCon "SymbolOrigin")))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid") (PVar "name")))) (EApp (EApp (EVar "ModuleOrigin") (EApp (EVar "toStr") (EVar "mid"))) (EApp (EVar "toStr") (EVar "name"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "single"))) (PVar "name")))) (EApp (EVar "SingleOrigin") (EApp (EVar "toStr") (EVar "name"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "generated"))) (PVar "family") (PCon "SList" (PVar "parts"))))) (EApp (EApp (EVar "GeneratedOrigin") (EApp (EVar "toStr") (EVar "family"))) (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "parts"))))
(DFunDef false "toOrigin" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "builtin"))) (PVar "tag")))) (EApp (EVar "BuiltinOrigin") (EApp (EVar "toStr") (EVar "tag"))))
(DFunDef false "toOrigin" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad origin: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toOriginRow" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "SymbolOrigin")))))
(DFunDef false "toOriginRow" ((PVar "tag") (PCon "SList" (PList (PCon "SAtom" (PVar "actual")) (PVar "name") (PVar "origin")))) (EIf (EBinOp "==" (EVar "tag") (EVar "actual")) (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toOrigin") (EVar "origin"))) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin row")))))
(DFunDef false "toOriginRow" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin row"))))
(DTypeSig false "toImplRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "SExp") (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "toImplRow" ((PVar "acc") (PCon "SList" (PList (PCon "SAtom" (PLit (LString "impl"))) (PVar "key") (PVar "mid")))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "toStr") (EVar "key"))) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "toStr") (EVar "key"))) (EApp (EVar "toStr") (EVar "mid"))) (EVar "acc"))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "==" (EVar "prior") (EApp (EVar "toStr") (EVar "mid"))) (EVar "acc") (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "core_ir_sexp_parse: conflicting impl owner for ")) (EApp (EVar "$core.display") (EApp (EVar "toStr") (EVar "key")))) (ELit (LString ""))))))))
(DFunDef false "toImplRow" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad impl row"))))
(DTypeSig false "toOriginOwner" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))))
(DFunDef false "toOriginOwner" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "owner"))) (PVar "owner") (PCon "SList" (PVar "rows"))))) (ETuple (EApp (EVar "toStr") (EVar "owner")) (EApp (EVar "originRows") (EApp (EApp (EMethodRef "map") (EApp (EVar "toOriginRow") (ELit (LString "constructor")))) (EVar "rows")))))
(DFunDef false "toOriginOwner" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origin owner"))))
(DTypeSig false "originRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SymbolOrigin"))) (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin"))))
(DFunDef false "originRows" ((PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "origin"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc"))) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: conflicting origin")))))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "originOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "SymbolOrigin")))))
(DFunDef false "originOwners" ((PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "owner") (PVar "names"))) (EBlock (DoLet false false (PVar "old") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoLet false false (PVar "merged") (EApp (EApp (EApp (EVar "BM.foldWithKey") (ELam ((PVar "next") (PVar "name") (PVar "origin")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "next"))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "==" (EVar "prior") (EVar "origin")) (EVar "next") (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: conflicting origin")))))))) (EVar "old")) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EVar "merged")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "toOrigins" (TyFun (TyCon "SExp") (TyCon "CoreSymbolOrigins")))
(DFunDef false "toOrigins" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "origins"))) (PCon "SList" (PVar "functions")) (PCon "SList" (PVar "constructors"))))) (EApp (EApp (EApp (EVar "originsOf") (EVar "functions")) (EVar "constructors")) (EVar "omEmpty")))
(DFunDef false "toOrigins" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "origins"))) (PCon "SList" (PVar "functions")) (PCon "SList" (PVar "constructors")) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "impls"))) (PCon "SList" (PVar "impls"))))))) (EApp (EApp (EApp (EVar "originsOf") (EVar "functions")) (EVar "constructors")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "toImplRow")) (EVar "omEmpty")) (EVar "impls"))))
(DFunDef false "toOrigins" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad origins"))))
(DTypeSig false "originsOf" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "CoreSymbolOrigins")))))
(DFunDef false "originsOf" ((PVar "functions") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EVar "originRows") (EApp (EApp (EMethodRef "map") (EApp (EVar "toOriginRow") (ELit (LString "function")))) (EVar "functions")))) (fa "constructors" (EApp (EVar "originOwners") (EApp (EApp (EMethodRef "map") (EVar "toOriginOwner")) (EVar "constructors")))) (fa "impls" (EVar "impls")))))
(DTypeSig false "toInitModule" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "toInitModule" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid") (PCon "SList" (PVar "names"))))) (ETuple (EApp (EVar "toStr") (EVar "mid")) (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "names"))))
(DFunDef false "toInitModule" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad init-order module: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toDeclFacts" (TyFun (TyCon "SExp") (TyCon "DeclFacts")))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PVar "reqs") (PVar "sups") (PVar "results") (PVar "outcome") (PVar "externs") (PVar "manifests") (PVar "origins") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "init-order"))) (PVar "rows"))))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EVar "reqs") (EVar "sups") (EVar "results") (EVar "outcome") (EVar "externs") (EVar "manifests") (EVar "origins"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factInitOrder" (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "toInitModule")) (EVar "rows")))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PVar "reqs") (PVar "sups") (PVar "results") (PVar "outcome") (PVar "externs") (PVar "manifests") (PVar "origins"))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EVar "reqs") (EVar "sups") (EVar "results") (EVar "outcome") (EVar "externs") (EVar "manifests"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EApp (EVar "toOrigins") (EVar "origins")))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome") (PVar "externs") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "manifests"))) (PVar "manifests"))))))) (EBlock (DoLet false false (PVar "facts") (EApp (EVar "toDeclFacts") (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "facts"))) (EApp (EVar "SList") (EVar "reqs")) (EApp (EVar "SList") (EVar "sups")) (EApp (EVar "SList") (EVar "results")) (EVar "outcome") (EVar "externs"))))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factManifests" (EApp (EApp (EMethodRef "map") (EVar "toManifest")) (EVar "manifests"))))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EMethodRef "map") (EVar "toMethodResult")) (EVar "results"))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome"))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EMethodRef "map") (EVar "toMethodResult")) (EVar "results"))) (fa "factEntryOutcome" (EApp (EVar "Some") (EApp (EVar "toEntryOutcome") (EVar "outcome")))))))
(DFunDef false "toDeclFacts" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "facts"))) (PList (PCon "SList" (PVar "reqs")) (PCon "SList" (PVar "sups")) (PCon "SList" (PVar "results")) (PVar "outcome") (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "externs"))) (PVar "rows"))))))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factRequires" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "rq")))) (EVar "reqs"))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (EApp (EVar "toFactPair") (ELit (LString "sp")))) (EVar "sups"))) (fa "factMethodResults" (EApp (EApp (EMethodRef "map") (EVar "toMethodResult")) (EVar "results"))) (fa "factEntryOutcome" (EMatch (EVar "outcome") (arm (PCon "SAtom" (PLit (LString "none"))) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "toEntryOutcome") (EVar "outcome")))))) (fa "factExterns" (EApp (EVar "externFactIndex") (EApp (EApp (EMethodRef "map") (EVar "toExtern")) (EVar "rows")))))))
(DFunDef false "toDeclFacts" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration facts: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toMethodResult" (TyFun (TyCon "SExp") (TyCon "MethodResultFact")))
(DFunDef false "toMethodResult" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "mr"))) (PList (PVar "iface") (PVar "method") (PVar "returnsHead") (PCon "SList" (PVar "positions")) (PVar "arity"))))) (ERecordCreate "MethodResultFact" ((fa "iface" (EApp (EVar "toStr") (EVar "iface"))) (fa "method" (EApp (EVar "toStr") (EVar "method"))) (fa "returnsHead" (EApp (EVar "toBool") (EVar "returnsHead"))) (fa "callbackPositions" (EApp (EApp (EMethodRef "map") (EVar "toInt")) (EVar "positions"))) (fa "valueArity" (EApp (EVar "toInt") (EVar "arity"))))))
(DFunDef false "toMethodResult" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad method result fact: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toEntryOutcome" (TyFun (TyCon "SExp") (TyCon "EntryFact")))
(DFunDef false "toEntryOutcome" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "entry"))) (PList (PVar "unit") (PVar "float"))))) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EApp (EVar "toBool") (EVar "unit"))) (fa "entryMainIsFloat" (EApp (EVar "toBool") (EVar "float"))))))
(DFunDef false "toEntryOutcome" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad entry outcome: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFactPair" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "toFactPair" ((PVar "tag") (PAs "row" (PCon "SList" (PCons (PCon "SAtom" (PVar "t")) (PList (PVar "key") (PVar "n")))))) (EIf (EBinOp "==" (EVar "t") (EVar "tag")) (ETuple (EApp (EVar "toStr") (EVar "key")) (EApp (EVar "toInt") (EVar "n"))) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration fact: ")) (EApp (EVar "sexprToStr") (EVar "row"))))))
(DFunDef false "toFactPair" (PWild (PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad declaration fact: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toMethodContext" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "toMethodContext" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "mc"))) (PList (PVar "key") (PVar "n"))))) (ETuple (EApp (EVar "toStr") (EVar "key")) (EApp (EVar "toInt") (EVar "n"))))
(DFunDef false "toMethodContext" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad method context: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "sexprToStr" (TyFun (TyCon "SExp") (TyCon "String")))
(DFunDef false "sexprToStr" ((PCon "SAtom" (PVar "s"))) (EVar "s"))
(DFunDef false "sexprToStr" ((PCon "SList" (PVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "joinSexps") (EVar "xs"))) (ELit (LString ")"))))
(DTypeSig false "joinSexps" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "String")))
(DFunDef false "joinSexps" ((PList)) (ELit (LString "")))
(DFunDef false "joinSexps" ((PList (PVar "x"))) (EApp (EVar "sexprToStr") (EVar "x")))
(DFunDef false "joinSexps" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "sexprToStr") (EVar "x")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinSexps") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "toExtern" (TyFun (TyCon "SExp") (TyCon "ExternDeclFact")))
(DFunDef false "toExtern" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "extern"))) (PList (PVar "symbol") (PVar "origin") (PVar "name") (PVar "binding") (PCon "SList" (PVar "hosts")) (PVar "abi") (PVar "provenance"))))) (ERecordCreate "ExternDeclFact" ((fa "symbol" (EApp (EVar "toStr") (EVar "symbol"))) (fa "originModule" (EApp (EVar "toStr") (EVar "origin"))) (fa "declaredName" (EApp (EVar "toStr") (EVar "name"))) (fa "bindingKind" (EMatch (EVar "binding") (arm (PCon "SAtom" (PLit (LString "foreign"))) () (EVar "ForeignBinding")) (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "runtime"))) (PVar "key"))) () (EApp (EVar "RuntimeBinding") (EApp (EVar "toStr") (EVar "key")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern binding")))))) (fa "hostBindings" (EApp (EApp (EMethodRef "map") (EVar "toExternHost")) (EVar "hosts"))) (fa "callableShape" (EApp (EVar "toShape") (EVar "abi"))) (fa "provenance" (EMatch (EVar "provenance") (arm (PCon "SAtom" (PLit (LString "checked"))) () (EVar "CheckedSource")) (arm (PCon "SAtom" (PLit (LString "raw"))) () (EVar "RawSource")) (arm (PCon "SAtom" (PLit (LString "no-source-signature"))) () (EVar "NoSourceSignature")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern provenance")))))))))
(DFunDef false "toExtern" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern declaration"))))
(DTypeSig false "toExternHost" (TyFun (TyCon "SExp") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "toExternHost" ((PCon "SList" (PList (PVar "host") (PVar "symbol")))) (ETuple (EApp (EVar "toStr") (EVar "host")) (EApp (EVar "toStr") (EVar "symbol"))))
(DFunDef false "toExternHost" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern host binding"))))
(DTypeSig false "toShape" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyCon "CallableShape"))))
(DFunDef false "toShape" ((PCon "SAtom" (PLit (LString "missing-abi")))) (EVar "None"))
(DFunDef false "toShape" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "abi"))) (PList (PVar "written") (PVar "core") (PCon "SList" (PVar "params")) (PVar "result") (PVar "signature"))))) (EApp (EVar "Some") (ERecordCreate "CallableShape" ((fa "writtenValueArity" (EApp (EVar "toInt") (EVar "written"))) (fa "loweredCoreArity" (EApp (EVar "toInt") (EVar "core"))) (fa "parameterHeads" (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "params"))) (fa "resultHead" (EApp (EVar "toStr") (EVar "result"))) (fa "canonicalSignature" (EApp (EVar "toStr") (EVar "signature")))))))
(DFunDef false "toShape" (PWild) (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad extern ABI"))))
(DTypeSig false "toManifest" (TyFun (TyCon "SExp") (TyCon "CapabilityManifest")))
(DFunDef false "toManifest" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "manifest"))) (PCons (PVar "mid") (PCons (PVar "binding") (PCons (PVar "protocol") (PCons (PCon "SList" (PVar "atoms")) (PVar "rest")))))))) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (EApp (EVar "toStr") (EVar "mid"))) (fa "binding" (EApp (EVar "toStr") (EVar "binding")))))) (fa "protocol" (EMatch (EVar "protocol") (arm (PCon "SAtom" (PLit (LString "host"))) () (EVar "HostInvocation")) (arm (PCon "SAtom" (PLit (LString "executed"))) () (EVar "ExecutedMain")) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest protocol"))))))))) (fa "atoms" (EApp (EApp (EMethodRef "map") (EVar "toFrozenAtom")) (EVar "atoms"))) (fa "unanswered" (EMatch (EVar "rest") (arm (PList (PCon "SList" (PVar "goals")) PWild) () (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "goals"))) (arm PWild () (EListLit)))) (fa "answered" (EMatch (EVar "rest") (arm (PList PWild (PCon "SList" (PVar "goals"))) () (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "goals"))) (arm PWild () (EListLit)))))))
(DFunDef false "toManifest" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFrozenAtom" (TyFun (TyCon "SExp") (TyCon "FrozenAtom")))
(DFunDef false "toFrozenAtom" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "atom"))) (PVar "label") (PVar "origin") (PVar "top") (PVar "authority")))) (ERecordCreate "FrozenAtom" ((fa "label" (EApp (EVar "toStr") (EVar "label"))) (fa "origin" (EMatch (EVar "origin") (arm (PCon "SAtom" (PLit (LString "builtin"))) () (EVar "OriginBuiltin")) (arm (PCon "SAtom" (PLit (LString "unresolved"))) () (EVar "OriginUnresolved")) (arm (PCon "SList" (PList (PCon "SAtom" (PLit (LString "module"))) (PVar "mid"))) () (EApp (EVar "OriginModule") (EApp (EVar "toStr") (EVar "mid")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest origin")))))) (fa "domainTop" (EApp (EVar "toManifestParam") (EVar "top"))) (fa "authority" (EApp (EVar "toFrozenAuthority") (EVar "authority"))))))
(DFunDef false "toFrozenAtom" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest atom: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toFrozenAuthority" (TyFun (TyCon "SExp") (TyCon "FrozenAuthority")))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "const"))) (PVar "value")))) (EApp (EVar "FrozenConst") (EApp (EVar "toManifestParam") (EVar "value"))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "var"))) (PVar "id") (PVar "top") (PVar "pattern") (PVar "name")))) (EApp (EVar "FrozenVar") (ERecordCreate "FrozenVariable" ((fa "localId" (EApp (EVar "toInt") (EVar "id"))) (fa "domainTop" (EApp (EVar "toManifestParam") (EVar "top"))) (fa "patternOnly" (EApp (EVar "toBool") (EVar "pattern"))) (fa "sourceName" (EApp (EVar "toManifestString") (EVar "name")))))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "join"))) (PVar "members")))) (EApp (EVar "FrozenJoin") (EApp (EApp (EMethodRef "map") (EVar "toFrozenAuthority")) (EVar "members"))))
(DFunDef false "toFrozenAuthority" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "product"))) (PVar "axes")))) (EApp (EVar "FrozenProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "axis")) (EMatch (EVar "axis") (arm (PCon "SList" (PList (PVar "name") (PVar "authority"))) () (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toFrozenAuthority") (EVar "authority")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad frozen product axis"))))))) (EVar "axes"))))
(DFunDef false "toFrozenAuthority" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad frozen authority: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toManifestParam" (TyFun (TyCon "SExp") (TyCon "Param")))
(DFunDef false "toManifestParam" ((PCon "SAtom" (PLit (LString "unit")))) (EVar "PUnit"))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "prefix"))) (PVar "value")))) (EApp (EVar "PPrefix") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "path"))) (PVar "value")))) (EApp (EVar "PPath") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "program"))) (PVar "value")))) (EApp (EVar "PProgram") (EApp (EVar "toManifestString") (EVar "value"))))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "set"))) (PCon "SAtom" (PLit (LString "none")))))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "toManifestParam" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "set"))) (PCon "SList" (PCons (PCon "SAtom" (PLit (LString "some"))) (PVar "members")))))) (EApp (EVar "PSet") (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "toStr")) (EVar "members")))))
(DFunDef false "toManifestParam" ((PCon "SList" (PCons (PCon "SAtom" (PLit (LString "axes"))) (PVar "axes")))) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "axis")) (EMatch (EVar "axis") (arm (PCon "SList" (PList (PVar "name") (PVar "value"))) () (ETuple (EApp (EVar "toStr") (EVar "name")) (EApp (EVar "toManifestParam") (EVar "value")))) (arm PWild () (EApp (EVar "panic") (ELit (LString "core_ir_sexp_parse: bad manifest domain axis"))))))) (EVar "axes"))))
(DFunDef false "toManifestParam" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest parameter: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
(DTypeSig false "toManifestString" (TyFun (TyCon "SExp") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "toManifestString" ((PCon "SAtom" (PLit (LString "none")))) (EVar "None"))
(DFunDef false "toManifestString" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "some"))) (PVar "value")))) (EApp (EVar "Some") (EApp (EVar "toStr") (EVar "value"))))
(DFunDef false "toManifestString" ((PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir_sexp_parse: bad manifest string: ")) (EApp (EVar "sexprToStr") (EVar "other")))))
