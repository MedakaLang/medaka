# META
source_lines=266
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/completion_site.mdk — what an editor's completion request asks for, from
-- the text around the cursor alone: the part of the name already written, and which kind
-- of name stands there.

import array.{sliceClamped}
import frontend.ast.{Decl, Loc(..)}
import frontend.lexer.{Token(..), tokenizeWithOffsetPairs}
import list.{drop, findMap, reverse, take, takeWhile, unique, zip}
import string.{join, splitOnce, trim, trimLeft}
import support.char.{isIdentChar}
import support.source_index.{
  indexSource, offsetToSourcePosition, sourcePositionToOffset
}
import tools.lint_scope.{
  Binder(..), binderOf, buildScopes, isLocalBinder, localBinders
}
import tools.receivers.{Receiver(..), boundReceiver, receiverOf}
import tools.source_repair.{declarationAlone}
import frontend.parser.{parseLocatedResult}
import tools.name_places.{NamePlace(..), isUpperName, placeAt}
import tools.source_tokens.{Tok(..), identifiersAmong, recordHeads}

-- What a name at the cursor would be.
public export data Wanted =
  -- a field of the record it is read from or updated in
  | FieldOf Receiver
  -- a label in the braces of the constructor, as it is written
  | LabelOf String
  -- a member of the module of this path, in the braces of an import
  | MemberOf String
  -- a name of the kind its place calls for, after the qualifier or bare
  | NameIn NamePlace (Option String)
  -- a segment of a module's path, the start of a declaration, a field of what is no name
  | Unknown

-- [stPrefix] is the name as far as it is written and [stAt] where it starts, a line from
-- 1 and a column.  [stText] is the source with some name there, which the source itself
-- is when a part of one is written.
public export data CompletionSite = {
  stPrefix : String,
  stAt : (Int, Int),
  stText : String,
  stWanted : Wanted,
}

{- | The site at an offset of [src], counted in characters. -}
export
completionSiteAt : String -> Int -> CompletionSite
completionSiteAt src offset =
  let chars = stringToChars src
  let start = nameStart chars offset
  let prefix = stringFromChars (sliceClamped start offset chars)
  let text =
    if prefix == "" then
      stringConcat [
        stringSlice 0 offset src,
        if qualifies chars start then "X" else "x",
        stringSlice offset (stringLength src) src,
      ]
    else
      src
  let (tokens, offsets) = tokenizeWithOffsetPairs text
  CompletionSite {
    stPrefix = prefix,
    stAt = optionOr (1, 0) (offsetToSourcePosition (indexSource text) start),
    stText = text,
    stWanted = wantedAt text start tokens offsets,
  }

nameStart : Array Char -> Int -> Int
nameStart chars i =
  if i > 0 && isIdentChar (arrayGetUnsafe (i - 1) chars) then
    nameStart chars (i - 1)
  else
    i

-- Whether the `.` before [start] follows a capitalised name.
qualifies : Array Char -> Int -> Bool
qualifies chars start =
  start > 1
    && arrayGetUnsafe (start - 1) chars == '.'
    && isUpperName
      (stringFromChars
        (sliceClamped (nameStart chars (start - 1)) (start - 1) chars))

wantedAt : String -> Int -> List Token -> List (Int, Int) -> Wanted
wantedAt text start tokens offsets =
  let place = placeAt start tokens offsets
  let names = identifiersAmong text tokens offsets
  let position = offsetToSourcePosition (indexSource text) start
  let before =
    zip tokens offsets |> filter ((_, (_, end)) => end <= start) |> reverse
  let receiver = option Unknown FieldOf (receiverOf before)
  let isHere t = match t.tkLoc
    Loc _ line col _ _ => position == Some (line, col)
  match (reverse (takeWhile (not << isHere) names), find isHere names)
    (_, None) => Unknown
    (earlier, Some here) =>
      let owner = earlier |> take 1
      if here.tkPath then
        Unknown
      else if place == PlaceImport then
        if here.tkBraced then MemberOf (openImport text before) else Unknown
      else if here.tkAfterDot then match owner
        [t] if touches t here =>
          if t.tkQualifier then NameIn place (Some t.tkText) else receiver
        _ => receiver
      else match headAt text here
        Some head => match find (t => t.tkLoc == head) names
          Some t if isUpperName t.tkText => LabelOf (qualified names t)
          _ => receiver
        None if startsLabel before => receiver
        None => NameIn place None

-- Whether a label of an update may stand after the tokens [before].
startsLabel : List (Token, (Int, Int)) -> Bool
startsLabel (before@((TComma | TPipe, _) :: _)) = isSome (receiverOf before)
startsLabel _ = False

-- The path of the import whose braces are open, as it is written.  [before] is what is
-- written up to the cursor, the last first.
openImport : String -> List (Token, (Int, Int)) -> String
openImport text before =
  let path = findMap importEnd before |> optionOr 0
  let rest = stringSlice path (stringLength text) text
  trim (option rest fst (splitOnce ".{" rest))

importEnd : (Token, (Int, Int)) -> Option Int
importEnd (TImport, (_, end)) = Some end
importEnd _ = None

touches : Tok -> Tok -> Bool
touches t next = match (t.tkLoc, next.tkLoc)
  (Loc _ _ _ line end, Loc _ line2 col _ _) => line == line2 && end + 1 == col

-- [head] with the qualifier it is written under.
qualified : List Tok -> Tok -> String
qualified names head = match find (t => t.tkQualifier && touches t head) names
  Some t => "\{t.tkText}.\{head.tkText}"
  None => head.tkText

headAt : String -> Tok -> Option Loc
headAt text here =
  find ((label, _) => label == here.tkLoc) (recordHeads text) |> map snd

{- | The local names an expression at the site sees, each as it is bound there. -}
export
localsInScope : CompletionSite -> List Binder
localsInScope site =
  let (line, col) = site.stAt
  let index = indexSource site.stText
  optionOr [] (do
    from <- sourcePositionToOffset index line col
    findMap localsAt (writings site (from, from + stringLength site.stPrefix)))

{- | The text of the site with [receiver], bound to the name `receivedValue 0`, in the
   place of what reads its field, so that the type of that name is the receiver's. -}
export
receiverText : CompletionSite -> Receiver -> Option String
receiverText site receiver = do
  let (line, col) = site.stAt
  let index = indexSource site.stText
  start <- sourcePositionToOffset index line col
  let Receiver { reWhole, reFrom, reTo } = receiver
  let bound = boundReceiver 0 (stringSlice reFrom reTo site.stText)
  writings site (reWhole, start + stringLength site.stPrefix)
    |> map (writing => writing.wrWith bound)
    |> find (text => isSome (declarationOf line text))

-- A text of the site with something else written at a place of it.
data Writing = { wrLine : Int, wrFrom : Int, wrWith : String -> String }

-- The texts to try with something else written over [from] to [to]: as the source is,
-- without what the line has after it, and as all its line has.  The line of a cursor
-- is most often what does not parse, in what follows or in how it starts.
writings : CompletionSite -> (Int, Int) -> List Writing
writings site (from, to) =
  let text = site.stText
  let chars = stringToChars text
  let (line, _) = site.stAt
  let first = lineStart chars from
  let last = lineEnd chars to
  let before = stringSlice 0 from text
  let after = stringSlice last (stringLength text) text
  let written = stringSlice first from text
  let indent = stringLength written - stringLength (trimLeft written)
  let closers = openClosers written
  [
    Writing {
      wrLine = line,
      wrFrom = from,
      wrWith =
        new =>
          stringConcat [before, new, stringSlice to (stringLength text) text],
    },
    Writing {
      wrLine = line,
      wrFrom = from,
      wrWith = new => stringConcat [before, new, closers, after],
    },
    Writing {
      wrLine = line,
      wrFrom = first + indent,
      wrWith =
        new => stringConcat [stringSlice 0 (first + indent) text, new, after],
    },
  ]

lineStart : Array Char -> Int -> Int
lineStart chars i =
  if i > 0 && arrayGetUnsafe (i - 1) chars /= '\n' then
    lineStart chars (i - 1)
  else
    i

lineEnd : Array Char -> Int -> Int
lineEnd chars i =
  if i < arrayLength chars && not (isLineEnd (arrayGetUnsafe i chars)) then
    lineEnd chars (i + 1)
  else
    i

isLineEnd : Char -> Bool
isLineEnd c = c == '\n' || c == '\r'

-- What closes the brackets [written] leaves open.
openClosers : String -> String
openClosers written =
  let (tokens, _) = tokenizeWithOffsetPairs written
  join "" (fold step [] tokens)
  where
    step open token = match token
      TLParen => ")" :: open
      TLBracket | TLBracketTight => "]" :: open
      TLBrace | TDotLBrace => "}" :: open
      TLArray => "|]" :: open
      TRParen | TRBracket | TRBrace | TRArray => drop 1 open
      _ => open

-- The declaration that has the line [line], when it parses.
declarationOf : Int -> String -> Option (List Decl)
declarationOf line text =
  toOption (parseLocatedResult (declarationAlone line text))

-- The locals seen at the place of [writing], when its declaration parses.
localsAt : Writing -> Option (List Binder)
localsAt writing = do
  let Writing { wrLine = line, wrFrom = from, wrWith = with' } = writing
  plain <- declarationOf line (with' "x")
  let candidates =
    buildScopes plain |> localBinders |> map (b => b.binderName) |> unique
  -- every candidate as a use at the site, so one parse says what each is there
  let asked = with' "(\{join ", " candidates}, ())"
  decls <- declarationOf line asked
  let scopes = buildScopes decls
  let index = indexSource asked
  let boundAt offset = do
    (l, c) <- offsetToSourcePosition index offset
    binder <- binderOf scopes (Loc "" l c l c)
    let (Loc _ bl bc _ _) = binder.binderSpan
    if isLocalBinder binder && (bl, bc) /= (l, c) then Some binder else None
  Some (filterMap boundAt (startsOf (from + 1) candidates))
  where
    startsOf _ [] = []
    startsOf at (name :: rest) =
      at :: startsOf (at + stringLength name + 2) rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "take" false) (mem "takeWhile" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "splitOnce" false) (mem "trim" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false) (mem "localBinders" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receiverOf" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "declarationAlone" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false) (mem "placeAt" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifiersAmong" false) (mem "recordHeads" false))))
(DData Public "Wanted" () ((variant "FieldOf" (ConPos (TyCon "Receiver"))) (variant "LabelOf" (ConPos (TyCon "String"))) (variant "MemberOf" (ConPos (TyCon "String"))) (variant "NameIn" (ConPos (TyCon "NamePlace") (TyApp (TyCon "Option") (TyCon "String")))) (variant "Unknown" (ConPos))) ())
(DData Public "CompletionSite" () ((variant "CompletionSite" (ConNamed (field "stPrefix" (TyCon "String")) (field "stAt" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "stText" (TyCon "String")) (field "stWanted" (TyCon "Wanted"))))) ())
(DTypeSig true "completionSiteAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CompletionSite"))))
(DFunDef false "completionSiteAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "start") (EApp (EApp (EVar "nameStart") (EVar "chars")) (EVar "offset"))) (DoLet false false (PVar "prefix") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "start")) (EVar "offset")) (EVar "chars")))) (DoLet false false (PVar "text") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "offset")) (EVar "src")) (EIf (EApp (EApp (EVar "qualifies") (EVar "chars")) (EVar "start")) (ELit (LString "X")) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "offset")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (ERecordCreate "CompletionSite" ((fa "stPrefix" (EVar "prefix")) (fa "stAt" (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "text"))) (EVar "start")))) (fa "stText" (EVar "text")) (fa "stWanted" (EApp (EApp (EApp (EApp (EVar "wantedAt") (EVar "text")) (EVar "start")) (EVar "tokens")) (EVar "offsets"))))))))
(DTypeSig false "nameStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nameStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")))) (EApp (EApp (EVar "nameStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "qualifies" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "qualifies" ((PVar "chars") (PVar "start")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "start") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "start") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar ".")))) (EApp (EVar "isUpperName") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EApp (EApp (EVar "nameStart") (EVar "chars")) (EBinOp "-" (EVar "start") (ELit (LInt 1))))) (EBinOp "-" (EVar "start") (ELit (LInt 1)))) (EVar "chars"))))))
(DTypeSig false "wantedAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Wanted"))))))
(DFunDef false "wantedAt" ((PVar "text") (PVar "start") (PVar "tokens") (PVar "offsets")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "placeAt") (EVar "start")) (EVar "tokens")) (EVar "offsets"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "text")) (EVar "tokens")) (EVar "offsets"))) (DoLet false false (PVar "position") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "text"))) (EVar "start"))) (DoLet false false (PVar "before") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")) (EApp (EVar "filter") (ELam ((PTuple PWild (PTuple PWild (PVar "end")))) (EBinOp "<=" (EVar "end") (EVar "start"))))) (EVar "reverse"))) (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "option") (EVar "Unknown")) (EVar "FieldOf")) (EApp (EVar "receiverOf") (EVar "before")))) (DoLet false true (PVar "isHere") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (EBinOp "==" (EVar "position") (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col")))))))) (DoExpr (EMatch (ETuple (EApp (EVar "reverse") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EVar "isHere"))) (EVar "names"))) (EApp (EApp (EVar "find") (EVar "isHere")) (EVar "names"))) (arm (PTuple PWild (PCon "None")) () (EVar "Unknown")) (arm (PTuple (PVar "earlier") (PCon "Some" (PVar "here"))) () (EBlock (DoLet false false (PVar "owner") (EBinOp "|>" (EVar "earlier") (EApp (EVar "take") (ELit (LInt 1))))) (DoExpr (EIf (EFieldAccess (EVar "here") "tkPath") (EVar "Unknown") (EIf (EBinOp "==" (EVar "place") (EVar "PlaceImport")) (EIf (EFieldAccess (EVar "here") "tkBraced") (EApp (EVar "MemberOf") (EApp (EApp (EVar "openImport") (EVar "text")) (EVar "before"))) (EVar "Unknown")) (EIf (EFieldAccess (EVar "here") "tkAfterDot") (EMatch (EVar "owner") (arm (PList (PVar "t")) ((GBool (EApp (EApp (EVar "touches") (EVar "t")) (EVar "here")))) (EIf (EFieldAccess (EVar "t") "tkQualifier") (EApp (EApp (EVar "NameIn") (EVar "place")) (EApp (EVar "Some") (EFieldAccess (EVar "t") "tkText"))) (EVar "receiver"))) (arm PWild () (EVar "receiver"))) (EMatch (EApp (EApp (EVar "headAt") (EVar "text")) (EVar "here")) (arm (PCon "Some" (PVar "head")) () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkLoc") (EVar "head")))) (EVar "names")) (arm (PCon "Some" (PVar "t")) ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "t") "tkText")))) (EApp (EVar "LabelOf") (EApp (EApp (EVar "qualified") (EVar "names")) (EVar "t")))) (arm PWild () (EVar "receiver")))) (arm (PCon "None") ((GBool (EApp (EVar "startsLabel") (EVar "before")))) (EVar "receiver")) (arm (PCon "None") () (EApp (EApp (EVar "NameIn") (EVar "place")) (EVar "None"))))))))))))))
(DTypeSig false "startsLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyCon "Bool")))
(DFunDef false "startsLabel" ((PAs "before" (PCons (PTuple (POr (PCon "TComma") (PCon "TPipe")) PWild) PWild))) (EApp (EVar "isSome") (EApp (EVar "receiverOf") (EVar "before"))))
(DFunDef false "startsLabel" (PWild) (EVar "False"))
(DTypeSig false "openImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyCon "String"))))
(DFunDef false "openImport" ((PVar "text") (PVar "before")) (EBlock (DoLet false false (PVar "path") (EBinOp "|>" (EApp (EApp (EVar "findMap") (EVar "importEnd")) (EVar "before")) (EApp (EVar "optionOr") (ELit (LInt 0))))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EVar "path")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EApp (EVar "option") (EVar "rest")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString ".{"))) (EVar "rest")))))))
(DTypeSig false "importEnd" (TyFun (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "importEnd" ((PTuple (PCon "TImport") (PTuple PWild (PVar "end")))) (EApp (EVar "Some") (EVar "end")))
(DFunDef false "importEnd" (PWild) (EVar "None"))
(DTypeSig false "touches" (TyFun (TyCon "Tok") (TyFun (TyCon "Tok") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "t") (PVar "next")) (EMatch (ETuple (EFieldAccess (EVar "t") "tkLoc") (EFieldAccess (EVar "next") "tkLoc")) (arm (PTuple (PCon "Loc" PWild PWild PWild (PVar "line") (PVar "end")) (PCon "Loc" PWild (PVar "line2") (PVar "col") PWild PWild)) () (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "line2")) (EBinOp "==" (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EVar "col"))))))
(DTypeSig false "qualified" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "String"))))
(DFunDef false "qualified" ((PVar "names") (PVar "head")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkQualifier") (EApp (EApp (EVar "touches") (EVar "t")) (EVar "head"))))) (EVar "names")) (arm (PCon "Some" (PVar "t")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "t") "tkText"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "head") "tkText"))) (ELit (LString "")))) (arm (PCon "None") () (EFieldAccess (EVar "head") "tkText"))))
(DTypeSig false "headAt" (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "headAt" ((PVar "text") (PVar "here")) (EBinOp "|>" (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "label") PWild)) (EBinOp "==" (EVar "label") (EFieldAccess (EVar "here") "tkLoc")))) (EApp (EVar "recordHeads") (EVar "text"))) (EApp (EVar "map") (EVar "snd"))))
(DTypeSig true "localsInScope" (TyFun (TyCon "CompletionSite") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "localsInScope" ((PVar "site")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EFieldAccess (EVar "site") "stAt")) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "site") "stText"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "from")) (EApp (EApp (EVar "findMap") (EVar "localsAt")) (EApp (EApp (EVar "writings") (EVar "site")) (ETuple (EVar "from") (EBinOp "+" (EVar "from") (EApp (EVar "stringLength") (EFieldAccess (EVar "site") "stPrefix"))))))))))))
(DTypeSig true "receiverText" (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Receiver") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "receiverText" ((PVar "site") (PVar "receiver")) (ELet false (PTuple (PVar "line") (PVar "col")) (EFieldAccess (EVar "site") "stAt") (ELet false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "start")) (ELet false (PRec "Receiver" ((rf "reWhole" None) (rf "reFrom" None) (rf "reTo" None)) false) (EVar "receiver") (ELet false (PVar "bound") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "reFrom")) (EVar "reTo")) (EFieldAccess (EVar "site") "stText"))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "writings") (EVar "site")) (ETuple (EVar "reWhole") (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EFieldAccess (EVar "site") "stPrefix"))))) (EApp (EVar "map") (ELam ((PVar "writing")) (EApp (EFieldAccess (EVar "writing") "wrWith") (EVar "bound"))))) (EApp (EVar "find") (ELam ((PVar "text")) (EApp (EVar "isSome") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EVar "text")))))))))))))
(DData Private "Writing" () ((variant "Writing" (ConNamed (field "wrLine" (TyCon "Int")) (field "wrFrom" (TyCon "Int")) (field "wrWith" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig false "writings" (TyFun (TyCon "CompletionSite") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Writing")))))
(DFunDef false "writings" ((PVar "site") (PTuple (PVar "from") (PVar "to"))) (EBlock (DoLet false false (PVar "text") (EFieldAccess (EVar "site") "stText")) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PTuple (PVar "line") PWild) (EFieldAccess (EVar "site") "stAt")) (DoLet false false (PVar "first") (EApp (EApp (EVar "lineStart") (EVar "chars")) (EVar "from"))) (DoLet false false (PVar "last") (EApp (EApp (EVar "lineEnd") (EVar "chars")) (EVar "to"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EVar "last")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "first")) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "indent") (EBinOp "-" (EApp (EVar "stringLength") (EVar "written")) (EApp (EVar "stringLength") (EApp (EVar "trimLeft") (EVar "written"))))) (DoLet false false (PVar "closers") (EApp (EVar "openClosers") (EVar "written"))) (DoExpr (EListLit (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EVar "from")) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EVar "before") (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EVar "to")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text")))))))) (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EVar "from")) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EVar "before") (EVar "new") (EVar "closers") (EVar "after"))))))) (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EBinOp "+" (EVar "first") (EVar "indent"))) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "first") (EVar "indent"))) (EVar "text")) (EVar "new") (EVar "after")))))))))))
(DTypeSig false "lineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "\n")))) (EApp (EApp (EVar "lineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "not") (EApp (EVar "isLineEnd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))))) (EApp (EApp (EVar "lineEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "isLineEnd" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLineEnd" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))))
(DTypeSig false "openClosers" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "openClosers" ((PVar "written")) (ELetGroup ((lgb "step" (clause ((PVar "open") (PVar "token")) (EMatch (EVar "token") (arm (PCon "TLParen") () (EBinOp "::" (ELit (LString ")")) (EVar "open"))) (arm (POr (PCon "TLBracket") (PCon "TLBracketTight")) () (EBinOp "::" (ELit (LString "]")) (EVar "open"))) (arm (POr (PCon "TLBrace") (PCon "TDotLBrace")) () (EBinOp "::" (ELit (LString "}")) (EVar "open"))) (arm (PCon "TLArray") () (EBinOp "::" (ELit (LString "|]")) (EVar "open"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (arm PWild () (EVar "open")))))) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "written"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (EListLit)) (EVar "tokens")))))))
(DTypeSig false "declarationOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "declarationOf" ((PVar "line") (PVar "text")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EApp (EApp (EVar "declarationAlone") (EVar "line")) (EVar "text")))))
(DTypeSig false "localsAt" (TyFun (TyCon "Writing") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Binder")))))
(DFunDef false "localsAt" ((PVar "writing")) (ELetGroup ((lgb "startsOf" (clause (PWild (PList)) (EListLit)) (clause ((PVar "at") (PCons (PVar "name") (PVar "rest"))) (EBinOp "::" (EVar "at") (EApp (EApp (EVar "startsOf") (EBinOp "+" (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "name"))) (ELit (LInt 2)))) (EVar "rest")))))) (ELet false (PRec "Writing" ((rf "wrLine" (PVar "line")) (rf "wrFrom" (PVar "from")) (rf "wrWith" (PVar "with'"))) false) (EVar "writing") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EApp (EVar "with'") (ELit (LString "x"))))) (ELam ((PVar "plain")) (ELet false (PVar "candidates") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "buildScopes") (EVar "plain")) (EVar "localBinders")) (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderName")))) (EVar "unique")) (ELet false (PVar "asked") (EApp (EVar "with'") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "candidates")))) (ELit (LString ", ())")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EVar "asked"))) (ELam ((PVar "decls")) (ELet false (PVar "scopes") (EApp (EVar "buildScopes") (EVar "decls")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "asked")) (ELet false (PVar "boundAt") (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "l")) (EVar "c")) (EVar "l")) (EVar "c")))) (ELam ((PVar "binder")) (ELet false (PCon "Loc" PWild (PVar "bl") (PVar "bc") PWild PWild) (EFieldAccess (EVar "binder") "binderSpan") (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "/=" (ETuple (EVar "bl") (EVar "bc")) (ETuple (EVar "l") (EVar "c")))) (EApp (EVar "Some") (EVar "binder")) (EVar "None")))))))))) (EApp (EVar "Some") (EApp (EApp (EVar "filterMap") (EVar "boundAt")) (EApp (EApp (EVar "startsOf") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EVar "candidates"))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "sliceClamped" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "take" false) (mem "takeWhile" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "splitOnce" false) (mem "trim" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false) (mem "localBinders" false))))
(DUse false (UseGroup ("tools" "receivers") ((mem "Receiver" true) (mem "boundReceiver" false) (mem "receiverOf" false))))
(DUse false (UseGroup ("tools" "source_repair") ((mem "declarationAlone" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false) (mem "placeAt" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifiersAmong" false) (mem "recordHeads" false))))
(DData Public "Wanted" () ((variant "FieldOf" (ConPos (TyCon "Receiver"))) (variant "LabelOf" (ConPos (TyCon "String"))) (variant "MemberOf" (ConPos (TyCon "String"))) (variant "NameIn" (ConPos (TyCon "NamePlace") (TyApp (TyCon "Option") (TyCon "String")))) (variant "Unknown" (ConPos))) ())
(DData Public "CompletionSite" () ((variant "CompletionSite" (ConNamed (field "stPrefix" (TyCon "String")) (field "stAt" (TyTuple (TyCon "Int") (TyCon "Int"))) (field "stText" (TyCon "String")) (field "stWanted" (TyCon "Wanted"))))) ())
(DTypeSig true "completionSiteAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CompletionSite"))))
(DFunDef false "completionSiteAt" ((PVar "src") (PVar "offset")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "src"))) (DoLet false false (PVar "start") (EApp (EApp (EVar "nameStart") (EVar "chars")) (EVar "offset"))) (DoLet false false (PVar "prefix") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "start")) (EVar "offset")) (EVar "chars")))) (DoLet false false (PVar "text") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "offset")) (EVar "src")) (EIf (EApp (EApp (EVar "qualifies") (EVar "chars")) (EVar "start")) (ELit (LString "X")) (ELit (LString "x"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "offset")) (EApp (EVar "stringLength") (EVar "src"))) (EVar "src")))) (EVar "src"))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text"))) (DoExpr (ERecordCreate "CompletionSite" ((fa "stPrefix" (EVar "prefix")) (fa "stAt" (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "text"))) (EVar "start")))) (fa "stText" (EVar "text")) (fa "stWanted" (EApp (EApp (EApp (EApp (EVar "wantedAt") (EVar "text")) (EVar "start")) (EVar "tokens")) (EVar "offsets"))))))))
(DTypeSig false "nameStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "nameStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")))) (EApp (EApp (EVar "nameStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "qualifies" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "qualifies" ((PVar "chars") (PVar "start")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "start") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "start") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar ".")))) (EApp (EVar "isUpperName") (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceClamped") (EApp (EApp (EVar "nameStart") (EVar "chars")) (EBinOp "-" (EVar "start") (ELit (LInt 1))))) (EBinOp "-" (EVar "start") (ELit (LInt 1)))) (EVar "chars"))))))
(DTypeSig false "wantedAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Wanted"))))))
(DFunDef false "wantedAt" ((PVar "text") (PVar "start") (PVar "tokens") (PVar "offsets")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "placeAt") (EVar "start")) (EVar "tokens")) (EVar "offsets"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "text")) (EVar "tokens")) (EVar "offsets"))) (DoLet false false (PVar "position") (EApp (EApp (EVar "offsetToSourcePosition") (EApp (EVar "indexSource") (EVar "text"))) (EVar "start"))) (DoLet false false (PVar "before") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PTuple PWild (PVar "end")))) (EBinOp "<=" (EVar "end") (EVar "start"))))) (EVar "reverse"))) (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "option") (EVar "Unknown")) (EVar "FieldOf")) (EApp (EVar "receiverOf") (EVar "before")))) (DoLet false true (PVar "isHere") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (EBinOp "==" (EVar "position") (EApp (EVar "Some") (ETuple (EVar "line") (EVar "col")))))))) (DoExpr (EMatch (ETuple (EApp (EVar "reverse") (EApp (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EVar "isHere"))) (EVar "names"))) (EApp (EApp (EDictApp "find") (EVar "isHere")) (EVar "names"))) (arm (PTuple PWild (PCon "None")) () (EVar "Unknown")) (arm (PTuple (PVar "earlier") (PCon "Some" (PVar "here"))) () (EBlock (DoLet false false (PVar "owner") (EBinOp "|>" (EVar "earlier") (EApp (EVar "take") (ELit (LInt 1))))) (DoExpr (EIf (EFieldAccess (EVar "here") "tkPath") (EVar "Unknown") (EIf (EBinOp "==" (EVar "place") (EVar "PlaceImport")) (EIf (EFieldAccess (EVar "here") "tkBraced") (EApp (EVar "MemberOf") (EApp (EApp (EVar "openImport") (EVar "text")) (EVar "before"))) (EVar "Unknown")) (EIf (EFieldAccess (EVar "here") "tkAfterDot") (EMatch (EVar "owner") (arm (PList (PVar "t")) ((GBool (EApp (EApp (EVar "touches") (EVar "t")) (EVar "here")))) (EIf (EFieldAccess (EVar "t") "tkQualifier") (EApp (EApp (EVar "NameIn") (EVar "place")) (EApp (EVar "Some") (EFieldAccess (EVar "t") "tkText"))) (EVar "receiver"))) (arm PWild () (EVar "receiver"))) (EMatch (EApp (EApp (EVar "headAt") (EVar "text")) (EVar "here")) (arm (PCon "Some" (PVar "head")) () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkLoc") (EVar "head")))) (EVar "names")) (arm (PCon "Some" (PVar "t")) ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "t") "tkText")))) (EApp (EVar "LabelOf") (EApp (EApp (EVar "qualified") (EVar "names")) (EVar "t")))) (arm PWild () (EVar "receiver")))) (arm (PCon "None") ((GBool (EApp (EVar "startsLabel") (EVar "before")))) (EVar "receiver")) (arm (PCon "None") () (EApp (EApp (EVar "NameIn") (EVar "place")) (EVar "None"))))))))))))))
(DTypeSig false "startsLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyCon "Bool")))
(DFunDef false "startsLabel" ((PAs "before" (PCons (PTuple (POr (PCon "TComma") (PCon "TPipe")) PWild) PWild))) (EApp (EVar "isSome") (EApp (EVar "receiverOf") (EVar "before"))))
(DFunDef false "startsLabel" (PWild) (EVar "False"))
(DTypeSig false "openImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyCon "String"))))
(DFunDef false "openImport" ((PVar "text") (PVar "before")) (EBlock (DoLet false false (PVar "path") (EBinOp "|>" (EApp (EApp (EVar "findMap") (EVar "importEnd")) (EVar "before")) (EApp (EVar "optionOr") (ELit (LInt 0))))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EVar "path")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EApp (EVar "option") (EVar "rest")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString ".{"))) (EVar "rest")))))))
(DTypeSig false "importEnd" (TyFun (TyTuple (TyCon "Token") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "importEnd" ((PTuple (PCon "TImport") (PTuple PWild (PVar "end")))) (EApp (EVar "Some") (EVar "end")))
(DFunDef false "importEnd" (PWild) (EVar "None"))
(DTypeSig false "touches" (TyFun (TyCon "Tok") (TyFun (TyCon "Tok") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "t") (PVar "next")) (EMatch (ETuple (EFieldAccess (EVar "t") "tkLoc") (EFieldAccess (EVar "next") "tkLoc")) (arm (PTuple (PCon "Loc" PWild PWild PWild (PVar "line") (PVar "end")) (PCon "Loc" PWild (PVar "line2") (PVar "col") PWild PWild)) () (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "line2")) (EBinOp "==" (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EVar "col"))))))
(DTypeSig false "qualified" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Tok") (TyCon "String"))))
(DFunDef false "qualified" ((PVar "names") (PVar "head")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkQualifier") (EApp (EApp (EVar "touches") (EVar "t")) (EVar "head"))))) (EVar "names")) (arm (PCon "Some" (PVar "t")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "t") "tkText"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "head") "tkText"))) (ELit (LString "")))) (arm (PCon "None") () (EFieldAccess (EVar "head") "tkText"))))
(DTypeSig false "headAt" (TyFun (TyCon "String") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "headAt" ((PVar "text") (PVar "here")) (EBinOp "|>" (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "label") PWild)) (EBinOp "==" (EVar "label") (EFieldAccess (EVar "here") "tkLoc")))) (EApp (EVar "recordHeads") (EVar "text"))) (EApp (EMethodRef "map") (EVar "snd"))))
(DTypeSig true "localsInScope" (TyFun (TyCon "CompletionSite") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "localsInScope" ((PVar "site")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EFieldAccess (EVar "site") "stAt")) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "site") "stText"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "from")) (EApp (EApp (EVar "findMap") (EVar "localsAt")) (EApp (EApp (EVar "writings") (EVar "site")) (ETuple (EVar "from") (EBinOp "+" (EVar "from") (EApp (EVar "stringLength") (EFieldAccess (EVar "site") "stPrefix"))))))))))))
(DTypeSig true "receiverText" (TyFun (TyCon "CompletionSite") (TyFun (TyCon "Receiver") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "receiverText" ((PVar "site") (PVar "receiver")) (ELet false (PTuple (PVar "line") (PVar "col")) (EFieldAccess (EVar "site") "stAt") (ELet false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "site") "stText")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "start")) (ELet false (PRec "Receiver" ((rf "reWhole" None) (rf "reFrom" None) (rf "reTo" None)) false) (EVar "receiver") (ELet false (PVar "bound") (EApp (EApp (EVar "boundReceiver") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "reFrom")) (EVar "reTo")) (EFieldAccess (EVar "site") "stText"))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "writings") (EVar "site")) (ETuple (EVar "reWhole") (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EFieldAccess (EVar "site") "stPrefix"))))) (EApp (EMethodRef "map") (ELam ((PVar "writing")) (EApp (EFieldAccess (EVar "writing") "wrWith") (EVar "bound"))))) (EApp (EDictApp "find") (ELam ((PVar "text")) (EApp (EVar "isSome") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EVar "text")))))))))))))
(DData Private "Writing" () ((variant "Writing" (ConNamed (field "wrLine" (TyCon "Int")) (field "wrFrom" (TyCon "Int")) (field "wrWith" (TyFun (TyCon "String") (TyCon "String")))))) ())
(DTypeSig false "writings" (TyFun (TyCon "CompletionSite") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Writing")))))
(DFunDef false "writings" ((PVar "site") (PTuple (PVar "from") (PVar "to"))) (EBlock (DoLet false false (PVar "text") (EFieldAccess (EVar "site") "stText")) (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoLet false false (PTuple (PVar "line") PWild) (EFieldAccess (EVar "site") "stAt")) (DoLet false false (PVar "first") (EApp (EApp (EVar "lineStart") (EVar "chars")) (EVar "from"))) (DoLet false false (PVar "last") (EApp (EApp (EVar "lineEnd") (EVar "chars")) (EVar "to"))) (DoLet false false (PVar "before") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EVar "last")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "first")) (EVar "from")) (EVar "text"))) (DoLet false false (PVar "indent") (EBinOp "-" (EApp (EVar "stringLength") (EVar "written")) (EApp (EVar "stringLength") (EApp (EVar "trimLeft") (EVar "written"))))) (DoLet false false (PVar "closers") (EApp (EVar "openClosers") (EVar "written"))) (DoExpr (EListLit (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EVar "from")) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EVar "before") (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EVar "to")) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text")))))))) (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EVar "from")) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EVar "before") (EVar "new") (EVar "closers") (EVar "after"))))))) (ERecordCreate "Writing" ((fa "wrLine" (EVar "line")) (fa "wrFrom" (EBinOp "+" (EVar "first") (EVar "indent"))) (fa "wrWith" (ELam ((PVar "new")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "first") (EVar "indent"))) (EVar "text")) (EVar "new") (EVar "after")))))))))))
(DTypeSig false "lineStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineStart" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "\n")))) (EApp (EApp (EVar "lineStart") (EVar "chars")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "chars") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "not") (EApp (EVar "isLineEnd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars"))))) (EApp (EApp (EVar "lineEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "isLineEnd" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLineEnd" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))))
(DTypeSig false "openClosers" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "openClosers" ((PVar "written")) (ELetGroup ((lgb "step" (clause ((PVar "open") (PVar "token")) (EMatch (EVar "token") (arm (PCon "TLParen") () (EBinOp "::" (ELit (LString ")")) (EVar "open"))) (arm (POr (PCon "TLBracket") (PCon "TLBracketTight")) () (EBinOp "::" (ELit (LString "]")) (EVar "open"))) (arm (POr (PCon "TLBrace") (PCon "TDotLBrace")) () (EBinOp "::" (ELit (LString "}")) (EVar "open"))) (arm (PCon "TLArray") () (EBinOp "::" (ELit (LString "|]")) (EVar "open"))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray")) () (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (arm PWild () (EVar "open")))))) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "written"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (EListLit)) (EVar "tokens")))))))
(DTypeSig false "declarationOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "declarationOf" ((PVar "line") (PVar "text")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EApp (EApp (EVar "declarationAlone") (EVar "line")) (EVar "text")))))
(DTypeSig false "localsAt" (TyFun (TyCon "Writing") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Binder")))))
(DFunDef false "localsAt" ((PVar "writing")) (ELetGroup ((lgb "startsOf" (clause (PWild (PList)) (EListLit)) (clause ((PVar "at") (PCons (PVar "name") (PVar "rest"))) (EBinOp "::" (EVar "at") (EApp (EApp (EVar "startsOf") (EBinOp "+" (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "name"))) (ELit (LInt 2)))) (EVar "rest")))))) (ELet false (PRec "Writing" ((rf "wrLine" (PVar "line")) (rf "wrFrom" (PVar "from")) (rf "wrWith" (PVar "with'"))) false) (EVar "writing") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EApp (EVar "with'") (ELit (LString "x"))))) (ELam ((PVar "plain")) (ELet false (PVar "candidates") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "buildScopes") (EVar "plain")) (EVar "localBinders")) (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "binderName")))) (EVar "unique")) (ELet false (PVar "asked") (EApp (EVar "with'") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "candidates")))) (ELit (LString ", ())")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "declarationOf") (EVar "line")) (EVar "asked"))) (ELam ((PVar "decls")) (ELet false (PVar "scopes") (EApp (EVar "buildScopes") (EVar "decls")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "asked")) (ELet false (PVar "boundAt") (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l") (PVar "c")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "l")) (EVar "c")) (EVar "l")) (EVar "c")))) (ELam ((PVar "binder")) (ELet false (PCon "Loc" PWild (PVar "bl") (PVar "bc") PWild PWild) (EFieldAccess (EVar "binder") "binderSpan") (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "/=" (ETuple (EVar "bl") (EVar "bc")) (ETuple (EVar "l") (EVar "c")))) (EApp (EVar "Some") (EVar "binder")) (EVar "None")))))))))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "filterMap") (EVar "boundAt")) (EApp (EApp (EVar "startsOf") (EBinOp "+" (EVar "from") (ELit (LInt 1)))) (EVar "candidates"))))))))))))))))
