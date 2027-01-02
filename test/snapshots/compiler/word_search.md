# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- A search of a project and the library by words: the declarations whose name,
-- signature or doc comment holds the words of a query.  A search by a part of a
-- name finds what a caller can already half spell; this one finds what a caller
-- can only describe, such as a type or what a function is for.

import array.{get as arrayAt}
import list.{reverse, sortOn, unique}
import string.{contains, endsWith, join, startsWith, toLower, trim, words}
import support.char.{isIdentChar, isUpper}
import tools.agent_symbols.{
  Filter(..), Site(..), Snapshot, Symbol(..), allSymbols, inScope, linesOf,
  signatureOf
}

{- | The words a search by words looks for in [query]: its identifiers in lower
   case, each once.  One letter is a type variable, which no doc comment or other
   signature has to share; punctuation is none, and neither are the small words of a
   description.

   > queryTerms "List a -> Int -> Option a"
   ["list", "int", "option"]
   > queryTerms "join the strings with a separator"
   ["join", "strings", "separator"]
   > queryTerms "a -> b"
   [] -}
export
queryTerms : String -> List String
queryTerms query =
  unique
    (filter
      (w => stringLength w > 1 && not (elem w smallWords))
      (map toLower (identifiers query)))

-- The words of a description that say nothing of what is described.
smallWords : List String
smallWords = [
  "an",
  "and",
  "as",
  "at",
  "by",
  "for",
  "from",
  "in",
  "into",
  "is",
  "it",
  "of",
  "on",
  "or",
  "that",
  "the",
  "to",
  "with",
]

{- | Whether [query] describes a type, which is looked for in signatures alone. -}
export
isTypeQuery : String -> Bool
isTypeQuery query = contains "->" query

-- [wmHeld] is how many of the words each of [wmSymbols] holds: all of them, or the
-- most that any declaration holds when none holds all.
public export data WordMatch = WordMatch {
  wmSymbols : List Symbol,
  wmHeld : Int,
}

data Scored = Scored {
  scHeld : Int,
  scRank : (Int, Int, Int, Int),
  scSymbol : Symbol,
}

{- | The declarations [wanted] keeps that hold [words], which are in lower case, in
   their name, signature or doc comment, or in the signature alone when [typed].  A
   word is held as a whole word, a plural for its singular and a part of a camel-case
   name for the name: `lines` is in `readLines`, and `time` is not in `timed`.

   The answer is the declarations that hold every word; when none does, those that
   hold the most, if that is half of them or more.  They are ordered by how many of
   the words are in the name, then in the signature, for a type by the shorter
   signature, and an exported one comes before a private one.  The library's private
   declarations are left out, since no caller can use them.  [wanted]'s text is not
   read. -}
export
searchWords : Snapshot -> Filter -> Bool -> List String -> WordMatch
searchWords snap wanted typed words =
  let keep s =
    (wanted.fiKind == None || wanted.fiKind == Some s.syKind)
      && inScope wanted.fiScope s
      && (s.syPublic || not (s.syLibrary || wanted.fiExported))
  let scored =
    filterMap
      (s => if keep s then scoreOf snap typed words s else None)
      (allSymbols snap)
  let best = fold (most sc => max most sc.scHeld) 0 scored
  if best == 0 || best * 2 < length words then
    WordMatch { wmSymbols = [], wmHeld = 0 }
  else
    WordMatch {
      wmSymbols =
        scored
          |> filter (sc => sc.scHeld == best)
          |> sortOn (sc => sc.scRank)
          |> map (sc => sc.scSymbol),
      wmHeld = best,
    }

-- [s] with how many of the words it holds, when it holds any.  The doc comment is
-- read only for the words the name and the signature leave.
scoreOf : Snapshot -> Bool -> List String -> Symbol -> Option Scored
scoreOf snap typed words s =
  let written = signatureOf snap s
  let inWritten = termsOf written
  let secret = if s.syPublic then 0 else 1
  let scored held rank =
    if held == 0 then
      None
    else
      Some Scored {
        scHeld = held,
        scRank = rank,
        scSymbol = s,
      }
  if typed then
    scored (count (heldBy inWritten) words) (
      0,
      stringLength written,
      secret,
      s.syOrdinal,
    )
  else
    let named = termsOf "\{s.syName} \{s.syModule}"
    let inName = count (heldBy named) words
    let afterName = filter (w => not (heldBy named w)) words
    let inSignature = count (heldBy inWritten) afterName
    let left = filter (w => not (heldBy inWritten w)) afterName
    scored (inName + inSignature + countInDoc snap s left) (
      0 - inName,
      0 - inSignature,
      secret,
      s.syOrdinal,
    )

countInDoc : Snapshot -> Symbol -> List String -> Int
countInDoc _ _ [] = 0
countInDoc snap s left = match s.sySite
  Site path _ =>
    let doc = termsOf (docAbove (linesOf snap path) s.syFirst)
    count (heldBy doc) left

-- Whether [word] is one of [held], or its plural or singular.
heldBy : List String -> String -> Bool
heldBy held word =
  any (h => h == word || h == "\{word}s" || word == "\{h}s") held

identifiers : String -> List String
identifiers text =
  words
    (stringFromChars
      (map (c => if isIdentChar c then c else ' ') (stringToChars text)))

{- The words of [text] as a search compares them: each identifier in lower case, and
   the parts of one written in camel case or with underscores.

   > termsOf "readLines : String -> List String"
   ["readlines", "read", "lines", "string", "list", "string"]
   > termsOf "hash_map.HashMap"
   ["hash_map", "hash", "map", "hashmap", "hash", "map"] -}
termsOf : String -> List String
termsOf text =
  flatMap
    (ident =>
      let whole = toLower ident
      match nameParts ident
        parts@(_ :: _ :: _) => whole :: parts
        _ => [whole])
    (identifiers text)

-- > nameParts "nowEpochSeconds"
-- ["now", "epoch", "seconds"]
-- > nameParts "zip"
-- ["zip"]
nameParts : String -> List String
nameParts ident =
  let step (afterSmall, acc) c =
    if c == '_' then
      (False, ' ' :: acc)
    else if isUpper c && afterSmall then
      (False, c :: ' ' :: acc)
    else
      (not (isUpper c), c :: acc)
  let (_, spaced) = fold step (False, []) (toList (stringToChars ident))
  words (toLower (stringFromChars (arrayFromList (reverse spaced))))

-- How many lines of comment above a declaration are read as its doc.
mostDocLines : Int
mostDocLines = 80

{- The marked comment that ends on the line above line [first] of [rows], counted
   from 1, or "".  It is read from the lines alone, which is what lets a search read
   it for every declaration: a run of `--` lines, or one `{- -}` block, whose first
   line carries the `|` of a doc comment.

   > docAbove (arrayFromList ["-- | Adds one.", "-- Twice is two.", "inc : Int -> Int"]) 3
   "-- | Adds one.\n-- Twice is two."
   > docAbove (arrayFromList ["{- | Adds one.", "   Twice is two. -}", "export", "inc : Int -> Int"]) 3
   "{- | Adds one.\n   Twice is two. -}"
   > docAbove (arrayFromList ["-- a note", "inc : Int -> Int"]) 2
   "" -}
docAbove : Array String -> Int -> String
docAbove rows first =
  let lineAt n = optionOr "" (arrayAt (n - 1) rows)
  let marked acc = match acc
    top :: _ if startsWith "-- |" (trim top) || startsWith "{- |" (trim top) =>
      join "\n" acc
    _ => ""
  let block n acc =
    let line = lineAt n
    if n < 1 || length acc >= mostDocLines then
      ""
    else if contains "{-" line then
      marked (line :: acc)
    else
      block (n - 1) (line :: acc)
  let run n acc =
    let line = trim (lineAt n)
    if n >= 1 && length acc < mostDocLines && startsWith "--" line then
      run (n - 1) (lineAt n :: acc)
    else
      marked acc
  if endsWith "-}" (trim (lineAt (first - 1))) then
    block (first - 1) []
  else
    run (first - 1) []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "startsWith" false) (mem "toLower" false) (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "isUpper" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Filter" true) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "allSymbols" false) (mem "inScope" false) (mem "linesOf" false) (mem "signatureOf" false))))
(DTypeSig true "queryTerms" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "queryTerms" ((PVar "query")) (EApp (EVar "unique") (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "w")) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "w")) (EVar "smallWords")))))) (EApp (EApp (EVar "map") (EVar "toLower")) (EApp (EVar "identifiers") (EVar "query"))))))
(DTypeSig false "smallWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "smallWords" () (EListLit (ELit (LString "an")) (ELit (LString "and")) (ELit (LString "as")) (ELit (LString "at")) (ELit (LString "by")) (ELit (LString "for")) (ELit (LString "from")) (ELit (LString "in")) (ELit (LString "into")) (ELit (LString "is")) (ELit (LString "it")) (ELit (LString "of")) (ELit (LString "on")) (ELit (LString "or")) (ELit (LString "that")) (ELit (LString "the")) (ELit (LString "to")) (ELit (LString "with"))))
(DTypeSig true "isTypeQuery" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTypeQuery" ((PVar "query")) (EApp (EApp (EVar "contains") (ELit (LString "->"))) (EVar "query")))
(DData Public "WordMatch" () ((variant "WordMatch" (ConNamed (field "wmSymbols" (TyApp (TyCon "List") (TyCon "Symbol"))) (field "wmHeld" (TyCon "Int"))))) ())
(DData Private "Scored" () ((variant "Scored" (ConNamed (field "scHeld" (TyCon "Int")) (field "scRank" (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (field "scSymbol" (TyCon "Symbol"))))) ())
(DTypeSig true "searchWords" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "WordMatch"))))))
(DFunDef false "searchWords" ((PVar "snap") (PVar "wanted") (PVar "typed") (PVar "words")) (EBlock (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EBinOp "||" (EFieldAccess (EVar "s") "syLibrary") (EFieldAccess (EVar "wanted") "fiExported"))))))) (DoLet false false (PVar "scored") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EApp (EApp (EApp (EApp (EVar "scoreOf") (EVar "snap")) (EVar "typed")) (EVar "words")) (EVar "s")) (EVar "None")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false false (PVar "best") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "most") (PVar "sc")) (EApp (EApp (EVar "max") (EVar "most")) (EFieldAccess (EVar "sc") "scHeld")))) (ELit (LInt 0))) (EVar "scored"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "best") (ELit (LInt 0))) (EBinOp "<" (EBinOp "*" (EVar "best") (ELit (LInt 2))) (EApp (EVar "length") (EVar "words")))) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EListLit)) (fa "wmHeld" (ELit (LInt 0))))) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "scored") (EApp (EVar "filter") (ELam ((PVar "sc")) (EBinOp "==" (EFieldAccess (EVar "sc") "scHeld") (EVar "best"))))) (EApp (EVar "sortOn") (ELam ((PVar "sc")) (EFieldAccess (EVar "sc") "scRank")))) (EApp (EVar "map") (ELam ((PVar "sc")) (EFieldAccess (EVar "sc") "scSymbol"))))) (fa "wmHeld" (EVar "best"))))))))
(DTypeSig false "scoreOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyCon "Scored")))))))
(DFunDef false "scoreOf" ((PVar "snap") (PVar "typed") (PVar "words") (PVar "s")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "signatureOf") (EVar "snap")) (EVar "s"))) (DoLet false false (PVar "inWritten") (EApp (EVar "termsOf") (EVar "written"))) (DoLet false false (PVar "secret") (EIf (EFieldAccess (EVar "s") "syPublic") (ELit (LInt 0)) (ELit (LInt 1)))) (DoLet false true (PVar "scored") (ELam ((PVar "held")) (ELam ((PVar "rank")) (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Scored" ((fa "scHeld" (EVar "held")) (fa "scRank" (EVar "rank")) (fa "scSymbol" (EVar "s"))))))))) (DoExpr (EIf (EVar "typed") (EApp (EApp (EVar "scored") (EApp (EApp (EVar "count") (EApp (EVar "heldBy") (EVar "inWritten"))) (EVar "words"))) (ETuple (ELit (LInt 0)) (EApp (EVar "stringLength") (EVar "written")) (EVar "secret") (EFieldAccess (EVar "s") "syOrdinal"))) (EBlock (DoLet false false (PVar "named") (EApp (EVar "termsOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ""))))) (DoLet false false (PVar "inName") (EApp (EApp (EVar "count") (EApp (EVar "heldBy") (EVar "named"))) (EVar "words"))) (DoLet false false (PVar "afterName") (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EApp (EVar "not") (EApp (EApp (EVar "heldBy") (EVar "named")) (EVar "w"))))) (EVar "words"))) (DoLet false false (PVar "inSignature") (EApp (EApp (EVar "count") (EApp (EVar "heldBy") (EVar "inWritten"))) (EVar "afterName"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (ELam ((PVar "w")) (EApp (EVar "not") (EApp (EApp (EVar "heldBy") (EVar "inWritten")) (EVar "w"))))) (EVar "afterName"))) (DoExpr (EApp (EApp (EVar "scored") (EBinOp "+" (EBinOp "+" (EVar "inName") (EVar "inSignature")) (EApp (EApp (EApp (EVar "countInDoc") (EVar "snap")) (EVar "s")) (EVar "left")))) (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "inName")) (EBinOp "-" (ELit (LInt 0)) (EVar "inSignature")) (EVar "secret") (EFieldAccess (EVar "s") "syOrdinal")))))))))
(DTypeSig false "countInDoc" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "countInDoc" (PWild PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countInDoc" ((PVar "snap") (PVar "s") (PVar "left")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBlock (DoLet false false (PVar "doc") (EApp (EVar "termsOf") (EApp (EApp (EVar "docAbove") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EFieldAccess (EVar "s") "syFirst")))) (DoExpr (EApp (EApp (EVar "count") (EApp (EVar "heldBy") (EVar "doc"))) (EVar "left")))))))
(DTypeSig false "heldBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "heldBy" ((PVar "held") (PVar "word")) (EApp (EApp (EVar "any") (ELam ((PVar "h")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "h") (EVar "word")) (EBinOp "==" (EVar "h") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "s"))))) (EBinOp "==" (EVar "word") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "s"))))))) (EVar "held")))
(DTypeSig false "identifiers" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "identifiers" ((PVar "text")) (EApp (EVar "words") (EApp (EVar "stringFromChars") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isIdentChar") (EVar "c")) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "text"))))))
(DTypeSig false "termsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "termsOf" ((PVar "text")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "ident")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "toLower") (EVar "ident"))) (DoExpr (EMatch (EApp (EVar "nameParts") (EVar "ident")) (arm (PAs "parts" (PCons PWild (PCons PWild PWild))) () (EBinOp "::" (EVar "whole") (EVar "parts"))) (arm PWild () (EListLit (EVar "whole")))))))) (EApp (EVar "identifiers") (EVar "text"))))
(DTypeSig false "nameParts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nameParts" ((PVar "ident")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "afterSmall") (PVar "acc"))) (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (ETuple (EVar "False") (EBinOp "::" (ELit (LChar " ")) (EVar "acc"))) (EIf (EBinOp "&&" (EApp (EVar "isUpper") (EVar "c")) (EVar "afterSmall")) (ETuple (EVar "False") (EBinOp "::" (EVar "c") (EBinOp "::" (ELit (LChar " ")) (EVar "acc")))) (ETuple (EApp (EVar "not") (EApp (EVar "isUpper") (EVar "c"))) (EBinOp "::" (EVar "c") (EVar "acc")))))))) (DoLet false false (PTuple PWild (PVar "spaced")) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EVar "False") (EListLit))) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "ident"))))) (DoExpr (EApp (EVar "words") (EApp (EVar "toLower") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "spaced")))))))))
(DTypeSig false "mostDocLines" (TyCon "Int"))
(DFunDef false "mostDocLines" () (ELit (LInt 80)))
(DTypeSig false "docAbove" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "docAbove" ((PVar "rows") (PVar "first")) (EBlock (DoLet false true (PVar "lineAt") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows"))))) (DoLet false true (PVar "marked") (ELam ((PVar "acc")) (EMatch (EVar "acc") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-- |"))) (EApp (EVar "trim") (EVar "top"))) (EApp (EApp (EVar "startsWith") (ELit (LString "{- |"))) (EApp (EVar "trim") (EVar "top")))))) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "acc"))) (arm PWild () (ELit (LString "")))))) (DoLet false true (PVar "block") (ELam ((PVar "n")) (ELam ((PVar "acc")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "lineAt") (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">=" (EApp (EVar "length") (EVar "acc")) (EVar "mostDocLines"))) (ELit (LString "")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "line")) (EApp (EVar "marked") (EBinOp "::" (EVar "line") (EVar "acc"))) (EApp (EApp (EVar "block") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "line") (EVar "acc")))))))))) (DoLet false true (PVar "run") (ELam ((PVar "n")) (ELam ((PVar "acc")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "trim") (EApp (EVar "lineAt") (EVar "n")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 1))) (EBinOp "<" (EApp (EVar "length") (EVar "acc")) (EVar "mostDocLines"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "line"))) (EApp (EApp (EVar "run") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "lineAt") (EVar "n")) (EVar "acc"))) (EApp (EVar "marked") (EVar "acc")))))))) (DoExpr (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "-}"))) (EApp (EVar "trim") (EApp (EVar "lineAt") (EBinOp "-" (EVar "first") (ELit (LInt 1)))))) (EApp (EApp (EVar "block") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EVar "run") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EListLit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "startsWith" false) (mem "toLower" false) (mem "trim" false) (mem "words" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false) (mem "isUpper" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Filter" true) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "allSymbols" false) (mem "inScope" false) (mem "linesOf" false) (mem "signatureOf" false))))
(DTypeSig true "queryTerms" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "queryTerms" ((PVar "query")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "w")) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "w")) (EVar "smallWords")))))) (EApp (EApp (EMethodRef "map") (EVar "toLower")) (EApp (EVar "identifiers") (EVar "query"))))))
(DTypeSig false "smallWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "smallWords" () (EListLit (ELit (LString "an")) (ELit (LString "and")) (ELit (LString "as")) (ELit (LString "at")) (ELit (LString "by")) (ELit (LString "for")) (ELit (LString "from")) (ELit (LString "in")) (ELit (LString "into")) (ELit (LString "is")) (ELit (LString "it")) (ELit (LString "of")) (ELit (LString "on")) (ELit (LString "or")) (ELit (LString "that")) (ELit (LString "the")) (ELit (LString "to")) (ELit (LString "with"))))
(DTypeSig true "isTypeQuery" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTypeQuery" ((PVar "query")) (EApp (EApp (EVar "contains") (ELit (LString "->"))) (EVar "query")))
(DData Public "WordMatch" () ((variant "WordMatch" (ConNamed (field "wmSymbols" (TyApp (TyCon "List") (TyCon "Symbol"))) (field "wmHeld" (TyCon "Int"))))) ())
(DData Private "Scored" () ((variant "Scored" (ConNamed (field "scHeld" (TyCon "Int")) (field "scRank" (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (field "scSymbol" (TyCon "Symbol"))))) ())
(DTypeSig true "searchWords" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Filter") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "WordMatch"))))))
(DFunDef false "searchWords" ((PVar "snap") (PVar "wanted") (PVar "typed") (PVar "words")) (EBlock (DoLet false true (PVar "keep") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EVar "None")) (EBinOp "==" (EFieldAccess (EVar "wanted") "fiKind") (EApp (EVar "Some") (EFieldAccess (EVar "s") "syKind")))) (EApp (EApp (EVar "inScope") (EFieldAccess (EVar "wanted") "fiScope")) (EVar "s"))) (EBinOp "||" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EBinOp "||" (EFieldAccess (EVar "s") "syLibrary") (EFieldAccess (EVar "wanted") "fiExported"))))))) (DoLet false false (PVar "scored") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EIf (EApp (EVar "keep") (EVar "s")) (EApp (EApp (EApp (EApp (EVar "scoreOf") (EVar "snap")) (EVar "typed")) (EVar "words")) (EVar "s")) (EVar "None")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false false (PVar "best") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "most") (PVar "sc")) (EApp (EApp (EMethodRef "max") (EVar "most")) (EFieldAccess (EVar "sc") "scHeld")))) (ELit (LInt 0))) (EVar "scored"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "best") (ELit (LInt 0))) (EBinOp "<" (EBinOp "*" (EVar "best") (ELit (LInt 2))) (EApp (EMethodRef "length") (EVar "words")))) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EListLit)) (fa "wmHeld" (ELit (LInt 0))))) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "scored") (EApp (EMethodRef "filter") (ELam ((PVar "sc")) (EBinOp "==" (EFieldAccess (EVar "sc") "scHeld") (EVar "best"))))) (EApp (EVar "sortOn") (ELam ((PVar "sc")) (EFieldAccess (EVar "sc") "scRank")))) (EApp (EMethodRef "map") (ELam ((PVar "sc")) (EFieldAccess (EVar "sc") "scSymbol"))))) (fa "wmHeld" (EVar "best"))))))))
(DTypeSig false "scoreOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Symbol") (TyApp (TyCon "Option") (TyCon "Scored")))))))
(DFunDef false "scoreOf" ((PVar "snap") (PVar "typed") (PVar "words") (PVar "s")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "signatureOf") (EVar "snap")) (EVar "s"))) (DoLet false false (PVar "inWritten") (EApp (EVar "termsOf") (EVar "written"))) (DoLet false false (PVar "secret") (EIf (EFieldAccess (EVar "s") "syPublic") (ELit (LInt 0)) (ELit (LInt 1)))) (DoLet false true (PVar "scored") (ELam ((PVar "held")) (ELam ((PVar "rank")) (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Scored" ((fa "scHeld" (EVar "held")) (fa "scRank" (EVar "rank")) (fa "scSymbol" (EVar "s"))))))))) (DoExpr (EIf (EVar "typed") (EApp (EApp (EVar "scored") (EApp (EApp (EDictApp "count") (EApp (EVar "heldBy") (EVar "inWritten"))) (EVar "words"))) (ETuple (ELit (LInt 0)) (EApp (EVar "stringLength") (EVar "written")) (EVar "secret") (EFieldAccess (EVar "s") "syOrdinal"))) (EBlock (DoLet false false (PVar "named") (EApp (EVar "termsOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString ""))))) (DoLet false false (PVar "inName") (EApp (EApp (EDictApp "count") (EApp (EVar "heldBy") (EVar "named"))) (EVar "words"))) (DoLet false false (PVar "afterName") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EApp (EVar "not") (EApp (EApp (EVar "heldBy") (EVar "named")) (EVar "w"))))) (EVar "words"))) (DoLet false false (PVar "inSignature") (EApp (EApp (EDictApp "count") (EApp (EVar "heldBy") (EVar "inWritten"))) (EVar "afterName"))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "w")) (EApp (EVar "not") (EApp (EApp (EVar "heldBy") (EVar "inWritten")) (EVar "w"))))) (EVar "afterName"))) (DoExpr (EApp (EApp (EVar "scored") (EBinOp "+" (EBinOp "+" (EVar "inName") (EVar "inSignature")) (EApp (EApp (EApp (EVar "countInDoc") (EVar "snap")) (EVar "s")) (EVar "left")))) (ETuple (EBinOp "-" (ELit (LInt 0)) (EVar "inName")) (EBinOp "-" (ELit (LInt 0)) (EVar "inSignature")) (EVar "secret") (EFieldAccess (EVar "s") "syOrdinal")))))))))
(DTypeSig false "countInDoc" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "countInDoc" (PWild PWild (PList)) (ELit (LInt 0)))
(DFunDef false "countInDoc" ((PVar "snap") (PVar "s") (PVar "left")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "path") PWild) () (EBlock (DoLet false false (PVar "doc") (EApp (EVar "termsOf") (EApp (EApp (EVar "docAbove") (EApp (EApp (EVar "linesOf") (EVar "snap")) (EVar "path"))) (EFieldAccess (EVar "s") "syFirst")))) (DoExpr (EApp (EApp (EDictApp "count") (EApp (EVar "heldBy") (EVar "doc"))) (EVar "left")))))))
(DTypeSig false "heldBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "heldBy" ((PVar "held") (PVar "word")) (EApp (EApp (EDictApp "any") (ELam ((PVar "h")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "h") (EVar "word")) (EBinOp "==" (EVar "h") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "s"))))) (EBinOp "==" (EVar "word") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "s"))))))) (EVar "held")))
(DTypeSig false "identifiers" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "identifiers" ((PVar "text")) (EApp (EVar "words") (EApp (EVar "stringFromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isIdentChar") (EVar "c")) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "text"))))))
(DTypeSig false "termsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "termsOf" ((PVar "text")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ident")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "toLower") (EVar "ident"))) (DoExpr (EMatch (EApp (EVar "nameParts") (EVar "ident")) (arm (PAs "parts" (PCons PWild (PCons PWild PWild))) () (EBinOp "::" (EVar "whole") (EVar "parts"))) (arm PWild () (EListLit (EVar "whole")))))))) (EApp (EVar "identifiers") (EVar "text"))))
(DTypeSig false "nameParts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nameParts" ((PVar "ident")) (EBlock (DoLet false true (PVar "step") (ELam ((PTuple (PVar "afterSmall") (PVar "acc"))) (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "_"))) (ETuple (EVar "False") (EBinOp "::" (ELit (LChar " ")) (EVar "acc"))) (EIf (EBinOp "&&" (EApp (EVar "isUpper") (EVar "c")) (EVar "afterSmall")) (ETuple (EVar "False") (EBinOp "::" (EVar "c") (EBinOp "::" (ELit (LChar " ")) (EVar "acc")))) (ETuple (EApp (EVar "not") (EApp (EVar "isUpper") (EVar "c"))) (EBinOp "::" (EVar "c") (EVar "acc")))))))) (DoLet false false (PTuple PWild (PVar "spaced")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EVar "False") (EListLit))) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "ident"))))) (DoExpr (EApp (EVar "words") (EApp (EVar "toLower") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EVar "reverse") (EVar "spaced")))))))))
(DTypeSig false "mostDocLines" (TyCon "Int"))
(DFunDef false "mostDocLines" () (ELit (LInt 80)))
(DTypeSig false "docAbove" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "docAbove" ((PVar "rows") (PVar "first")) (EBlock (DoLet false true (PVar "lineAt") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rows"))))) (DoLet false true (PVar "marked") (ELam ((PVar "acc")) (EMatch (EVar "acc") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-- |"))) (EApp (EVar "trim") (EVar "top"))) (EApp (EApp (EVar "startsWith") (ELit (LString "{- |"))) (EApp (EVar "trim") (EVar "top")))))) (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "acc"))) (arm PWild () (ELit (LString "")))))) (DoLet false true (PVar "block") (ELam ((PVar "n")) (ELam ((PVar "acc")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "lineAt") (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1))) (EBinOp ">=" (EApp (EMethodRef "length") (EVar "acc")) (EVar "mostDocLines"))) (ELit (LString "")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "line")) (EApp (EVar "marked") (EBinOp "::" (EVar "line") (EVar "acc"))) (EApp (EApp (EVar "block") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "line") (EVar "acc")))))))))) (DoLet false true (PVar "run") (ELam ((PVar "n")) (ELam ((PVar "acc")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "trim") (EApp (EVar "lineAt") (EVar "n")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 1))) (EBinOp "<" (EApp (EMethodRef "length") (EVar "acc")) (EVar "mostDocLines"))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "line"))) (EApp (EApp (EVar "run") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "lineAt") (EVar "n")) (EVar "acc"))) (EApp (EVar "marked") (EVar "acc")))))))) (DoExpr (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "-}"))) (EApp (EVar "trim") (EApp (EVar "lineAt") (EBinOp "-" (EVar "first") (ELit (LInt 1)))))) (EApp (EApp (EVar "block") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EVar "run") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EListLit))))))
