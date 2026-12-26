# META
source_lines=263
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/source_tokens.mdk — the names and operators a source writes, by the
-- lexer, with what stands beside each.

import array.{partitionPoint}
import frontend.ast.{Loc(..)}
import frontend.lexer.{
  Token(..), collectComments, commentLine, commentText, tokenizeWithOffsetPairs
}
import hash_map.{
  HashMap, entries as hmEntries, get as hmGet, insertInPlace as hmSet,
  new as hmNew
}
import list.{drop, reverse, unique, zip}
import string.{contains, lines as textLines}

-- An identifier token.  [tkQualifier] marks an upper-case one a `.` follows and
-- [tkAfterDot] one a `.` is before, and [tkLabel] one a `:` follows; [tkAfterEqual] and [tkBeforeEqual] one beside an `=`.
-- [tkBraced] says the innermost open bracket is a `{`, and [tkInBrace] that some one is.
-- [tkPath] marks a segment of an import's path; the last of `a.b` may be a module or a
-- name of module `a`.
public export data Tok = Tok {
  tkText : String,
  tkLoc : Loc,
  tkQualifier : Bool,
  tkAfterDot : Bool,
  tkLabel : Bool,
  tkAfterEqual : Bool,
  tkBeforeEqual : Bool,
  tkBraced : Bool,
  tkInBrace : Bool,
  tkPath : Bool,
}

-- The identifiers of a source, in order.  A comment or a string holds none; the
-- expression in a `\{…}` hole does.
export
identifierTokens : String -> List Tok
identifierTokens src =
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  identifiersAmong src tokens offsets

-- `identifierTokens` of a source already read: [tokens] and [offsets] are
-- `tokenizeWithOffsetPairs src`.
export
identifiersAmong : String -> List Token -> List (Int, Int) -> List Tok
identifiersAmong src tokens offsets =
  let starts = lineStarts (stringToChars src)
  go starts [] TEof False [] tokens offsets
  where
    -- [open] holds the brackets still open, innermost first, True for a brace.
    -- [path] says the last token was in an import's path, or the `import`.  Each step
    -- is a full call, so the loop runs in place over a file of any length.
    go starts open before path names (t :: ts) ((start, end) :: os) =
      let inPath = isImport t || path && isPathToken before t
      let tok =
        text upper => Tok {
          tkText = text,
          tkLoc = nameLoc starts start end,
          tkQualifier = upper && nextIs isDot ts,
          tkAfterDot = isDot before,
          tkLabel = nextIs isColon ts,
          tkAfterEqual = isEqual before,
          tkBeforeEqual = nextIs isEqual ts,
          tkBraced = innermost open,
          tkInBrace = any identity open,
          tkPath = inPath,
        }
      match t
        TIdent x => go starts open t inPath (tok x False :: names) ts os
        TUpper x => go starts open t inPath (tok x True :: names) ts os
        _ => go starts (bracketed open t) t inPath names ts os
    go _ _ _ _ names _ _ = reverse names
    nextIs p (t :: _) = p t
    nextIs _ [] = False
    innermost (b :: _) = b
    innermost [] = False

{- | The labels directly inside the braces of a record, puns among them, each with the
   name that says which record: the constructor before the brace, the last segment of a qualified one, or
   the value that `{ value | ... }` updates.  A label in any other brace is not there. -}
export
recordHeads : String -> List (Loc, Loc)
recordHeads src =
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  go [] None TEof [] tokens offsets
  where
    starts = lineStarts (stringToChars src)
    -- [open] holds the brackets still open, innermost first, a brace with its head;
    -- [before] is the place of a constructor just before, and [last] the token before.
    go open before last found (t :: ts) ((start, end) :: os) =
      let loc = nameLoc starts start end
      match t
        TLBrace => go (braceHead before ts os :: open) None t found ts os
        TDotLBrace | TLParen | TLBracket | TLBracketTight | TLArray | TInterpOpen _ =>
          go (None :: open) None t found ts os
        TRBrace | TRParen | TRBracket | TRArray | TInterpEnd _ =>
          go (drop 1 open) None t found ts os
        TUpper _ => go open (Some loc) t found ts os
        TIdent _ => match open
          (Some head) :: _ if startsLabel last =>
            go open None t ((loc, head) :: found) ts os
          _ => go open None t found ts os
        _ => go open None t found ts os
    go _ _ _ found _ _ = reverse found
    braceHead _ ((TIdent _) :: TPipe :: _) ((start, end) :: _) =
      Some (nameLoc starts start end)
    braceHead before _ _ = before

startsLabel : Token -> Bool
startsLabel (TLBrace | TComma | TPipe) = True
startsLabel _ = False

isImport : Token -> Bool
isImport TImport = True
isImport _ = False

-- Whether [t] goes on with a path that [before] is the last token of.  A segment may
-- be spelled as a keyword (`import test.support`).
isPathToken : Token -> Token -> Bool
isPathToken before t = isImport before || isDot before || isDot t

isDot : Token -> Bool
isDot TDot = True
isDot _ = False

isColon : Token -> Bool
isColon TColon = True
isColon _ = False

isEqual : Token -> Bool
isEqual TEqual = True
isEqual _ = False

bracketed : List Bool -> Token -> List Bool
bracketed open (TLBrace | TDotLBrace) = True :: open
bracketed open (TLParen | TLBracket | TLBracketTight | TLArray | TInterpOpen _) =
  False :: open
bracketed (_ :: open) (TRBrace | TRParen | TRBracket | TRArray | TInterpEnd _) =
  open
bracketed open _ = open

-- The operators of a source, as they are written, and their places in order.  Some are
-- no application: the `*` of an import, the `<` of an effect row.
export
operatorTokens : String -> List (String, Loc)
operatorTokens src =
  let starts = lineStarts (stringToChars src)
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  filterMap
    ((t, (start, end)) =>
      map (op => (op, nameLoc starts start end)) (operatorText t))
    (zip tokens offsets)

operatorText : Token -> Option String
operatorText TPipeRight = Some "|>"
operatorText TRCompose = Some ">>"
operatorText TLCompose = Some "<<"
operatorText TOr = Some "||"
operatorText TAnd = Some "&&"
operatorText TEqEq = Some "=="
operatorText TNeq = Some "/="
operatorText TLt = Some "<"
operatorText TGt = Some ">"
operatorText TLeq = Some "<="
operatorText TGeq = Some ">="
operatorText TCons = Some "::"
operatorText TPlusPlus = Some "++"
operatorText TStar = Some "*"
operatorText TSlash = Some "/"
operatorText TMod = Some "%"
operatorText TPlus = Some "+"
operatorText (TMinus | TMinusTight) = Some "-"
operatorText _ = None

-- The last line of what starts on a line and goes on below it: a string, or a comment
-- beside the code.  A declaration's own end is the line its last token starts on.
-- [tokens] and [offsets] are `tokenizeWithOffsetPairs src`.
export
lastLineOf : String -> List Token -> List (Int, Int) -> Int -> Int
lastLineOf src tokens offsets = lastLineFrom (linesBelow src tokens offsets)

-- `lastLineOf` in two steps, so that the first can be kept: each line something
-- starts on and goes on below, with the line it ends on.
export
linesBelow : String -> List Token -> List (Int, Int) -> List (Int, Int)
linesBelow src tokens offsets =
  if not (contains "\"\"\"" src || contains "{-" src) then
    []
  else
    let below = hmNew ()
    let starts = lineStarts (stringToChars src)
    let lineAt offset = partitionPoint (<= offset) starts
    each
      ((t, (start, end)) =>
        if not (isLayout t) then
          noteBelow below (lineAt start) (lineAt (max start (end - 1))))
      (zip tokens offsets)
    each
      (c =>
        let first = commentLine c
        noteBelow below first (first + length (textLines (commentText c)) - 1))
      (collectComments src)
    hmEntries below

export
lastLineFrom : List (Int, Int) -> Int -> Int
lastLineFrom [] = identity
lastLineFrom pairs =
  let below = hmNew ()
  each ((first, last) => hmSet first last below) pairs
  followed below

noteBelow : HashMap Int Int -> Int -> Int -> Unit
noteBelow below first last =
  if last > max first (optionOr 0 (hmGet first below)) then
    hmSet first last below

followed : HashMap Int Int -> Int -> Int
followed below line = match hmGet line below
  Some last => followed below last
  None => line

-- The lines a token starts on.  A comment is no token.
export
tokenLines : String -> List Int
tokenLines src =
  let starts = lineStarts (stringToChars src)
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  zip tokens offsets
    |> filter (not << isLayout << fst)
    |> map ((_, (start, _)) => partitionPoint (<= start) starts)
    |> unique

isLayout : Token -> Bool
isLayout (TNewline | TIndent | TDedent | TEof) = True
isLayout _ = False

-- The offset each line starts at.
lineStarts : Array Char -> Array Int
lineStarts chars = arrayFromList (reverse (startsFrom chars 0 [0]))

startsFrom : Array Char -> Int -> List Int -> List Int
startsFrom chars i starts =
  if i >= arrayLength chars then
    starts
  else if endsLine chars i then
    startsFrom chars (i + 1) (i + 1 :: starts)
  else
    startsFrom chars (i + 1) starts

-- A carriage return before a line feed ends nothing by itself.
endsLine : Array Char -> Int -> Bool
endsLine chars i = match arrayGetUnsafe i chars
  '\n' => True
  '\r' => i + 1 >= arrayLength chars || arrayGetUnsafe (i + 1) chars /= '\n'
  _ => False

-- The place of a name between two offsets, which is on one line.
nameLoc : Array Int -> Int -> Int -> Loc
nameLoc starts start end =
  let line = partitionPoint (<= start) starts
  let col = start - arrayGetUnsafe (line - 1) starts
  Loc "" line col line (col + end - start)
# DESUGAR
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false "textLines"))))
(DData Public "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkLoc" (TyCon "Loc")) (field "tkQualifier" (TyCon "Bool")) (field "tkAfterDot" (TyCon "Bool")) (field "tkLabel" (TyCon "Bool")) (field "tkAfterEqual" (TyCon "Bool")) (field "tkBeforeEqual" (TyCon "Bool")) (field "tkBraced" (TyCon "Bool")) (field "tkInBrace" (TyCon "Bool")) (field "tkPath" (TyCon "Bool"))))) ())
(DTypeSig true "identifierTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "identifierTokens" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets")))))
(DTypeSig true "identifiersAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Tok"))))))
(DFunDef false "identifiersAmong" ((PVar "src") (PVar "tokens") (PVar "offsets")) (ELetGroup ((lgb "go" (clause ((PVar "starts") (PVar "open") (PVar "before") (PVar "path") (PVar "names") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EBlock (DoLet false false (PVar "inPath") (EBinOp "||" (EApp (EVar "isImport") (EVar "t")) (EBinOp "&&" (EVar "path") (EApp (EApp (EVar "isPathToken") (EVar "before")) (EVar "t"))))) (DoLet false false (PVar "tok") (ELam ((PVar "text") (PVar "upper")) (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))) (fa "tkQualifier" (EBinOp "&&" (EVar "upper") (EApp (EApp (EVar "nextIs") (EVar "isDot")) (EVar "ts")))) (fa "tkAfterDot" (EApp (EVar "isDot") (EVar "before"))) (fa "tkLabel" (EApp (EApp (EVar "nextIs") (EVar "isColon")) (EVar "ts"))) (fa "tkAfterEqual" (EApp (EVar "isEqual") (EVar "before"))) (fa "tkBeforeEqual" (EApp (EApp (EVar "nextIs") (EVar "isEqual")) (EVar "ts"))) (fa "tkBraced" (EApp (EVar "innermost") (EVar "open"))) (fa "tkInBrace" (EApp (EApp (EVar "any") (EVar "identity")) (EVar "open"))) (fa "tkPath" (EVar "inPath")))))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIdent" (PVar "x")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EVar "open")) (EVar "t")) (EVar "inPath")) (EBinOp "::" (EApp (EApp (EVar "tok") (EVar "x")) (EVar "False")) (EVar "names"))) (EVar "ts")) (EVar "os"))) (arm (PCon "TUpper" (PVar "x")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EVar "open")) (EVar "t")) (EVar "inPath")) (EBinOp "::" (EApp (EApp (EVar "tok") (EVar "x")) (EVar "True")) (EVar "names"))) (EVar "ts")) (EVar "os"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EApp (EApp (EVar "bracketed") (EVar "open")) (EVar "t"))) (EVar "t")) (EVar "inPath")) (EVar "names")) (EVar "ts")) (EVar "os"))))))) (clause (PWild PWild PWild PWild (PVar "names") PWild PWild) (EApp (EVar "reverse") (EVar "names")))) (lgb "nextIs" (clause ((PVar "p") (PCons (PVar "t") PWild)) (EApp (EVar "p") (EVar "t"))) (clause (PWild (PList)) (EVar "False"))) (lgb "innermost" (clause ((PCons (PVar "b") PWild)) (EVar "b")) (clause ((PList)) (EVar "False")))) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EListLit)) (EVar "TEof")) (EVar "False")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig true "recordHeads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "recordHeads" ((PVar "src")) (ELetGroup ((lgb "starts" (clause () (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src"))))) (lgb "go" (clause ((PVar "open") (PVar "before") (PVar "last") (PVar "found") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))) (DoExpr (EMatch (EVar "t") (arm (PCon "TLBrace") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EApp (EVar "braceHead") (EVar "before")) (EVar "ts")) (EVar "os")) (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (POr (PCon "TDotLBrace") (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray") (PCon "TInterpOpen" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "None") (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (POr (PCon "TRBrace") (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (PCon "TUpper" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EApp (EVar "Some") (EVar "loc"))) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (PCon "TIdent" PWild) () (EMatch (EVar "open") (arm (PCons (PCon "Some" (PVar "head")) PWild) ((GBool (EApp (EVar "startsLabel") (EVar "last")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EBinOp "::" (ETuple (EVar "loc") (EVar "head")) (EVar "found"))) (EVar "ts")) (EVar "os"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))))))) (clause (PWild PWild PWild (PVar "found") PWild PWild) (EApp (EVar "reverse") (EVar "found")))) (lgb "braceHead" (clause (PWild (PCons (PCon "TIdent" PWild) (PCons (PCon "TPipe") PWild)) (PCons (PTuple (PVar "start") (PVar "end")) PWild)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end")))) (clause ((PVar "before") PWild PWild) (EVar "before")))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "None")) (EVar "TEof")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "startsLabel" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsLabel" ((POr (PCon "TLBrace") (PCon "TComma") (PCon "TPipe"))) (EVar "True"))
(DFunDef false "startsLabel" (PWild) (EVar "False"))
(DTypeSig false "isImport" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isImport" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isImport" (PWild) (EVar "False"))
(DTypeSig false "isPathToken" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "Bool"))))
(DFunDef false "isPathToken" ((PVar "before") (PVar "t")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isImport") (EVar "before")) (EApp (EVar "isDot") (EVar "before"))) (EApp (EVar "isDot") (EVar "t"))))
(DTypeSig false "isDot" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isDot" ((PCon "TDot")) (EVar "True"))
(DFunDef false "isDot" (PWild) (EVar "False"))
(DTypeSig false "isColon" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isColon" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isColon" (PWild) (EVar "False"))
(DTypeSig false "isEqual" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isEqual" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isEqual" (PWild) (EVar "False"))
(DTypeSig false "bracketed" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyCon "Token") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "bracketed" ((PVar "open") (POr (PCon "TLBrace") (PCon "TDotLBrace"))) (EBinOp "::" (EVar "True") (EVar "open")))
(DFunDef false "bracketed" ((PVar "open") (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray") (PCon "TInterpOpen" PWild))) (EBinOp "::" (EVar "False") (EVar "open")))
(DFunDef false "bracketed" ((PCons PWild (PVar "open")) (POr (PCon "TRBrace") (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TInterpEnd" PWild))) (EVar "open"))
(DFunDef false "bracketed" ((PVar "open") PWild) (EVar "open"))
(DTypeSig true "operatorTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "operatorTokens" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "t") (PTuple (PVar "start") (PVar "end")))) (EApp (EApp (EVar "map") (ELam ((PVar "op")) (ETuple (EVar "op") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))))) (EApp (EVar "operatorText") (EVar "t"))))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "operatorText" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorText" ((PCon "TPipeRight")) (EApp (EVar "Some") (ELit (LString "|>"))))
(DFunDef false "operatorText" ((PCon "TRCompose")) (EApp (EVar "Some") (ELit (LString ">>"))))
(DFunDef false "operatorText" ((PCon "TLCompose")) (EApp (EVar "Some") (ELit (LString "<<"))))
(DFunDef false "operatorText" ((PCon "TOr")) (EApp (EVar "Some") (ELit (LString "||"))))
(DFunDef false "operatorText" ((PCon "TAnd")) (EApp (EVar "Some") (ELit (LString "&&"))))
(DFunDef false "operatorText" ((PCon "TEqEq")) (EApp (EVar "Some") (ELit (LString "=="))))
(DFunDef false "operatorText" ((PCon "TNeq")) (EApp (EVar "Some") (ELit (LString "/="))))
(DFunDef false "operatorText" ((PCon "TLt")) (EApp (EVar "Some") (ELit (LString "<"))))
(DFunDef false "operatorText" ((PCon "TGt")) (EApp (EVar "Some") (ELit (LString ">"))))
(DFunDef false "operatorText" ((PCon "TLeq")) (EApp (EVar "Some") (ELit (LString "<="))))
(DFunDef false "operatorText" ((PCon "TGeq")) (EApp (EVar "Some") (ELit (LString ">="))))
(DFunDef false "operatorText" ((PCon "TCons")) (EApp (EVar "Some") (ELit (LString "::"))))
(DFunDef false "operatorText" ((PCon "TPlusPlus")) (EApp (EVar "Some") (ELit (LString "++"))))
(DFunDef false "operatorText" ((PCon "TStar")) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorText" ((PCon "TSlash")) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorText" ((PCon "TMod")) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorText" ((PCon "TPlus")) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorText" ((POr (PCon "TMinus") (PCon "TMinusTight"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorText" (PWild) (EVar "None"))
(DTypeSig true "lastLineOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lastLineOf" ((PVar "src") (PVar "tokens") (PVar "offsets")) (EApp (EVar "lastLineFrom") (EApp (EApp (EApp (EVar "linesBelow") (EVar "src")) (EVar "tokens")) (EVar "offsets"))))
(DTypeSig true "linesBelow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "linesBelow" ((PVar "src") (PVar "tokens") (PVar "offsets")) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\"\"\""))) (EVar "src")) (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "src")))) (EListLit) (EBlock (DoLet false false (PVar "below") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false true (PVar "lineAt") (ELam ((PVar "offset")) (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "offset")))) (EVar "starts")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "t") (PTuple (PVar "start") (PVar "end")))) (EIf (EApp (EVar "not") (EApp (EVar "isLayout") (EVar "t"))) (EApp (EApp (EApp (EVar "noteBelow") (EVar "below")) (EApp (EVar "lineAt") (EVar "start"))) (EApp (EVar "lineAt") (EApp (EApp (EVar "max") (EVar "start")) (EBinOp "-" (EVar "end") (ELit (LInt 1)))))) (ELit LUnit)))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "noteBelow") (EVar "below")) (EVar "first")) (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "length") (EApp (EVar "textLines") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))))))) (EApp (EVar "collectComments") (EVar "src")))) (DoExpr (EApp (EVar "hmEntries") (EVar "below"))))))
(DTypeSig true "lastLineFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lastLineFrom" ((PList)) (EVar "identity"))
(DFunDef false "lastLineFrom" ((PVar "pairs")) (EBlock (DoLet false false (PVar "below") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "first") (PVar "last"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "first")) (EVar "last")) (EVar "below")))) (EVar "pairs"))) (DoExpr (EApp (EVar "followed") (EVar "below")))))
(DTypeSig false "noteBelow" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteBelow" ((PVar "below") (PVar "first") (PVar "last")) (EIf (EBinOp ">" (EVar "last") (EApp (EApp (EVar "max") (EVar "first")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EVar "first")) (EVar "below"))))) (EApp (EApp (EApp (EVar "hmSet") (EVar "first")) (EVar "last")) (EVar "below")) (ELit LUnit)))
(DTypeSig false "followed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "followed" ((PVar "below") (PVar "line")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "below")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "followed") (EVar "below")) (EVar "last"))) (arm (PCon "None") () (EVar "line"))))
(DTypeSig true "tokenLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "tokenLines" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")) (EApp (EVar "filter") (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "isLayout")) (EVar "fst")))) (EApp (EVar "map") (ELam ((PTuple PWild (PTuple (PVar "start") PWild))) (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "start")))) (EVar "starts"))))) (EVar "unique")))))
(DTypeSig false "isLayout" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLayout" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TEof"))) (EVar "True"))
(DFunDef false "isLayout" (PWild) (EVar "False"))
(DTypeSig false "lineStarts" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "lineStarts" ((PVar "chars")) (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (ELit (LInt 0))) (EListLit (ELit (LInt 0)))))))
(DTypeSig false "startsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "startsFrom" ((PVar "chars") (PVar "i") (PVar "starts")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "starts") (EIf (EApp (EApp (EVar "endsLine") (EVar "chars")) (EVar "i")) (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "starts"))) (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "starts")))))
(DTypeSig false "endsLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "endsLine" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar "\n")) () (EVar "True")) (arm (PLit (LChar "\r")) () (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "\n"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "nameLoc" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc")))))
(DFunDef false "nameLoc" ((PVar "starts") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "start")))) (EVar "starts"))) (DoLet false false (PVar "col") (EBinOp "-" (EVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "starts")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "-" (EBinOp "+" (EVar "col") (EVar "end")) (EVar "start"))))))
# MARK
(DUse false (UseGroup ("array") ((mem "partitionPoint" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "entries" false "hmEntries") (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "reverse" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false "textLines"))))
(DData Public "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkLoc" (TyCon "Loc")) (field "tkQualifier" (TyCon "Bool")) (field "tkAfterDot" (TyCon "Bool")) (field "tkLabel" (TyCon "Bool")) (field "tkAfterEqual" (TyCon "Bool")) (field "tkBeforeEqual" (TyCon "Bool")) (field "tkBraced" (TyCon "Bool")) (field "tkInBrace" (TyCon "Bool")) (field "tkPath" (TyCon "Bool"))))) ())
(DTypeSig true "identifierTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "identifierTokens" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "identifiersAmong") (EVar "src")) (EVar "tokens")) (EVar "offsets")))))
(DTypeSig true "identifiersAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Tok"))))))
(DFunDef false "identifiersAmong" ((PVar "src") (PVar "tokens") (PVar "offsets")) (ELetGroup ((lgb "go" (clause ((PVar "starts") (PVar "open") (PVar "before") (PVar "path") (PVar "names") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EBlock (DoLet false false (PVar "inPath") (EBinOp "||" (EApp (EVar "isImport") (EVar "t")) (EBinOp "&&" (EVar "path") (EApp (EApp (EVar "isPathToken") (EVar "before")) (EVar "t"))))) (DoLet false false (PVar "tok") (ELam ((PVar "text") (PVar "upper")) (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkLoc" (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))) (fa "tkQualifier" (EBinOp "&&" (EVar "upper") (EApp (EApp (EVar "nextIs") (EVar "isDot")) (EVar "ts")))) (fa "tkAfterDot" (EApp (EVar "isDot") (EVar "before"))) (fa "tkLabel" (EApp (EApp (EVar "nextIs") (EVar "isColon")) (EVar "ts"))) (fa "tkAfterEqual" (EApp (EVar "isEqual") (EVar "before"))) (fa "tkBeforeEqual" (EApp (EApp (EVar "nextIs") (EVar "isEqual")) (EVar "ts"))) (fa "tkBraced" (EApp (EVar "innermost") (EVar "open"))) (fa "tkInBrace" (EApp (EApp (EDictApp "any") (EVar "identity")) (EVar "open"))) (fa "tkPath" (EVar "inPath")))))) (DoExpr (EMatch (EVar "t") (arm (PCon "TIdent" (PVar "x")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EVar "open")) (EVar "t")) (EVar "inPath")) (EBinOp "::" (EApp (EApp (EVar "tok") (EVar "x")) (EVar "False")) (EVar "names"))) (EVar "ts")) (EVar "os"))) (arm (PCon "TUpper" (PVar "x")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EVar "open")) (EVar "t")) (EVar "inPath")) (EBinOp "::" (EApp (EApp (EVar "tok") (EVar "x")) (EVar "True")) (EVar "names"))) (EVar "ts")) (EVar "os"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EApp (EApp (EVar "bracketed") (EVar "open")) (EVar "t"))) (EVar "t")) (EVar "inPath")) (EVar "names")) (EVar "ts")) (EVar "os"))))))) (clause (PWild PWild PWild PWild (PVar "names") PWild PWild) (EApp (EVar "reverse") (EVar "names")))) (lgb "nextIs" (clause ((PVar "p") (PCons (PVar "t") PWild)) (EApp (EVar "p") (EVar "t"))) (clause (PWild (PList)) (EVar "False"))) (lgb "innermost" (clause ((PCons (PVar "b") PWild)) (EVar "b")) (clause ((PList)) (EVar "False")))) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "starts")) (EListLit)) (EVar "TEof")) (EVar "False")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig true "recordHeads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "recordHeads" ((PVar "src")) (ELetGroup ((lgb "starts" (clause () (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src"))))) (lgb "go" (clause ((PVar "open") (PVar "before") (PVar "last") (PVar "found") (PCons (PVar "t") (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EBlock (DoLet false false (PVar "loc") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))) (DoExpr (EMatch (EVar "t") (arm (PCon "TLBrace") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EApp (EApp (EVar "braceHead") (EVar "before")) (EVar "ts")) (EVar "os")) (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (POr (PCon "TDotLBrace") (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray") (PCon "TInterpOpen" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EVar "None") (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (POr (PCon "TRBrace") (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "open"))) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (PCon "TUpper" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EApp (EVar "Some") (EVar "loc"))) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))) (arm (PCon "TIdent" PWild) () (EMatch (EVar "open") (arm (PCons (PCon "Some" (PVar "head")) PWild) ((GBool (EApp (EVar "startsLabel") (EVar "last")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EBinOp "::" (ETuple (EVar "loc") (EVar "head")) (EVar "found"))) (EVar "ts")) (EVar "os"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "open")) (EVar "None")) (EVar "t")) (EVar "found")) (EVar "ts")) (EVar "os"))))))) (clause (PWild PWild PWild (PVar "found") PWild PWild) (EApp (EVar "reverse") (EVar "found")))) (lgb "braceHead" (clause (PWild (PCons (PCon "TIdent" PWild) (PCons (PCon "TPipe") PWild)) (PCons (PTuple (PVar "start") (PVar "end")) PWild)) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end")))) (clause ((PVar "before") PWild PWild) (EVar "before")))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "None")) (EVar "TEof")) (EListLit)) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "startsLabel" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "startsLabel" ((POr (PCon "TLBrace") (PCon "TComma") (PCon "TPipe"))) (EVar "True"))
(DFunDef false "startsLabel" (PWild) (EVar "False"))
(DTypeSig false "isImport" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isImport" ((PCon "TImport")) (EVar "True"))
(DFunDef false "isImport" (PWild) (EVar "False"))
(DTypeSig false "isPathToken" (TyFun (TyCon "Token") (TyFun (TyCon "Token") (TyCon "Bool"))))
(DFunDef false "isPathToken" ((PVar "before") (PVar "t")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isImport") (EVar "before")) (EApp (EVar "isDot") (EVar "before"))) (EApp (EVar "isDot") (EVar "t"))))
(DTypeSig false "isDot" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isDot" ((PCon "TDot")) (EVar "True"))
(DFunDef false "isDot" (PWild) (EVar "False"))
(DTypeSig false "isColon" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isColon" ((PCon "TColon")) (EVar "True"))
(DFunDef false "isColon" (PWild) (EVar "False"))
(DTypeSig false "isEqual" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isEqual" ((PCon "TEqual")) (EVar "True"))
(DFunDef false "isEqual" (PWild) (EVar "False"))
(DTypeSig false "bracketed" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyCon "Token") (TyApp (TyCon "List") (TyCon "Bool")))))
(DFunDef false "bracketed" ((PVar "open") (POr (PCon "TLBrace") (PCon "TDotLBrace"))) (EBinOp "::" (EVar "True") (EVar "open")))
(DFunDef false "bracketed" ((PVar "open") (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLArray") (PCon "TInterpOpen" PWild))) (EBinOp "::" (EVar "False") (EVar "open")))
(DFunDef false "bracketed" ((PCons PWild (PVar "open")) (POr (PCon "TRBrace") (PCon "TRParen") (PCon "TRBracket") (PCon "TRArray") (PCon "TInterpEnd" PWild))) (EVar "open"))
(DFunDef false "bracketed" ((PVar "open") PWild) (EVar "open"))
(DTypeSig true "operatorTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc")))))
(DFunDef false "operatorTokens" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "t") (PTuple (PVar "start") (PVar "end")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "op")) (ETuple (EVar "op") (EApp (EApp (EApp (EVar "nameLoc") (EVar "starts")) (EVar "start")) (EVar "end"))))) (EApp (EVar "operatorText") (EVar "t"))))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "operatorText" (TyFun (TyCon "Token") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "operatorText" ((PCon "TPipeRight")) (EApp (EVar "Some") (ELit (LString "|>"))))
(DFunDef false "operatorText" ((PCon "TRCompose")) (EApp (EVar "Some") (ELit (LString ">>"))))
(DFunDef false "operatorText" ((PCon "TLCompose")) (EApp (EVar "Some") (ELit (LString "<<"))))
(DFunDef false "operatorText" ((PCon "TOr")) (EApp (EVar "Some") (ELit (LString "||"))))
(DFunDef false "operatorText" ((PCon "TAnd")) (EApp (EVar "Some") (ELit (LString "&&"))))
(DFunDef false "operatorText" ((PCon "TEqEq")) (EApp (EVar "Some") (ELit (LString "=="))))
(DFunDef false "operatorText" ((PCon "TNeq")) (EApp (EVar "Some") (ELit (LString "/="))))
(DFunDef false "operatorText" ((PCon "TLt")) (EApp (EVar "Some") (ELit (LString "<"))))
(DFunDef false "operatorText" ((PCon "TGt")) (EApp (EVar "Some") (ELit (LString ">"))))
(DFunDef false "operatorText" ((PCon "TLeq")) (EApp (EVar "Some") (ELit (LString "<="))))
(DFunDef false "operatorText" ((PCon "TGeq")) (EApp (EVar "Some") (ELit (LString ">="))))
(DFunDef false "operatorText" ((PCon "TCons")) (EApp (EVar "Some") (ELit (LString "::"))))
(DFunDef false "operatorText" ((PCon "TPlusPlus")) (EApp (EVar "Some") (ELit (LString "++"))))
(DFunDef false "operatorText" ((PCon "TStar")) (EApp (EVar "Some") (ELit (LString "*"))))
(DFunDef false "operatorText" ((PCon "TSlash")) (EApp (EVar "Some") (ELit (LString "/"))))
(DFunDef false "operatorText" ((PCon "TMod")) (EApp (EVar "Some") (ELit (LString "%"))))
(DFunDef false "operatorText" ((PCon "TPlus")) (EApp (EVar "Some") (ELit (LString "+"))))
(DFunDef false "operatorText" ((POr (PCon "TMinus") (PCon "TMinusTight"))) (EApp (EVar "Some") (ELit (LString "-"))))
(DFunDef false "operatorText" (PWild) (EVar "None"))
(DTypeSig true "lastLineOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lastLineOf" ((PVar "src") (PVar "tokens") (PVar "offsets")) (EApp (EVar "lastLineFrom") (EApp (EApp (EApp (EVar "linesBelow") (EVar "src")) (EVar "tokens")) (EVar "offsets"))))
(DTypeSig true "linesBelow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Token")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "linesBelow" ((PVar "src") (PVar "tokens") (PVar "offsets")) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\"\"\""))) (EVar "src")) (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "src")))) (EListLit) (EBlock (DoLet false false (PVar "below") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false true (PVar "lineAt") (ELam ((PVar "offset")) (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "offset")))) (EVar "starts")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "t") (PTuple (PVar "start") (PVar "end")))) (EIf (EApp (EVar "not") (EApp (EVar "isLayout") (EVar "t"))) (EApp (EApp (EApp (EVar "noteBelow") (EVar "below")) (EApp (EVar "lineAt") (EVar "start"))) (EApp (EVar "lineAt") (EApp (EApp (EMethodRef "max") (EVar "start")) (EBinOp "-" (EVar "end") (ELit (LInt 1)))))) (ELit LUnit)))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (EApp (EApp (EApp (EVar "noteBelow") (EVar "below")) (EVar "first")) (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EMethodRef "length") (EApp (EVar "textLines") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))))))) (EApp (EVar "collectComments") (EVar "src")))) (DoExpr (EApp (EVar "hmEntries") (EVar "below"))))))
(DTypeSig true "lastLineFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lastLineFrom" ((PList)) (EVar "identity"))
(DFunDef false "lastLineFrom" ((PVar "pairs")) (EBlock (DoLet false false (PVar "below") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "first") (PVar "last"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "first")) (EVar "last")) (EVar "below")))) (EVar "pairs"))) (DoExpr (EApp (EVar "followed") (EVar "below")))))
(DTypeSig false "noteBelow" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteBelow" ((PVar "below") (PVar "first") (PVar "last")) (EIf (EBinOp ">" (EVar "last") (EApp (EApp (EMethodRef "max") (EVar "first")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "hmGet") (EVar "first")) (EVar "below"))))) (EApp (EApp (EApp (EVar "hmSet") (EVar "first")) (EVar "last")) (EVar "below")) (ELit LUnit)))
(DTypeSig false "followed" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "followed" ((PVar "below") (PVar "line")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "line")) (EVar "below")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "followed") (EVar "below")) (EVar "last"))) (arm (PCon "None") () (EVar "line"))))
(DTypeSig true "tokenLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "tokenLines" ((PVar "src")) (EBlock (DoLet false false (PVar "starts") (EApp (EVar "lineStarts") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")) (EApp (EMethodRef "filter") (EBinOp "<<" (EBinOp "<<" (EVar "not") (EVar "isLayout")) (EVar "fst")))) (EApp (EMethodRef "map") (ELam ((PTuple PWild (PTuple (PVar "start") PWild))) (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "start")))) (EVar "starts"))))) (EVar "unique")))))
(DTypeSig false "isLayout" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isLayout" ((POr (PCon "TNewline") (PCon "TIndent") (PCon "TDedent") (PCon "TEof"))) (EVar "True"))
(DFunDef false "isLayout" (PWild) (EVar "False"))
(DTypeSig false "lineStarts" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "lineStarts" ((PVar "chars")) (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (ELit (LInt 0))) (EListLit (ELit (LInt 0)))))))
(DTypeSig false "startsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "startsFrom" ((PVar "chars") (PVar "i") (PVar "starts")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "starts") (EIf (EApp (EApp (EVar "endsLine") (EVar "chars")) (EVar "i")) (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "starts"))) (EApp (EApp (EApp (EVar "startsFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "starts")))))
(DTypeSig false "endsLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "endsLine" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "chars")) (arm (PLit (LChar "\n")) () (EVar "True")) (arm (PLit (LChar "\r")) () (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EVar "arrayLength") (EVar "chars"))) (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "chars")) (ELit (LChar "\n"))))) (arm PWild () (EVar "False"))))
(DTypeSig false "nameLoc" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Loc")))))
(DFunDef false "nameLoc" ((PVar "starts") (PVar "start") (PVar "end")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "start")))) (EVar "starts"))) (DoLet false false (PVar "col") (EBinOp "-" (EVar "start") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "starts")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "line")) (EBinOp "-" (EBinOp "+" (EVar "col") (EVar "end")) (EVar "start"))))))
