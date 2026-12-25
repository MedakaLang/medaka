# META
source_lines=476
stages=DESUGAR,MARK
# SOURCE
import frontend.lex_token.{Token(..), describeToken, peekTok as tokenPeekTok}
import frontend.ast.{Loc(..)}
import frontend.parse_diagnostic.{ParseDiagnosticKind(..), renderParseProblem}
import frontend.parse_positions.{locOfSpanLines, tokenLineIndexes}
import support.source_index.{lineStartsOf}
import support.util.{reverseL}

public export data PR a = POk a Int | PErr PFail Int | PFatal PFail Int
public export data PFail =
  | FailMsg String
  | FailExpect Token Token
  | FailProblem ParseDiagnosticKind

public export data ParseMode =
  | UnlocatedSyntax
  | LocatedSyntax
  | UnlocatedChecked
  | LocatedChecked

export data ParseContext = {
  pcTokens : Array Token,
  pcOffsets : Array (Int, Int),
  pcLineStarts : Array Int,
  -- `tokenLineIndexes` of the tokens when `pcLocated`, else two empty arrays.
  pcTokenLines : (Array Int, Array Int),
  pcHasTab : Bool,
  pcLocated : Bool,
  pcGuardPositions : Bool,
  pcDepth : Ref Int,
  pcCommas : Ref (List (Int, Int)),
  pcUnits : Ref (List (Int, Int, Int)),
  pcDiscarded : Ref (Option (PFail, Int)),
}

export data ParseMark =
  ParseMark ParseContext Int (List (Int, Int)) (List (Int, Int, Int))

public export data ParserE (e : Effect) a =
  ParserE (ParseContext -> Int -> <e> PR a)
export type Parser a = ParserE <> a

export
newParseContext : String -> Array Token -> Array (Int, Int) -> ParseContext
newParseContext = newParseContextWith LocatedChecked

export
newParseContextWith : ParseMode ->
  String ->
  Array Token ->
  Array (Int, Int) ->
  ParseContext
newParseContextWith mode src toks offs =
  newParseContextLines mode src (lineStartsOf src) toks offs

-- `newParseContextWith` for a caller that holds `lineStartsOf src` already.
export
newParseContextLines : ParseMode ->
  String ->
  Array Int ->
  Array Token ->
  Array (Int, Int) ->
  ParseContext
newParseContextLines mode src lineStarts toks offs =
  let located = match mode
    LocatedSyntax => True
    LocatedChecked => True
    _ => False
  ParseContext {
    pcTokens = toks,
    pcOffsets = offs,
    pcLineStarts = lineStarts,
    pcTokenLines =
      if located then
        tokenLineIndexes offs lineStarts
      else
        (arrayFromList [], arrayFromList []),
    pcHasTab = isSome (stringIndexOf "\t" src),
    pcLocated = located,
    pcGuardPositions = match mode
      UnlocatedChecked => True
      LocatedChecked => True
      _ => False,
    pcDepth = Ref 0,
    pcCommas = Ref [],
    pcUnits = Ref [],
    pcDiscarded = Ref None,
  }

export
contextTokens : ParseContext -> Array Token
contextTokens ctx = ctx.pcTokens

export
contextOffsets : ParseContext -> Array (Int, Int)
contextOffsets ctx = ctx.pcOffsets

export
contextLineStarts : ParseContext -> Array Int
contextLineStarts ctx = ctx.pcLineStarts

export
contextHasTab : ParseContext -> Bool
contextHasTab ctx = ctx.pcHasTab

export
runPWith : ParseContext -> ParserE e a -> Int -> <e> PR a
runPWith ctx (ParserE f) pos = f ctx pos

export
runP : ParserE e a -> Array Token -> Int -> <e> PR a
runP p toks pos =
  runPWith
    (newParseContextWith UnlocatedSyntax "" toks (arrayFromList []))
    p
    pos

mapPR : (a -> <e> b) -> PR a -> <e> PR b
mapPR f (POk a pos) = POk (f a) pos
mapPR _ (PErr e pos) = PErr e pos
mapPR _ (PFatal e pos) = PFatal e pos

impl DeferredMappable ParserE where
  deferMap f pa = ParserE (ctx pos => mapPR f (runPWith ctx pa pos))

apPR : ParserE e (a -> b) -> ParserE e a -> ParseContext -> Int -> <e> PR b
apPR pf pa ctx pos = match runPWith ctx pf pos
  POk f pos1 => mapPR f (runPWith ctx pa pos1)
  PErr e pos1 => PErr e pos1
  PFatal e pos1 => PFatal e pos1

impl DeferredApplicative ParserE where
  deferPure x = ParserE (_ctx pos => POk x pos)
  deferAp pf pa = ParserE (ctx pos => apPR pf pa ctx pos)

bindPR : ParserE e a ->
  (a -> <e> ParserE e b) ->
  ParseContext ->
  Int ->
  <e> PR b
bindPR pa k ctx pos = match runPWith ctx pa pos
  POk a pos1 => runPWith ctx (k a) pos1
  PErr e pos1 => PErr e pos1
  PFatal e pos1 => PFatal e pos1

impl DeferredThenable ParserE where
  deferThen pa k = ParserE (ctx pos => bindPR pa k ctx pos)

export
contextP : ParserE e ParseContext
contextP = ParserE (ctx pos => POk ctx pos)

export
getPos : ParserE e Int
getPos = ParserE (_ctx pos => POk pos pos)

export
peekTok : Array Token -> Int -> Token
peekTok toks pos = tokenPeekTok toks pos

export
peekP : ParserE e Token
peekP = ParserE (ctx pos => POk (peekTok ctx.pcTokens pos) pos)

export
peek2P : ParserE e Token
peek2P = ParserE (ctx pos => POk (peekTok ctx.pcTokens (pos + 1)) pos)

export
peek3P : ParserE e Token
peek3P = ParserE (ctx pos => POk (peekTok ctx.pcTokens (pos + 2)) pos)

export
peek4P : ParserE e Token
peek4P = ParserE (ctx pos => POk (peekTok ctx.pcTokens (pos + 3)) pos)

export
advance : ParserE e Token
advance = ParserE (ctx pos => match peekTok ctx.pcTokens pos
  TEof => PErr (FailProblem UnexpectedEnd) pos
  t => POk t (pos + 1))

export
emit : a -> ParserE e a
emit x = ParserE (ctx pos => match peekTok ctx.pcTokens pos
  TEof => PErr (FailProblem UnexpectedEnd) pos
  _ => POk x (pos + 1))

export
expectTok : Token -> ParserE e Unit
expectTok t = ParserE (ctx pos =>
  let x = peekTok ctx.pcTokens pos
  if x == t then match x
    TEof => PErr (FailProblem UnexpectedEnd) pos
    _ => POk () (pos + 1)
  else
    PErr (FailExpect x t) pos)

export
failP : String -> ParserE e a
failP msg = ParserE (_ctx pos => PErr (FailMsg msg) pos)

export
fatalP : ParseDiagnosticKind -> ParserE e a
fatalP kind = ParserE (_ctx pos => PFatal (FailProblem kind) pos)

export
fatalProblemAtP : ParseDiagnosticKind -> Int -> ParserE e a
fatalProblemAtP kind pos0 =
  ParserE (_ctx _pos => PFatal (FailProblem kind) pos0)

export
fatalAtP : String -> Int -> ParserE e a
fatalAtP msg pos0 = ParserE (_ctx _pos => PFatal (FailMsg msg) pos0)

export
renderFail : PFail -> String
renderFail (FailMsg m) = m
renderFail (FailProblem kind) = renderParseProblem kind
renderFail (FailExpect x t) =
  "\{unexpectedTokenMsg x}; expected \{expectedTokenMsg t}"

export
failProblem : PFail -> ParseDiagnosticKind
failProblem (FailProblem kind) = kind
failProblem (FailExpect TEof expected) =
  UnexpectedEndExpected (expectedTokenMsg expected)
failProblem other = GenericParse (renderFail other)

export
mark : ParseContext -> ParseMark
mark ctx = ParseMark ctx !ctx.pcDepth !ctx.pcCommas !ctx.pcUnits

export
rewind : ParseMark -> Unit
rewind (ParseMark ctx depth commas units) =
  ctx.pcDepth := depth
  ctx.pcCommas := commas
  ctx.pcUnits := units

-- `rewind` without a `ParseMark`: `orElse` and `many` run once per alternative
-- and per item, and hold the three values in locals instead.
restore : ParseContext -> Int -> List (Int, Int) -> List (Int, Int, Int) -> Unit
restore ctx depth commas units =
  ctx.pcDepth := depth
  ctx.pcCommas := commas
  ctx.pcUnits := units

export
orElse : ParserE e a -> ParserE e a -> ParserE e a
orElse pa pb = ParserE (ctx pos =>
  let depth = !ctx.pcDepth
  let commas = !ctx.pcCommas
  let units = !ctx.pcUnits
  match runPWith ctx pa pos
    r@(POk _ _) => r
    r@(PFatal _ _) =>
      restore ctx depth commas units
      r
    ra@(PErr ea qa) =>
      restore ctx depth commas units
      match runPWith ctx pb pos
        r@(POk _ qb) =>
          if qb == pos && qa > pos then noteDiscarded ctx ea qa
          r
        r@(PFatal _ _) =>
          restore ctx depth commas units
          r
        rb@(PErr _ qb) =>
          restore ctx depth commas units
          if qa > qb then ra else rb)

-- What `orElse pa p` answers at [pos] when [pa] fails there, at [pos], having
-- changed nothing: [p]'s answer, with the depth, commas and units put back
-- where [p] fails.  A caller that can tell from the next token that [pa] fails
-- so runs [p] without building [pa]'s failure.
export
orElseFrom : ParserE e a -> ParseContext -> Int -> <e> PR a
orElseFrom p ctx pos =
  let depth = !ctx.pcDepth
  let commas = !ctx.pcCommas
  let units = !ctx.pcUnits
  match runPWith ctx p pos
    r@(POk _ _) => r
    r =>
      restore ctx depth commas units
      r

-- `orElseFrom` for a [pa] that reads one token and fails at the next, [found],
-- which `expectTok wanted` refused, again having changed nothing.  That failure
-- lies one token past [pos]: it is the answer where [p] fails no further, and
-- is noted where [p] succeeds on nothing, as `orElse` does.
export
orElseFromMissed : Token ->
  Token ->
  ParserE e a ->
  ParseContext ->
  Int ->
  <e> PR a
orElseFromMissed found wanted p ctx pos =
  let depth = !ctx.pcDepth
  let commas = !ctx.pcCommas
  let units = !ctx.pcUnits
  match runPWith ctx p pos
    r@(POk _ qb) =>
      if qb == pos then noteDiscarded ctx (FailExpect found wanted) (pos + 1)
      r
    r@(PFatal _ _) =>
      restore ctx depth commas units
      r
    r@(PErr _ qb) =>
      restore ctx depth commas units
      if pos + 1 > qb then PErr (FailExpect found wanted) (pos + 1) else r

-- A repetition ends at the first item that fails, and an optional construct
-- that fails gives way to nothing (`orElse p (pure x)`); either way the
-- failure is dropped.  When it lay past the first token, the parse that
-- follows usually fails where the item began, with a message about the
-- repetition's end (`expected the end of the block` for a statement whose
-- list literal is malformed).  The furthest such failure is kept here, outside
-- `mark`/`rewind`, and `reportedFailure` prefers it to a failure nearer the
-- start.  Of two at one position the later is kept, as `orElse` keeps the
-- later alternative.
export
noteDiscarded : ParseContext -> PFail -> Int -> Unit
noteDiscarded ctx f q = match !ctx.pcDiscarded
  Some (_, held) if held > q => ()
  _ => ctx.pcDiscarded := Some (f, q)

export
forgetDiscarded : ParseContext -> Unit
forgetDiscarded ctx = ctx.pcDiscarded := None

-- The failure a repetition discarded past [pos], if any.
export
discardedBeyond : ParseContext -> Int -> Option (PFail, Int)
discardedBeyond ctx pos = match !ctx.pcDiscarded
  Some (f, q) if q > pos => Some (f, q)
  _ => None

-- The failure to report for a parse that failed with [f] at [pos].
export
reportedFailure : ParseContext -> PFail -> Int -> (PFail, Int)
reportedFailure ctx f pos = optionOr (f, pos) (discardedBeyond ctx pos)

-- The same for a parse that failed for good.  A commit point passes on the
-- failure it was given (`FailExpect`), which says no more than a recoverable
-- one; a diagnosis written for the construct is kept.
export
reportedFatal : ParseContext -> PFail -> Int -> (PFail, Int)
reportedFatal ctx (FailExpect x t) pos =
  reportedFailure ctx (FailExpect x t) pos
reportedFatal _ f pos = (f, pos)

export
many : ParserE e a -> ParserE e (List a)
many p = ParserE (ctx pos => manyGo p ctx pos [])

manyGo : ParserE e a -> ParseContext -> Int -> List a -> <e> PR (List a)
manyGo p ctx pos0 acc0 = go pos0 acc0
  where
    go pos acc =
      let depth = !ctx.pcDepth
      let commas = !ctx.pcCommas
      let units = !ctx.pcUnits
      match runPWith ctx p pos
        POk x q =>
          if q > pos then
            go q (x :: acc)
          else
            restore ctx depth commas units
            POk (reverseL (x :: acc)) q
        PFatal e q =>
          restore ctx depth commas units
          PFatal e q
        PErr f q =>
          if q > pos then noteDiscarded ctx f q
          restore ctx depth commas units
          POk (reverseL acc) pos

export
sepThen : ParserE e b -> ParserE e a -> ParserE e a
sepThen sep p = defer
  sep
  p

export
sepBy1 : ParserE e a -> ParserE e b -> ParserE e (List a)
sepBy1 p sep = defer
  x <- p
  xs <- many (sepThen sep p)
  deferPure (x :: xs)

export
locOfSpan : ParseContext -> Int -> Int -> Loc
locOfSpan ctx start end =
  if ctx.pcLocated then
    locOfSpanLines ctx.pcOffsets ctx.pcLineStarts ctx.pcTokenLines start end
  else
    Loc "" 1 0 1 0

export
spanLoc : Int -> Int -> ParserE e Loc
spanLoc start end = ParserE (ctx pos => POk (locOfSpan ctx start end) pos)

export
depthOf : ParseContext -> Int
depthOf ctx = !ctx.pcDepth

export
withDepth : Int -> PFail -> ParserE e a -> ParserE e a
withDepth limit problem p = ParserE (ctx pos =>
  let depth = !ctx.pcDepth
  if depth >= limit then
    PFatal problem pos
  else
    ctx.pcDepth := depth + 1
    let r = runPWith ctx p pos
    ctx.pcDepth := depth
    r)

-- Record the trailing comma at token [p] as the end position of the token after
-- it, the bracket that closes the list.  A literal's own span ends there too,
-- so the printer finds the comma without knowing where the last element ends.
export
recordTrailingComma : Int -> ParserE e Unit
recordTrailingComma p = ParserE (ctx pos =>
  let (Loc _ _ _ el ec) = locOfSpan ctx (p + 1) (p + 2)
  ctx.pcCommas := (el, ec) :: !ctx.pcCommas
  POk () pos)

export
recordUnitStart : Int -> Int -> ParserE e Unit
recordUnitStart k p = ParserE (ctx pos =>
  let (Loc _ sl sc _ _) = locOfSpan ctx p (p + 1)
  ctx.pcUnits := (k, sl, sc) :: !ctx.pcUnits
  POk () pos)

export
forgetLatestUnitStart : ParserE e Unit
forgetLatestUnitStart = ParserE (ctx pos =>
  ctx.pcUnits := match !ctx.pcUnits
    [] => []
    _ :: rest => rest
  POk () pos)

export
contextCues : ParseContext -> (List (Int, Int), List (Int, Int, Int))
contextCues ctx = (reverseL !ctx.pcCommas, reverseL !ctx.pcUnits)

-- The "unexpected X" half of a parse error.  A description that carries an
-- article (`a number`) or names a layout event (`a dedent`) reads badly after
-- "unexpected", so those tokens get a bare noun phrase here.
export
unexpectedTokenMsg : Token -> String
unexpectedTokenMsg t = "unexpected " ++ unexpectedTokenText t

unexpectedTokenText : Token -> String
unexpectedTokenText (TInt _ _) = "number"
unexpectedTokenText (TWideInt _ _ _) = "number"
unexpectedTokenText (TFloat _) = "number"
unexpectedTokenText (TString _) = "string"
unexpectedTokenText (TInterpOpen _) = "string"
unexpectedTokenText (TInterpMid _) = "string"
unexpectedTokenText (TInterpEnd _) = "string"
unexpectedTokenText (TChar _) = "character literal"
unexpectedTokenText (TByte _) = "byte literal"
unexpectedTokenText TNewline = "line break"
unexpectedTokenText TIndent = "indentation"
unexpectedTokenText TDedent = "end of block"
unexpectedTokenText t = describeToken t

-- The "expected Y" half: a layout token is named by what the user would write.
expectedTokenMsg : Token -> String
expectedTokenMsg TIndent = "an indented block"
expectedTokenMsg TDedent = "the end of the block"
expectedTokenMsg t = describeToken t
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "describeToken" false) (mem "peekTok" false "tokenPeekTok"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "locOfSpanLines" false) (mem "tokenLineIndexes" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartsOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "PR" ("a") ((variant "POk" (ConPos (TyVar "a") (TyCon "Int"))) (variant "PErr" (ConPos (TyCon "PFail") (TyCon "Int"))) (variant "PFatal" (ConPos (TyCon "PFail") (TyCon "Int")))) ())
(DData Public "PFail" () ((variant "FailMsg" (ConPos (TyCon "String"))) (variant "FailExpect" (ConPos (TyCon "Token") (TyCon "Token"))) (variant "FailProblem" (ConPos (TyCon "ParseDiagnosticKind")))) ())
(DData Public "ParseMode" () ((variant "UnlocatedSyntax" (ConPos)) (variant "LocatedSyntax" (ConPos)) (variant "UnlocatedChecked" (ConPos)) (variant "LocatedChecked" (ConPos))) ())
(DData Abstract "ParseContext" () ((variant "ParseContext" (ConNamed (field "pcTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "pcOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "pcLineStarts" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pcTokenLines" (TyTuple (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int")))) (field "pcHasTab" (TyCon "Bool")) (field "pcLocated" (TyCon "Bool")) (field "pcGuardPositions" (TyCon "Bool")) (field "pcDepth" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "pcCommas" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "pcUnits" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (field "pcDiscarded" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PFail") (TyCon "Int")))))))) ())
(DData Abstract "ParseMark" () ((variant "ParseMark" (ConPos (TyCon "ParseContext") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))) ())
(DData Public "ParserE" ("e" "a") ((variant "ParserE" (ConPos (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))) ())
(DTypeAlias true "Parser" ("a") (TyApp (TyApp (TyCon "ParserE") (TyRow () None)) (TyVar "a")))
(DTypeSig true "newParseContext" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext")))))
(DFunDef false "newParseContext" () (EApp (EVar "newParseContextWith") (EVar "LocatedChecked")))
(DTypeSig true "newParseContextWith" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext"))))))
(DFunDef false "newParseContextWith" ((PVar "mode") (PVar "src") (PVar "toks") (PVar "offs")) (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOf") (EVar "src"))) (EVar "toks")) (EVar "offs")))
(DTypeSig true "newParseContextLines" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext")))))))
(DFunDef false "newParseContextLines" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs")) (EBlock (DoLet false false (PVar "located") (EMatch (EVar "mode") (arm (PCon "LocatedSyntax") () (EVar "True")) (arm (PCon "LocatedChecked") () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (ERecordCreate "ParseContext" ((fa "pcTokens" (EVar "toks")) (fa "pcOffsets" (EVar "offs")) (fa "pcLineStarts" (EVar "lineStarts")) (fa "pcTokenLines" (EIf (EVar "located") (EApp (EApp (EVar "tokenLineIndexes") (EVar "offs")) (EVar "lineStarts")) (ETuple (EApp (EVar "arrayFromList") (EListLit)) (EApp (EVar "arrayFromList") (EListLit))))) (fa "pcHasTab" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "src")))) (fa "pcLocated" (EVar "located")) (fa "pcGuardPositions" (EMatch (EVar "mode") (arm (PCon "UnlocatedChecked") () (EVar "True")) (arm (PCon "LocatedChecked") () (EVar "True")) (arm PWild () (EVar "False")))) (fa "pcDepth" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "pcCommas" (EApp (EVar "Ref") (EListLit))) (fa "pcUnits" (EApp (EVar "Ref") (EListLit))) (fa "pcDiscarded" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig true "contextTokens" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyCon "Token"))))
(DFunDef false "contextTokens" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcTokens"))
(DTypeSig true "contextOffsets" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "contextOffsets" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcOffsets"))
(DTypeSig true "contextLineStarts" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "contextLineStarts" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcLineStarts"))
(DTypeSig true "contextHasTab" (TyFun (TyCon "ParseContext") (TyCon "Bool")))
(DFunDef false "contextHasTab" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcHasTab"))
(DTypeSig true "runPWith" (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "runPWith" ((PVar "ctx") (PCon "ParserE" (PVar "f")) (PVar "pos")) (EApp (EApp (EVar "f") (EVar "ctx")) (EVar "pos")))
(DTypeSig true "runP" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "runP" ((PVar "p") (PVar "toks") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "UnlocatedSyntax")) (ELit (LString ""))) (EVar "toks")) (EApp (EVar "arrayFromList") (EListLit)))) (EVar "p")) (EVar "pos")))
(DTypeSig false "mapPR" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))
(DFunDef false "mapPR" ((PVar "f") (PCon "POk" (PVar "a") (PVar "pos"))) (EApp (EApp (EVar "POk") (EApp (EVar "f") (EVar "a"))) (EVar "pos")))
(DFunDef false "mapPR" (PWild (PCon "PErr" (PVar "e") (PVar "pos"))) (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos")))
(DFunDef false "mapPR" (PWild (PCon "PFatal" (PVar "e") (PVar "pos"))) (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos")))
(DImpl false "DeferredMappable" ((TyCon "ParserE")) () ((im "deferMap" ((PVar "f") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "mapPR") (EVar "f")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos"))))))))
(DTypeSig false "apPR" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyFun (TyVar "a") (TyVar "b"))) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))))
(DFunDef false "apPR" ((PVar "pf") (PVar "pa") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pf")) (EVar "pos")) (arm (PCon "POk" (PVar "f") (PVar "pos1")) () (EApp (EApp (EVar "mapPR") (EVar "f")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos1")))) (arm (PCon "PErr" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos1"))) (arm (PCon "PFatal" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos1")))))
(DImpl false "DeferredApplicative" ((TyCon "ParserE")) () ((im "deferPure" ((PVar "x")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "x")) (EVar "pos"))))) (im "deferAp" ((PVar "pf") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "apPR") (EVar "pf")) (EVar "pa")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig false "bindPR" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")))) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))))
(DFunDef false "bindPR" ((PVar "pa") (PVar "k") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos")) (arm (PCon "POk" (PVar "a") (PVar "pos1")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "k") (EVar "a"))) (EVar "pos1"))) (arm (PCon "PErr" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos1"))) (arm (PCon "PFatal" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos1")))))
(DImpl false "DeferredThenable" ((TyCon "ParserE")) () ((im "deferThen" ((PVar "pa") (PVar "k")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "bindPR") (EVar "pa")) (EVar "k")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig true "contextP" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "ParseContext")))
(DFunDef false "contextP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "ctx")) (EVar "pos")))))
(DTypeSig true "getPos" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Int")))
(DFunDef false "getPos" () (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "pos")) (EVar "pos")))))
(DTypeSig true "peekTok" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "peekTok" ((PVar "toks") (PVar "pos")) (EApp (EApp (EVar "tokenPeekTok") (EVar "toks")) (EVar "pos")))
(DTypeSig true "peekP" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peekP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig true "peek2P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek2P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "pos")))))
(DTypeSig true "peek3P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek3P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "pos")))))
(DTypeSig true "peek4P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek4P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (EVar "pos")))))
(DTypeSig true "advance" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "advance" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos")) (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm (PVar "t") () (EApp (EApp (EVar "POk") (EVar "t")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig true "emit" (TyFun (TyVar "a") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "emit" ((PVar "x")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos")) (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "x")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig true "expectTok" (TyFun (TyCon "Token") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "expectTok" ((PVar "t")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "x") (EVar "t")) (EMatch (EVar "x") (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (ELit LUnit)) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EApp (EApp (EVar "PErr") (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "pos"))))))))
(DTypeSig true "failP" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "failP" ((PVar "msg")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (EVar "msg"))) (EVar "pos")))))
(DTypeSig true "fatalP" (TyFun (TyCon "ParseDiagnosticKind") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "fatalP" ((PVar "kind")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))
(DTypeSig true "fatalProblemAtP" (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "fatalProblemAtP" ((PVar "kind") (PVar "pos0")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "_pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos0")))))
(DTypeSig true "fatalAtP" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "fatalAtP" ((PVar "msg") (PVar "pos0")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "_pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EVar "msg"))) (EVar "pos0")))))
(DTypeSig true "renderFail" (TyFun (TyCon "PFail") (TyCon "String")))
(DFunDef false "renderFail" ((PCon "FailMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "renderFail" ((PCon "FailProblem" (PVar "kind"))) (EApp (EVar "renderParseProblem") (EVar "kind")))
(DFunDef false "renderFail" ((PCon "FailExpect" (PVar "x") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "x")))) (ELit (LString "; expected "))) (EApp (EVar "$core.display") (EApp (EVar "expectedTokenMsg") (EVar "t")))) (ELit (LString ""))))
(DTypeSig true "failProblem" (TyFun (TyCon "PFail") (TyCon "ParseDiagnosticKind")))
(DFunDef false "failProblem" ((PCon "FailProblem" (PVar "kind"))) (EVar "kind"))
(DFunDef false "failProblem" ((PCon "FailExpect" (PCon "TEof") (PVar "expected"))) (EApp (EVar "UnexpectedEndExpected") (EApp (EVar "expectedTokenMsg") (EVar "expected"))))
(DFunDef false "failProblem" ((PVar "other")) (EApp (EVar "GenericParse") (EApp (EVar "renderFail") (EVar "other"))))
(DTypeSig true "mark" (TyFun (TyCon "ParseContext") (TyCon "ParseMark")))
(DFunDef false "mark" ((PVar "ctx")) (EApp (EApp (EApp (EApp (EVar "ParseMark") (EVar "ctx")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))))
(DTypeSig true "rewind" (TyFun (TyCon "ParseMark") (TyCon "Unit")))
(DFunDef false "rewind" ((PCon "ParseMark" (PVar "ctx") (PVar "depth") (PVar "commas") (PVar "units"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EVar "commas"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EVar "units")))))
(DTypeSig false "restore" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "restore" ((PVar "ctx") (PVar "depth") (PVar "commas") (PVar "units")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EVar "commas"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EVar "units")))))
(DTypeSig true "orElse" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "orElse" ((PVar "pa") (PVar "pb")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "ra" (PCon "PErr" (PVar "ea") (PVar "qa"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pb")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild (PVar "qb"))) () (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "qb") (EVar "pos")) (EBinOp ">" (EVar "qa") (EVar "pos"))) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "ea")) (EVar "qa")) (ELit LUnit))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "rb" (PCon "PErr" PWild (PVar "qb"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EIf (EBinOp ">" (EVar "qa") (EVar "qb")) (EVar "ra") (EVar "rb")))))))))))))))
(DTypeSig true "orElseFrom" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "orElseFrom" ((PVar "p") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PVar "r") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r"))))))))
(DTypeSig true "orElseFromMissed" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))))
(DFunDef false "orElseFromMissed" ((PVar "found") (PVar "wanted") (PVar "p") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild (PVar "qb"))) () (EBlock (DoExpr (EIf (EBinOp "==" (EVar "qb") (EVar "pos")) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "found")) (EVar "wanted"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PErr" PWild (PVar "qb"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EVar "qb")) (EApp (EApp (EVar "PErr") (EApp (EApp (EVar "FailExpect") (EVar "found")) (EVar "wanted"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "r")))))))))
(DTypeSig true "noteDiscarded" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteDiscarded" ((PVar "ctx") (PVar "f") (PVar "q")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDiscarded")) (arm (PCon "Some" (PTuple PWild (PVar "held"))) ((GBool (EBinOp ">" (EVar "held") (EVar "q")))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDiscarded")) (EApp (EVar "Some") (ETuple (EVar "f") (EVar "q")))))))
(DTypeSig true "forgetDiscarded" (TyFun (TyCon "ParseContext") (TyCon "Unit")))
(DFunDef false "forgetDiscarded" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDiscarded")) (EVar "None")))
(DTypeSig true "discardedBeyond" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "discardedBeyond" ((PVar "ctx") (PVar "pos")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDiscarded")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "q"))) ((GBool (EBinOp ">" (EVar "q") (EVar "pos")))) (EApp (EVar "Some") (ETuple (EVar "f") (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig true "reportedFailure" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "reportedFailure" ((PVar "ctx") (PVar "f") (PVar "pos")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "f") (EVar "pos"))) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))))
(DTypeSig true "reportedFatal" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "reportedFatal" ((PVar "ctx") (PCon "FailExpect" (PVar "x") (PVar "t")) (PVar "pos")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "pos")))
(DFunDef false "reportedFatal" (PWild (PVar "f") (PVar "pos")) (ETuple (EVar "f") (EVar "pos")))
(DTypeSig true "many" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "many" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "manyGo") (EVar "p")) (EVar "ctx")) (EVar "pos")) (EListLit)))))
(DTypeSig false "manyGo" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "manyGo" ((PVar "p") (PVar "ctx") (PVar "pos0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "acc")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "POk" (PVar "x") (PVar "q")) () (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EApp (EApp (EVar "go") (EVar "q")) (EBinOp "::" (EVar "x") (EVar "acc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "POk") (EApp (EVar "reverseL") (EBinOp "::" (EVar "x") (EVar "acc")))) (EVar "q")))))) (arm (PCon "PFatal" (PVar "e") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "q"))))) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EBlock (DoExpr (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "f")) (EVar "q")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "POk") (EApp (EVar "reverseL") (EVar "acc"))) (EVar "pos"))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "acc0"))))
(DTypeSig true "sepThen" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "sepThen" ((PVar "sep") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "sep")) (ELam (PWild) (EVar "p"))))
(DTypeSig true "sepBy1" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy1" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "sepThen") (EVar "sep")) (EVar "p")))) (ELam ((PVar "xs")) (EApp (EVar "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "locOfSpan" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc")))))
(DFunDef false "locOfSpan" ((PVar "ctx") (PVar "start") (PVar "end")) (EIf (EFieldAccess (EVar "ctx") "pcLocated") (EApp (EApp (EApp (EApp (EApp (EVar "locOfSpanLines") (EFieldAccess (EVar "ctx") "pcOffsets")) (EFieldAccess (EVar "ctx") "pcLineStarts")) (EFieldAccess (EVar "ctx") "pcTokenLines")) (EVar "start")) (EVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig true "spanLoc" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Loc")))))
(DFunDef false "spanLoc" ((PVar "start") (PVar "end")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "start")) (EVar "end"))) (EVar "pos")))))
(DTypeSig true "depthOf" (TyFun (TyCon "ParseContext") (TyCon "Int")))
(DFunDef false "depthOf" ((PVar "ctx")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth")))
(DTypeSig true "withDepth" (TyFun (TyCon "Int") (TyFun (TyCon "PFail") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "withDepth" ((PVar "limit") (PVar "problem") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoExpr (EIf (EBinOp ">=" (EVar "depth") (EVar "limit")) (EApp (EApp (EVar "PFatal") (EVar "problem")) (EVar "pos")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EVar "r")))))))))
(DTypeSig true "recordTrailingComma" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "recordTrailingComma" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "p") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EBinOp "::" (ETuple (EVar "el") (EVar "ec")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "recordUnitStart" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "recordUnitStart" ((PVar "k") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EBinOp "::" (ETuple (EVar "k") (EVar "sl") (EVar "sc")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "forgetLatestUnitStart" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "forgetLatestUnitStart" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "contextCues" (TyFun (TyCon "ParseContext") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "contextCues" ((PVar "ctx")) (ETuple (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits")))))
(DTypeSig true "unexpectedTokenMsg" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "unexpectedTokenMsg" ((PVar "t")) (EBinOp "++" (ELit (LString "unexpected ")) (EApp (EVar "unexpectedTokenText") (EVar "t"))))
(DTypeSig false "unexpectedTokenText" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "unexpectedTokenText" ((PCon "TInt" PWild PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TWideInt" PWild PWild PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TFloat" PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TString" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpOpen" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpMid" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpEnd" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TChar" PWild)) (ELit (LString "character literal")))
(DFunDef false "unexpectedTokenText" ((PCon "TByte" PWild)) (ELit (LString "byte literal")))
(DFunDef false "unexpectedTokenText" ((PCon "TNewline")) (ELit (LString "line break")))
(DFunDef false "unexpectedTokenText" ((PCon "TIndent")) (ELit (LString "indentation")))
(DFunDef false "unexpectedTokenText" ((PCon "TDedent")) (ELit (LString "end of block")))
(DFunDef false "unexpectedTokenText" ((PVar "t")) (EApp (EVar "describeToken") (EVar "t")))
(DTypeSig false "expectedTokenMsg" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "expectedTokenMsg" ((PCon "TIndent")) (ELit (LString "an indented block")))
(DFunDef false "expectedTokenMsg" ((PCon "TDedent")) (ELit (LString "the end of the block")))
(DFunDef false "expectedTokenMsg" ((PVar "t")) (EApp (EVar "describeToken") (EVar "t")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true) (mem "describeToken" false) (mem "peekTok" false "tokenPeekTok"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true) (mem "renderParseProblem" false))))
(DUse false (UseGroup ("frontend" "parse_positions") ((mem "locOfSpanLines" false) (mem "tokenLineIndexes" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartsOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DData Public "PR" ("a") ((variant "POk" (ConPos (TyVar "a") (TyCon "Int"))) (variant "PErr" (ConPos (TyCon "PFail") (TyCon "Int"))) (variant "PFatal" (ConPos (TyCon "PFail") (TyCon "Int")))) ())
(DData Public "PFail" () ((variant "FailMsg" (ConPos (TyCon "String"))) (variant "FailExpect" (ConPos (TyCon "Token") (TyCon "Token"))) (variant "FailProblem" (ConPos (TyCon "ParseDiagnosticKind")))) ())
(DData Public "ParseMode" () ((variant "UnlocatedSyntax" (ConPos)) (variant "LocatedSyntax" (ConPos)) (variant "UnlocatedChecked" (ConPos)) (variant "LocatedChecked" (ConPos))) ())
(DData Abstract "ParseContext" () ((variant "ParseContext" (ConNamed (field "pcTokens" (TyApp (TyCon "Array") (TyCon "Token"))) (field "pcOffsets" (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "pcLineStarts" (TyApp (TyCon "Array") (TyCon "Int"))) (field "pcTokenLines" (TyTuple (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Array") (TyCon "Int")))) (field "pcHasTab" (TyCon "Bool")) (field "pcLocated" (TyCon "Bool")) (field "pcGuardPositions" (TyCon "Bool")) (field "pcDepth" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "pcCommas" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (field "pcUnits" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (field "pcDiscarded" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "PFail") (TyCon "Int")))))))) ())
(DData Abstract "ParseMark" () ((variant "ParseMark" (ConPos (TyCon "ParseContext") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))) ())
(DData Public "ParserE" ("e" "a") ((variant "ParserE" (ConPos (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))) ())
(DTypeAlias true "Parser" ("a") (TyApp (TyApp (TyCon "ParserE") (TyRow () None)) (TyVar "a")))
(DTypeSig true "newParseContext" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext")))))
(DFunDef false "newParseContext" () (EApp (EVar "newParseContextWith") (EVar "LocatedChecked")))
(DTypeSig true "newParseContextWith" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext"))))))
(DFunDef false "newParseContextWith" ((PVar "mode") (PVar "src") (PVar "toks") (PVar "offs")) (EApp (EApp (EApp (EApp (EApp (EVar "newParseContextLines") (EVar "mode")) (EVar "src")) (EApp (EVar "lineStartsOf") (EVar "src"))) (EVar "toks")) (EVar "offs")))
(DTypeSig true "newParseContextLines" (TyFun (TyCon "ParseMode") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "ParseContext")))))))
(DFunDef false "newParseContextLines" ((PVar "mode") (PVar "src") (PVar "lineStarts") (PVar "toks") (PVar "offs")) (EBlock (DoLet false false (PVar "located") (EMatch (EVar "mode") (arm (PCon "LocatedSyntax") () (EVar "True")) (arm (PCon "LocatedChecked") () (EVar "True")) (arm PWild () (EVar "False")))) (DoExpr (ERecordCreate "ParseContext" ((fa "pcTokens" (EVar "toks")) (fa "pcOffsets" (EVar "offs")) (fa "pcLineStarts" (EVar "lineStarts")) (fa "pcTokenLines" (EIf (EVar "located") (EApp (EApp (EVar "tokenLineIndexes") (EVar "offs")) (EVar "lineStarts")) (ETuple (EApp (EVar "arrayFromList") (EListLit)) (EApp (EVar "arrayFromList") (EListLit))))) (fa "pcHasTab" (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\t"))) (EVar "src")))) (fa "pcLocated" (EVar "located")) (fa "pcGuardPositions" (EMatch (EVar "mode") (arm (PCon "UnlocatedChecked") () (EVar "True")) (arm (PCon "LocatedChecked") () (EVar "True")) (arm PWild () (EVar "False")))) (fa "pcDepth" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "pcCommas" (EApp (EVar "Ref") (EListLit))) (fa "pcUnits" (EApp (EVar "Ref") (EListLit))) (fa "pcDiscarded" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig true "contextTokens" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyCon "Token"))))
(DFunDef false "contextTokens" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcTokens"))
(DTypeSig true "contextOffsets" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "contextOffsets" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcOffsets"))
(DTypeSig true "contextLineStarts" (TyFun (TyCon "ParseContext") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "contextLineStarts" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcLineStarts"))
(DTypeSig true "contextHasTab" (TyFun (TyCon "ParseContext") (TyCon "Bool")))
(DFunDef false "contextHasTab" ((PVar "ctx")) (EFieldAccess (EVar "ctx") "pcHasTab"))
(DTypeSig true "runPWith" (TyFun (TyCon "ParseContext") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "runPWith" ((PVar "ctx") (PCon "ParserE" (PVar "f")) (PVar "pos")) (EApp (EApp (EVar "f") (EVar "ctx")) (EVar "pos")))
(DTypeSig true "runP" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "runP" ((PVar "p") (PVar "toks") (PVar "pos")) (EApp (EApp (EApp (EVar "runPWith") (EApp (EApp (EApp (EApp (EVar "newParseContextWith") (EVar "UnlocatedSyntax")) (ELit (LString ""))) (EVar "toks")) (EApp (EVar "arrayFromList") (EListLit)))) (EVar "p")) (EVar "pos")))
(DTypeSig false "mapPR" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "PR") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))
(DFunDef false "mapPR" ((PVar "f") (PCon "POk" (PVar "a") (PVar "pos"))) (EApp (EApp (EVar "POk") (EApp (EVar "f") (EVar "a"))) (EVar "pos")))
(DFunDef false "mapPR" (PWild (PCon "PErr" (PVar "e") (PVar "pos"))) (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos")))
(DFunDef false "mapPR" (PWild (PCon "PFatal" (PVar "e") (PVar "pos"))) (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos")))
(DImpl false "DeferredMappable" ((TyCon "ParserE")) () ((im "deferMap" ((PVar "f") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "mapPR") (EVar "f")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos"))))))))
(DTypeSig false "apPR" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyFun (TyVar "a") (TyVar "b"))) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))))
(DFunDef false "apPR" ((PVar "pf") (PVar "pa") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pf")) (EVar "pos")) (arm (PCon "POk" (PVar "f") (PVar "pos1")) () (EApp (EApp (EVar "mapPR") (EVar "f")) (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos1")))) (arm (PCon "PErr" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos1"))) (arm (PCon "PFatal" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos1")))))
(DImpl false "DeferredApplicative" ((TyCon "ParserE")) () ((im "deferPure" ((PVar "x")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "x")) (EVar "pos"))))) (im "deferAp" ((PVar "pf") (PVar "pa")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "apPR") (EVar "pf")) (EVar "pa")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig false "bindPR" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")))) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "b"))))))))
(DFunDef false "bindPR" ((PVar "pa") (PVar "k") (PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos")) (arm (PCon "POk" (PVar "a") (PVar "pos1")) () (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EApp (EVar "k") (EVar "a"))) (EVar "pos1"))) (arm (PCon "PErr" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PErr") (EVar "e")) (EVar "pos1"))) (arm (PCon "PFatal" (PVar "e") (PVar "pos1")) () (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "pos1")))))
(DImpl false "DeferredThenable" ((TyCon "ParserE")) () ((im "deferThen" ((PVar "pa") (PVar "k")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "bindPR") (EVar "pa")) (EVar "k")) (EVar "ctx")) (EVar "pos")))))))
(DTypeSig true "contextP" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "ParseContext")))
(DFunDef false "contextP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "ctx")) (EVar "pos")))))
(DTypeSig true "getPos" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Int")))
(DFunDef false "getPos" () (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EVar "pos")) (EVar "pos")))))
(DTypeSig true "peekTok" (TyFun (TyApp (TyCon "Array") (TyCon "Token")) (TyFun (TyCon "Int") (TyCon "Token"))))
(DFunDef false "peekTok" ((PVar "toks") (PVar "pos")) (EApp (EApp (EVar "tokenPeekTok") (EVar "toks")) (EVar "pos")))
(DTypeSig true "peekP" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peekP" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos"))) (EVar "pos")))))
(DTypeSig true "peek2P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek2P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EVar "pos")))))
(DTypeSig true "peek3P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek3P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "pos")))))
(DTypeSig true "peek4P" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "peek4P" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EBinOp "+" (EVar "pos") (ELit (LInt 3))))) (EVar "pos")))))
(DTypeSig true "advance" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Token")))
(DFunDef false "advance" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos")) (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm (PVar "t") () (EApp (EApp (EVar "POk") (EVar "t")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig true "emit" (TyFun (TyVar "a") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "emit" ((PVar "x")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EMatch (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos")) (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (EVar "x")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))))))
(DTypeSig true "expectTok" (TyFun (TyCon "Token") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "expectTok" ((PVar "t")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "peekTok") (EFieldAccess (EVar "ctx") "pcTokens")) (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "x") (EVar "t")) (EMatch (EVar "x") (arm (PCon "TEof") () (EApp (EApp (EVar "PErr") (EApp (EVar "FailProblem") (EVar "UnexpectedEnd"))) (EVar "pos"))) (arm PWild () (EApp (EApp (EVar "POk") (ELit LUnit)) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (EApp (EApp (EVar "PErr") (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "pos"))))))))
(DTypeSig true "failP" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "failP" ((PVar "msg")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "PErr") (EApp (EVar "FailMsg") (EVar "msg"))) (EVar "pos")))))
(DTypeSig true "fatalP" (TyFun (TyCon "ParseDiagnosticKind") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "fatalP" ((PVar "kind")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos")))))
(DTypeSig true "fatalProblemAtP" (TyFun (TyCon "ParseDiagnosticKind") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "fatalProblemAtP" ((PVar "kind") (PVar "pos0")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "_pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailProblem") (EVar "kind"))) (EVar "pos0")))))
(DTypeSig true "fatalAtP" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "fatalAtP" ((PVar "msg") (PVar "pos0")) (EApp (EVar "ParserE") (ELam ((PVar "_ctx") (PVar "_pos")) (EApp (EApp (EVar "PFatal") (EApp (EVar "FailMsg") (EVar "msg"))) (EVar "pos0")))))
(DTypeSig true "renderFail" (TyFun (TyCon "PFail") (TyCon "String")))
(DFunDef false "renderFail" ((PCon "FailMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "renderFail" ((PCon "FailProblem" (PVar "kind"))) (EApp (EVar "renderParseProblem") (EVar "kind")))
(DFunDef false "renderFail" ((PCon "FailExpect" (PVar "x") (PVar "t"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "unexpectedTokenMsg") (EVar "x")))) (ELit (LString "; expected "))) (EApp (EVar "$core.display") (EApp (EVar "expectedTokenMsg") (EVar "t")))) (ELit (LString ""))))
(DTypeSig true "failProblem" (TyFun (TyCon "PFail") (TyCon "ParseDiagnosticKind")))
(DFunDef false "failProblem" ((PCon "FailProblem" (PVar "kind"))) (EVar "kind"))
(DFunDef false "failProblem" ((PCon "FailExpect" (PCon "TEof") (PVar "expected"))) (EApp (EVar "UnexpectedEndExpected") (EApp (EVar "expectedTokenMsg") (EVar "expected"))))
(DFunDef false "failProblem" ((PVar "other")) (EApp (EVar "GenericParse") (EApp (EVar "renderFail") (EVar "other"))))
(DTypeSig true "mark" (TyFun (TyCon "ParseContext") (TyCon "ParseMark")))
(DFunDef false "mark" ((PVar "ctx")) (EApp (EApp (EApp (EApp (EVar "ParseMark") (EVar "ctx")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))))
(DTypeSig true "rewind" (TyFun (TyCon "ParseMark") (TyCon "Unit")))
(DFunDef false "rewind" ((PCon "ParseMark" (PVar "ctx") (PVar "depth") (PVar "commas") (PVar "units"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EVar "commas"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EVar "units")))))
(DTypeSig false "restore" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "restore" ((PVar "ctx") (PVar "depth") (PVar "commas") (PVar "units")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EVar "commas"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EVar "units")))))
(DTypeSig true "orElse#shadow" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "orElse#shadow" ((PVar "pa") (PVar "pb")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pa")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "ra" (PCon "PErr" (PVar "ea") (PVar "qa"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "pb")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild (PVar "qb"))) () (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "qb") (EVar "pos")) (EBinOp ">" (EVar "qa") (EVar "pos"))) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "ea")) (EVar "qa")) (ELit LUnit))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "rb" (PCon "PErr" PWild (PVar "qb"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EIf (EBinOp ">" (EVar "qa") (EVar "qb")) (EVar "ra") (EVar "rb")))))))))))))))
(DTypeSig true "orElseFrom" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))
(DFunDef false "orElseFrom" ((PVar "p") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild PWild)) () (EVar "r")) (arm (PVar "r") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r"))))))))
(DTypeSig true "orElseFromMissed" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyVar "a")))))))))
(DFunDef false "orElseFromMissed" ((PVar "found") (PVar "wanted") (PVar "p") (PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PAs "r" (PCon "POk" PWild (PVar "qb"))) () (EBlock (DoExpr (EIf (EBinOp "==" (EVar "qb") (EVar "pos")) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "found")) (EVar "wanted"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PFatal" PWild PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EVar "r")))) (arm (PAs "r" (PCon "PErr" PWild (PVar "qb"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EVar "qb")) (EApp (EApp (EVar "PErr") (EApp (EApp (EVar "FailExpect") (EVar "found")) (EVar "wanted"))) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "r")))))))))
(DTypeSig true "noteDiscarded" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteDiscarded" ((PVar "ctx") (PVar "f") (PVar "q")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDiscarded")) (arm (PCon "Some" (PTuple PWild (PVar "held"))) ((GBool (EBinOp ">" (EVar "held") (EVar "q")))) (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDiscarded")) (EApp (EVar "Some") (ETuple (EVar "f") (EVar "q")))))))
(DTypeSig true "forgetDiscarded" (TyFun (TyCon "ParseContext") (TyCon "Unit")))
(DFunDef false "forgetDiscarded" ((PVar "ctx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDiscarded")) (EVar "None")))
(DTypeSig true "discardedBeyond" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "discardedBeyond" ((PVar "ctx") (PVar "pos")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDiscarded")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "q"))) ((GBool (EBinOp ">" (EVar "q") (EVar "pos")))) (EApp (EVar "Some") (ETuple (EVar "f") (EVar "q")))) (arm PWild () (EVar "None"))))
(DTypeSig true "reportedFailure" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "reportedFailure" ((PVar "ctx") (PVar "f") (PVar "pos")) (EApp (EApp (EVar "optionOr") (ETuple (EVar "f") (EVar "pos"))) (EApp (EApp (EVar "discardedBeyond") (EVar "ctx")) (EVar "pos"))))
(DTypeSig true "reportedFatal" (TyFun (TyCon "ParseContext") (TyFun (TyCon "PFail") (TyFun (TyCon "Int") (TyTuple (TyCon "PFail") (TyCon "Int"))))))
(DFunDef false "reportedFatal" ((PVar "ctx") (PCon "FailExpect" (PVar "x") (PVar "t")) (PVar "pos")) (EApp (EApp (EApp (EVar "reportedFailure") (EVar "ctx")) (EApp (EApp (EVar "FailExpect") (EVar "x")) (EVar "t"))) (EVar "pos")))
(DFunDef false "reportedFatal" (PWild (PVar "f") (PVar "pos")) (ETuple (EVar "f") (EVar "pos")))
(DTypeSig true "many" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "many" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EApp (EApp (EVar "manyGo") (EVar "p")) (EVar "ctx")) (EVar "pos")) (EListLit)))))
(DTypeSig false "manyGo" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "PR") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "manyGo" ((PVar "p") (PVar "ctx") (PVar "pos0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "pos") (PVar "acc")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoLet false false (PVar "commas") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (DoLet false false (PVar "units") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos")) (arm (PCon "POk" (PVar "x") (PVar "q")) () (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EApp (EApp (EVar "go") (EVar "q")) (EBinOp "::" (EVar "x") (EVar "acc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "POk") (EApp (EVar "reverseL") (EBinOp "::" (EVar "x") (EVar "acc")))) (EVar "q")))))) (arm (PCon "PFatal" (PVar "e") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "PFatal") (EVar "e")) (EVar "q"))))) (arm (PCon "PErr" (PVar "f") (PVar "q")) () (EBlock (DoExpr (EIf (EBinOp ">" (EVar "q") (EVar "pos")) (EApp (EApp (EApp (EVar "noteDiscarded") (EVar "ctx")) (EVar "f")) (EVar "q")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "restore") (EVar "ctx")) (EVar "depth")) (EVar "commas")) (EVar "units"))) (DoExpr (EApp (EApp (EVar "POk") (EApp (EVar "reverseL") (EVar "acc"))) (EVar "pos"))))))))))) (EApp (EApp (EVar "go") (EVar "pos0")) (EVar "acc0"))))
(DTypeSig true "sepThen" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "sepThen" ((PVar "sep") (PVar "p")) (EApp (EApp (EVar "$core.deferThen") (EVar "sep")) (ELam (PWild) (EVar "p"))))
(DTypeSig true "sepBy1" (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "b")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sepBy1" ((PVar "p") (PVar "sep")) (EApp (EApp (EVar "$core.deferThen") (EVar "p")) (ELam ((PVar "x")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "many") (EApp (EApp (EVar "sepThen") (EVar "sep")) (EVar "p")))) (ELam ((PVar "xs")) (EApp (EMethodRef "deferPure") (EBinOp "::" (EVar "x") (EVar "xs"))))))))
(DTypeSig true "locOfSpan" (TyFun (TyCon "ParseContext") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc")))))
(DFunDef false "locOfSpan" ((PVar "ctx") (PVar "start") (PVar "end")) (EIf (EFieldAccess (EVar "ctx") "pcLocated") (EApp (EApp (EApp (EApp (EApp (EVar "locOfSpanLines") (EFieldAccess (EVar "ctx") "pcOffsets")) (EFieldAccess (EVar "ctx") "pcLineStarts")) (EFieldAccess (EVar "ctx") "pcTokenLines")) (EVar "start")) (EVar "end")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))
(DTypeSig true "spanLoc" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Loc")))))
(DFunDef false "spanLoc" ((PVar "start") (PVar "end")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EApp (EApp (EVar "POk") (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "start")) (EVar "end"))) (EVar "pos")))))
(DTypeSig true "depthOf" (TyFun (TyCon "ParseContext") (TyCon "Int")))
(DFunDef false "depthOf" ((PVar "ctx")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth")))
(DTypeSig true "withDepth" (TyFun (TyCon "Int") (TyFun (TyCon "PFail") (TyFun (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyVar "a"))))))
(DFunDef false "withDepth" ((PVar "limit") (PVar "problem") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PVar "depth") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcDepth"))) (DoExpr (EIf (EBinOp ">=" (EVar "depth") (EVar "limit")) (EApp (EApp (EVar "PFatal") (EVar "problem")) (EVar "pos")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "runPWith") (EVar "ctx")) (EVar "p")) (EVar "pos"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcDepth")) (EVar "depth"))) (DoExpr (EVar "r")))))))))
(DTypeSig true "recordTrailingComma" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "recordTrailingComma" ((PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EBinOp "+" (EVar "p") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcCommas")) (EBinOp "::" (ETuple (EVar "el") (EVar "ec")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "recordUnitStart" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit")))))
(DFunDef false "recordUnitStart" ((PVar "k") (PVar "p")) (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild) (EApp (EApp (EApp (EVar "locOfSpan") (EVar "ctx")) (EVar "p")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EBinOp "::" (ETuple (EVar "k") (EVar "sl") (EVar "sc")) (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "forgetLatestUnitStart" (TyApp (TyApp (TyCon "ParserE") (TyVar "e")) (TyCon "Unit")))
(DFunDef false "forgetLatestUnitStart" () (EApp (EVar "ParserE") (ELam ((PVar "ctx") (PVar "pos")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "ctx") "pcUnits")) (EMatch (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "POk") (ELit LUnit)) (EVar "pos")))))))
(DTypeSig true "contextCues" (TyFun (TyCon "ParseContext") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "contextCues" ((PVar "ctx")) (ETuple (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcCommas"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "ctx") "pcUnits")))))
(DTypeSig true "unexpectedTokenMsg" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "unexpectedTokenMsg" ((PVar "t")) (EBinOp "++" (ELit (LString "unexpected ")) (EApp (EVar "unexpectedTokenText") (EVar "t"))))
(DTypeSig false "unexpectedTokenText" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "unexpectedTokenText" ((PCon "TInt" PWild PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TWideInt" PWild PWild PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TFloat" PWild)) (ELit (LString "number")))
(DFunDef false "unexpectedTokenText" ((PCon "TString" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpOpen" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpMid" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TInterpEnd" PWild)) (ELit (LString "string")))
(DFunDef false "unexpectedTokenText" ((PCon "TChar" PWild)) (ELit (LString "character literal")))
(DFunDef false "unexpectedTokenText" ((PCon "TByte" PWild)) (ELit (LString "byte literal")))
(DFunDef false "unexpectedTokenText" ((PCon "TNewline")) (ELit (LString "line break")))
(DFunDef false "unexpectedTokenText" ((PCon "TIndent")) (ELit (LString "indentation")))
(DFunDef false "unexpectedTokenText" ((PCon "TDedent")) (ELit (LString "end of block")))
(DFunDef false "unexpectedTokenText" ((PVar "t")) (EApp (EVar "describeToken") (EVar "t")))
(DTypeSig false "expectedTokenMsg" (TyFun (TyCon "Token") (TyCon "String")))
(DFunDef false "expectedTokenMsg" ((PCon "TIndent")) (ELit (LString "an indented block")))
(DFunDef false "expectedTokenMsg" ((PCon "TDedent")) (ELit (LString "the end of the block")))
(DFunDef false "expectedTokenMsg" ((PVar "t")) (EApp (EVar "describeToken") (EVar "t")))
