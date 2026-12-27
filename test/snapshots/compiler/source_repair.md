# META
source_lines=270
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/source_repair.mdk — a source in the middle of an edit, with the
-- declarations that do not parse left out, for the requests of an editor that are about
-- the others.
--
-- What is left keeps its lines and columns: a declaration is left out by writing blanks
-- over it.  So every tool reads the result as it reads a file, and an answer about it is
-- an answer about the source.

import array.{get as arrayAt}
import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import frontend.ast.{Loc(..)}
import frontend.parser.{parseErrorDiagnostic, parseLocatedResult}
import frontend.parse_diagnostic.{diagnosticLoc}
import string as S
import list as L
import list.{dropWhileEnd, indexed, last, reverse, takeWhile}
import string.{join, split, splitOnce, startsWith, stripPrefix, trim}
import support.char.{isIdentChar}

-- The declarations one source may have left out.  Each costs a parse.
repairLimit : Int
repairLimit = 12

{- | [src] with what does not parse blanked, so that the rest does: one line of a
   declaration when that is enough, and else the declaration.  A function with a
   signature keeps its type: its body is a `panic`.  [src] itself when it parses, and
   when no such text is found.

   > repairedText "f x =\n  let y = (\n  x\n"
   "f x =\n           \n  x\n"

   > repairedText "a = (1\nb = 2\n"
   "      \nb = 2\n"

   > repairedText "impl A Int where\n  f = 1\n  g = (1\nb = 2\n"
   "impl A Int where\n  f = 1\n        \nb = 2\n"

   > repairedText "a = 1\nb = \"x\nc = 3\n"
   "a = 1\n      \nc = 3\n"

   > repairedText "a : Int\na = (1\nb = a\n"
   "a : Int\na = panic \"\"\nb = a\n"

   > repairedText "a = 1\n"
   "a = 1\n" -}
export
repairedText : String -> String
repairedText = repairedWith (line chunk text =>
  let out =
    if isSigned chunk text then
      stubbed "panic \"\"" chunk text
    else
      blanked chunk text
  mended line chunk out text)

{- | `repairedText` with a function that is left out kept as a name, its body `()`, so
   that its uses are still uses of it.  Its type is lost: this is a text to look names
   up in.

   > namesText "f x = (1\nb = f 2\n"
   "f x = ()\nb = f 2\n" -}
export
namesText : String -> String
namesText = repairedWith (line chunk text =>
  mended line chunk (stubbed "()" chunk text) text)

repairedWith : (Int -> Chunk -> String -> String) -> String -> String
repairedWith repair src = go repairLimit src
  where
    go fuel text = match errorLine text
      None => text
      Some line =>
        if fuel == 0 then
          src
        else match brokenChunk (chunksOf text) line
          None => src
          Some chunk => go (fuel - 1) (repair line chunk text)

-- [text] with one line of [chunk] blanked when the rest of it then parses, the line its
-- error is on or the one above, or the last of what is no function, and else
-- [otherwise'].
mended : Int -> Chunk -> String -> String -> String
mended line chunk otherwise' text =
  let without at = blankLines (== at) chunk.chText
  let parses at = at > 0 && isNone (errorLine (without at))
  let own = line - chunk.chFirst
  -- a bracket left open on the last line is reported below the declaration
  let ends =
    if isSome (clauseHead chunk) then [] else [chunk.chLast - chunk.chFirst]
  match find parses ([own, own - 1] ++ ends)
    Some at => blankLines (== chunk.chFirst + at) text
    None => otherwise'

-- The first line of [chunk] that is no modifier, and how many are above it.
headLine : Chunk -> (Int, String)
headLine chunk =
  let rows = split "\n" chunk.chText
  let above = length (takeWhile isModifier rows)
  (above, optionOr "" (arrayAt above (arrayFromList rows)))

-- Whether [text] has a signature of the function [chunk] is a clause of.
isSigned : Chunk -> String -> Bool
isSigned chunk text =
  let name = split " " (snd (headLine chunk)) |> L.head |> optionOr ""
  let signs line =
    startsWith "\{name} :" (optionOr line (stripPrefix "export " line))
  name /= "" && any signs (split "\n" text)

-- What is before the `=` of the function's clause that [chunk] is.
clauseHead : Chunk -> Option String
clauseHead chunk =
  let head = snd (headLine chunk)
  let kept = match splitOnce " =" (head ++ " ")
    Some (before, _) => before
    None => head
  if isIdentStart (S.take 1 kept) && isNone (errorLine "\{kept} = ()\n") then
    Some kept
  else
    None

-- [text] with [chunk] blanked but for the head of a function's clause, of this [body].
stubbed : String -> Chunk -> String -> String
stubbed body chunk text =
  let above = fst (headLine chunk)
  let blank = blanked chunk text
  match clauseHead chunk
    None => blank
    Some head =>
      let put (i, line) =
        if i == chunk.chFirst + above then "\{head} = \{body}" else line
      join "\n" (map put (indexed (split "\n" blank)))

isIdentStart : String -> Bool
isIdentStart c = c /= "" && S.toLower c == c && c /= "@"

-- The line a source's first parse error is on, from 0.
errorLine : String -> Option Int
errorLine text = match parseLocatedResult text
  Ok _ => None
  Err e =>
    let (Loc _ line _ _ _) = diagnosticLoc (parseErrorDiagnostic e)
    Some (line - 1)

-- The lines of one declaration, from 0, the last included, with its text.
data Chunk = { chFirst : Int, chLast : Int, chText : String }

-- The declaration an error on [line] is of: the nearest at or above it that does not
-- parse alone, since an open bracket is reported where a later declaration starts, and
-- else the one the line is in.
brokenChunk : List Chunk -> Int -> Option Chunk
brokenChunk chunks line =
  let above = reverse (filter (c => c.chFirst <= line) chunks)
  match find (c => isSome (errorLine c.chText)) above
    Some chunk => Some chunk
    None => find (c => trim c.chText /= "") above

-- The declarations of a source by its layout alone: each starts at a line whose first
-- column has a name or an attribute, a modifier alone on its line belonging to what is
-- below it.
chunksOf : String -> List Chunk
chunksOf text =
  let rows = indexed (split "\n" text)
  let (done, open, _) = fold step ([], [], False) rows
  reverse (closed open done)
  where
    step (done, open, held) (i, line) =
      if startsChunk line && not held then
        (closed open done, [(i, line)], isModifier line)
      else if isEmpty open then
        (done, [], False)
      else
        (
          done,
          (i, line) :: open,
          held && not (startsChunk line && not (isModifier line)),
        )

closed : List (Int, String) -> List Chunk -> List Chunk
closed open done =
  let rows = dropWhileEnd ((_, line) => isBetween line) (reverse open)
  match (rows, last rows)
    ((first, _) :: _, Some (end, _)) =>
      Chunk {
          chFirst = first,
          chLast = end,
          chText = join "\n" (map snd rows) ++ "\n",
        }
        :: done
    _ => done

startsChunk : String -> Bool
startsChunk line = match arrayAt 0 (stringToChars line)
  Some c => isIdentChar c || c == '@'
  None => False

isModifier : String -> Bool
isModifier line =
  let word = trim line
  word == "export" || word == "public export" || startsWith "@" word

-- A blank line or a comment of the first column, which is of the declaration below it.
isBetween : String -> Bool
isBetween line = trim line == "" || startsWith "--" line || startsWith "{-" line

blanked : Chunk -> String -> String
blanked chunk = blankLines (i => chunk.chFirst <= i && i <= chunk.chLast)

blankLines : (Int -> Bool) -> String -> String
blankLines isOut text =
  let blank (i, line) =
    if isOut i then
      stringFromChars
        (map (c => if c == '\r' then c else ' ') (stringToChars line))
    else
      line
  join "\n" (map blank (indexed (split "\n" text)))

{- | [src] with a `panic` for the body of each function that has a signature, but for the
   declaration that has [line], counted from 1.  The names and the types of what is left
   are those of [src], and a check of it does not read the bodies.

   > signaturesBut 5 "f : Int -> Int\nf 0 = 1\nf x =\n  x\na = f\n"
   "f : Int -> Int\nf = panic \"\"\n     \n   \na = f\n" -}
export
signaturesBut : Int -> String -> String
signaturesBut line src =
  let rows = split "\n" src
  let signed = hmNew ()
  let written = hmNew ()
  each
    (row => match split " " (optionOr row (stripPrefix "export " row))
      name :: ":" :: _ if startsChunk name => hmSet name () signed
      _ => ())
    rows
  let out = hmNew ()
  each
    (chunk =>
      let isOwn = chunk.chFirst <= line - 1 && line - 1 <= chunk.chLast
      match split " " (firstLine chunk.chText)
        name :: next :: _ if not isOwn
          && next /= ":"
          && isSome (hmGet name signed) =>
          each (i => hmSet i "" out) [chunk.chFirst..=chunk.chLast]
          if isNone (hmGet name written) then
            hmSet name () written
            hmSet chunk.chFirst "\{name} = panic \"\"" out
        _ => ())
    (chunksOf src)
  let row (i, text) = match hmGet i out
    None => text
    Some "" =>
      stringFromChars
        (map (c => if c == '\r' then c else ' ') (stringToChars text))
    Some stub => stub
  join "\n" (map row (indexed rows))

firstLine : String -> String
firstLine text = option text fst (splitOnce "\n" text)

{- | [src] with blanks for all but the declaration that has [line], counted from 1.

   > declarationAlone 2 "a = 1\nb = 2\nc = 3\n"
   "     \nb = 2\n     \n" -}
export
declarationAlone : Int -> String -> String
declarationAlone line src =
  let at = line - 1
  match find (c => c.chFirst <= at && at <= c.chLast) (chunksOf src)
    None => src
    Some own => blankLines (i => i < own.chFirst || i > own.chLast) src
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseErrorDiagnostic" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticLoc" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("list") ((mem "dropWhileEnd" false) (mem "indexed" false) (mem "last" false) (mem "reverse" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DTypeSig false "repairLimit" (TyCon "Int"))
(DFunDef false "repairLimit" () (ELit (LInt 12)))
(DTypeSig true "repairedText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedText" () (EApp (EVar "repairedWith") (ELam ((PVar "line") (PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "out") (EIf (EApp (EApp (EVar "isSigned") (EVar "chunk")) (EVar "text")) (EApp (EApp (EApp (EVar "stubbed") (ELit (LString "panic \"\""))) (EVar "chunk")) (EVar "text")) (EApp (EApp (EVar "blanked") (EVar "chunk")) (EVar "text")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mended") (EVar "line")) (EVar "chunk")) (EVar "out")) (EVar "text")))))))
(DTypeSig true "namesText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "namesText" () (EApp (EVar "repairedWith") (ELam ((PVar "line") (PVar "chunk") (PVar "text")) (EApp (EApp (EApp (EApp (EVar "mended") (EVar "line")) (EVar "chunk")) (EApp (EApp (EApp (EVar "stubbed") (ELit (LString "()"))) (EVar "chunk")) (EVar "text"))) (EVar "text")))))
(DTypeSig false "repairedWith" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repairedWith" ((PVar "repair") (PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "text")) (EMatch (EApp (EVar "errorLine") (EVar "text")) (arm (PCon "None") () (EVar "text")) (arm (PCon "Some" (PVar "line")) () (EIf (EBinOp "==" (EVar "fuel") (ELit (LInt 0))) (EVar "src") (EMatch (EApp (EApp (EVar "brokenChunk") (EApp (EVar "chunksOf") (EVar "text"))) (EVar "line")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "chunk")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "repair") (EVar "line")) (EVar "chunk")) (EVar "text"))))))))))) (EApp (EApp (EVar "go") (EVar "repairLimit")) (EVar "src"))))
(DTypeSig false "mended" (TyFun (TyCon "Int") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "mended" ((PVar "line") (PVar "chunk") (PVar "otherwise'") (PVar "text")) (EBlock (DoLet false true (PVar "without") (ELam ((PVar "at")) (EApp (EApp (EVar "blankLines") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "at")))) (EFieldAccess (EVar "chunk") "chText")))) (DoLet false true (PVar "parses") (ELam ((PVar "at")) (EBinOp "&&" (EBinOp ">" (EVar "at") (ELit (LInt 0))) (EApp (EVar "isNone") (EApp (EVar "errorLine") (EApp (EVar "without") (EVar "at"))))))) (DoLet false false (PVar "own") (EBinOp "-" (EVar "line") (EFieldAccess (EVar "chunk") "chFirst"))) (DoLet false false (PVar "ends") (EIf (EApp (EVar "isSome") (EApp (EVar "clauseHead") (EVar "chunk"))) (EListLit) (EListLit (EBinOp "-" (EFieldAccess (EVar "chunk") "chLast") (EFieldAccess (EVar "chunk") "chFirst"))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "parses")) (EBinOp "++" (EListLit (EVar "own") (EBinOp "-" (EVar "own") (ELit (LInt 1)))) (EVar "ends"))) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "blankLines") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "+" (EFieldAccess (EVar "chunk") "chFirst") (EVar "at"))))) (EVar "text"))) (arm (PCon "None") () (EVar "otherwise'"))))))
(DTypeSig false "headLine" (TyFun (TyCon "Chunk") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "headLine" ((PVar "chunk")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EFieldAccess (EVar "chunk") "chText"))) (DoLet false false (PVar "above") (EApp (EVar "length") (EApp (EApp (EVar "takeWhile") (EVar "isModifier")) (EVar "rows")))) (DoExpr (ETuple (EVar "above") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EVar "above")) (EApp (EVar "arrayFromList") (EVar "rows"))))))))
(DTypeSig false "isSigned" (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSigned" ((PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "name") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "snd") (EApp (EVar "headLine") (EVar "chunk")))) (EVar "L.head")) (EApp (EVar "optionOr") (ELit (LString ""))))) (DoLet false true (PVar "signs") (ELam ((PVar "line")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :")))) (EApp (EApp (EVar "optionOr") (EVar "line")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export "))) (EVar "line")))))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "any") (EVar "signs")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")))))))
(DTypeSig false "clauseHead" (TyFun (TyCon "Chunk") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "clauseHead" ((PVar "chunk")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "snd") (EApp (EVar "headLine") (EVar "chunk")))) (DoLet false false (PVar "kept") (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString " ="))) (EBinOp "++" (EVar "head") (ELit (LString " ")))) (arm (PCon "Some" (PTuple (PVar "before") PWild)) () (EVar "before")) (arm (PCon "None") () (EVar "head")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isIdentStart") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "kept"))) (EApp (EVar "isNone") (EApp (EVar "errorLine") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kept"))) (ELit (LString " = ()\n")))))) (EApp (EVar "Some") (EVar "kept")) (EVar "None")))))
(DTypeSig false "stubbed" (TyFun (TyCon "String") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "stubbed" ((PVar "body") (PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "fst") (EApp (EVar "headLine") (EVar "chunk")))) (DoLet false false (PVar "blank") (EApp (EApp (EVar "blanked") (EVar "chunk")) (EVar "text"))) (DoExpr (EMatch (EApp (EVar "clauseHead") (EVar "chunk")) (arm (PCon "None") () (EVar "blank")) (arm (PCon "Some" (PVar "head")) () (EBlock (DoLet false true (PVar "put") (ELam ((PTuple (PVar "i") (PVar "line"))) (EIf (EBinOp "==" (EVar "i") (EBinOp "+" (EFieldAccess (EVar "chunk") "chFirst") (EVar "above"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "put")) (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "blank"))))))))))))
(DTypeSig false "isIdentStart" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentStart" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "S.toLower") (EVar "c")) (EVar "c"))) (EBinOp "/=" (EVar "c") (ELit (LString "@")))))
(DTypeSig false "errorLine" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "errorLine" ((PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") PWild PWild PWild) (EApp (EVar "diagnosticLoc") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (DoExpr (EApp (EVar "Some") (EBinOp "-" (EVar "line") (ELit (LInt 1)))))))))
(DData Private "Chunk" () ((variant "Chunk" (ConNamed (field "chFirst" (TyCon "Int")) (field "chLast" (TyCon "Int")) (field "chText" (TyCon "String"))))) ())
(DTypeSig false "brokenChunk" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Chunk")))))
(DFunDef false "brokenChunk" ((PVar "chunks") (PVar "line")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "reverse") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "<=" (EFieldAccess (EVar "c") "chFirst") (EVar "line")))) (EVar "chunks")))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EApp (EVar "isSome") (EApp (EVar "errorLine") (EFieldAccess (EVar "c") "chText"))))) (EVar "above")) (arm (PCon "Some" (PVar "chunk")) () (EApp (EVar "Some") (EVar "chunk"))) (arm (PCon "None") () (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "trim") (EFieldAccess (EVar "c") "chText")) (ELit (LString ""))))) (EVar "above")))))))
(DTypeSig false "chunksOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Chunk"))))
(DFunDef false "chunksOf" ((PVar "text")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "done") (PVar "open") (PVar "held")) (PTuple (PVar "i") (PVar "line"))) (EIf (EBinOp "&&" (EApp (EVar "startsChunk") (EVar "line")) (EApp (EVar "not") (EVar "held"))) (ETuple (EApp (EApp (EVar "closed") (EVar "open")) (EVar "done")) (EListLit (ETuple (EVar "i") (EVar "line"))) (EApp (EVar "isModifier") (EVar "line"))) (EIf (EApp (EVar "isEmpty") (EVar "open")) (ETuple (EVar "done") (EListLit) (EVar "False")) (ETuple (EVar "done") (EBinOp "::" (ETuple (EVar "i") (EVar "line")) (EVar "open")) (EBinOp "&&" (EVar "held") (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "startsChunk") (EVar "line")) (EApp (EVar "not") (EApp (EVar "isModifier") (EVar "line")))))))))))) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")))) (DoLet false false (PTuple (PVar "done") (PVar "open") PWild) (EApp (EApp (EApp (EVar "fold") (EVar "step")) (ETuple (EListLit) (EListLit) (EVar "False"))) (EVar "rows"))) (DoExpr (EApp (EVar "reverse") (EApp (EApp (EVar "closed") (EVar "open")) (EVar "done")))))))
(DTypeSig false "closed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk")))))
(DFunDef false "closed" ((PVar "open") (PVar "done")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PTuple PWild (PVar "line"))) (EApp (EVar "isBetween") (EVar "line")))) (EApp (EVar "reverse") (EVar "open")))) (DoExpr (EMatch (ETuple (EVar "rows") (EApp (EVar "last") (EVar "rows"))) (arm (PTuple (PCons (PTuple (PVar "first") PWild) PWild) (PCon "Some" (PTuple (PVar "end") PWild))) () (EBinOp "::" (ERecordCreate "Chunk" ((fa "chFirst" (EVar "first")) (fa "chLast" (EVar "end")) (fa "chText" (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "rows"))) (ELit (LString "\n")))))) (EVar "done"))) (arm PWild () (EVar "done"))))))
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "line")) (EMatch (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "line"))) (arm (PCon "Some" (PVar "c")) () (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "@"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isModifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModifier" ((PVar "line")) (EBlock (DoLet false false (PVar "word") (EApp (EVar "trim") (EVar "line"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString "export"))) (EBinOp "==" (EVar "word") (ELit (LString "public export")))) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "word"))))))
(DTypeSig false "isBetween" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBetween" ((PVar "line")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "line")) (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "line"))) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "line"))))
(DTypeSig false "blanked" (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "blanked" ((PVar "chunk")) (EApp (EVar "blankLines") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "chunk") "chFirst") (EVar "i")) (EBinOp "<=" (EVar "i") (EFieldAccess (EVar "chunk") "chLast"))))))
(DTypeSig false "blankLines" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "blankLines" ((PVar "isOut") (PVar "text")) (EBlock (DoLet false true (PVar "blank") (ELam ((PTuple (PVar "i") (PVar "line"))) (EIf (EApp (EVar "isOut") (EVar "i")) (EApp (EVar "stringFromChars") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "line")))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "blank")) (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))))))))
(DTypeSig true "signaturesBut" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "signaturesBut" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PVar "signed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "row")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EVar "optionOr") (EVar "row")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export "))) (EVar "row")))) (arm (PCons (PVar "name") (PCons (PLit (LString ":")) PWild)) ((GBool (EApp (EVar "startsChunk") (EVar "name")))) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (arm PWild () (ELit LUnit))))) (EVar "rows"))) (DoLet false false (PVar "out") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "chunk")) (EBlock (DoLet false false (PVar "isOwn") (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "chunk") "chFirst") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EFieldAccess (EVar "chunk") "chLast")))) (DoExpr (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "firstLine") (EFieldAccess (EVar "chunk") "chText"))) (arm (PCons (PVar "name") (PCons (PVar "next") PWild)) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "isOwn")) (EBinOp "/=" (EVar "next") (ELit (LString ":")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "signed")))))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "hmSet") (EVar "i")) (ELit (LString ""))) (EVar "out")))) (ERangeList (EFieldAccess (EVar "chunk") "chFirst") (EFieldAccess (EVar "chunk") "chLast") true))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "written"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "chunk") "chFirst")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = panic \"\"")))) (EVar "out")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))))) (EApp (EVar "chunksOf") (EVar "src")))) (DoLet false true (PVar "row") (ELam ((PTuple (PVar "i") (PVar "text"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "i")) (EVar "out")) (arm (PCon "None") () (EVar "text")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "stringFromChars") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "text"))))) (arm (PCon "Some" (PVar "stub")) () (EVar "stub"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "row")) (EApp (EVar "indexed") (EVar "rows")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EApp (EApp (EApp (EVar "option") (EVar "text")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text"))))
(DTypeSig true "declarationAlone" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "declarationAlone" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "at") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "c") "chFirst") (EVar "at")) (EBinOp "<=" (EVar "at") (EFieldAccess (EVar "c") "chLast"))))) (EApp (EVar "chunksOf") (EVar "src"))) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "own")) () (EApp (EApp (EVar "blankLines") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "<" (EVar "i") (EFieldAccess (EVar "own") "chFirst")) (EBinOp ">" (EVar "i") (EFieldAccess (EVar "own") "chLast"))))) (EVar "src")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseErrorDiagnostic" false) (mem "parseLocatedResult" false))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "diagnosticLoc" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("list") ((mem "dropWhileEnd" false) (mem "indexed" false) (mem "last" false) (mem "reverse" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DTypeSig false "repairLimit" (TyCon "Int"))
(DFunDef false "repairLimit" () (ELit (LInt 12)))
(DTypeSig true "repairedText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repairedText" () (EApp (EVar "repairedWith") (ELam ((PVar "line") (PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "out") (EIf (EApp (EApp (EVar "isSigned") (EVar "chunk")) (EVar "text")) (EApp (EApp (EApp (EVar "stubbed") (ELit (LString "panic \"\""))) (EVar "chunk")) (EVar "text")) (EApp (EApp (EVar "blanked") (EVar "chunk")) (EVar "text")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mended") (EVar "line")) (EVar "chunk")) (EVar "out")) (EVar "text")))))))
(DTypeSig true "namesText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "namesText" () (EApp (EVar "repairedWith") (ELam ((PVar "line") (PVar "chunk") (PVar "text")) (EApp (EApp (EApp (EApp (EVar "mended") (EVar "line")) (EVar "chunk")) (EApp (EApp (EApp (EVar "stubbed") (ELit (LString "()"))) (EVar "chunk")) (EVar "text"))) (EVar "text")))))
(DTypeSig false "repairedWith" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repairedWith" ((PVar "repair") (PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "text")) (EMatch (EApp (EVar "errorLine") (EVar "text")) (arm (PCon "None") () (EVar "text")) (arm (PCon "Some" (PVar "line")) () (EIf (EBinOp "==" (EVar "fuel") (ELit (LInt 0))) (EVar "src") (EMatch (EApp (EApp (EVar "brokenChunk") (EApp (EVar "chunksOf") (EVar "text"))) (EVar "line")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "chunk")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "repair") (EVar "line")) (EVar "chunk")) (EVar "text"))))))))))) (EApp (EApp (EVar "go") (EVar "repairLimit")) (EVar "src"))))
(DTypeSig false "mended" (TyFun (TyCon "Int") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "mended" ((PVar "line") (PVar "chunk") (PVar "otherwise'") (PVar "text")) (EBlock (DoLet false true (PVar "without") (ELam ((PVar "at")) (EApp (EApp (EVar "blankLines") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "at")))) (EFieldAccess (EVar "chunk") "chText")))) (DoLet false true (PVar "parses") (ELam ((PVar "at")) (EBinOp "&&" (EBinOp ">" (EVar "at") (ELit (LInt 0))) (EApp (EVar "isNone") (EApp (EVar "errorLine") (EApp (EVar "without") (EVar "at"))))))) (DoLet false false (PVar "own") (EBinOp "-" (EVar "line") (EFieldAccess (EVar "chunk") "chFirst"))) (DoLet false false (PVar "ends") (EIf (EApp (EVar "isSome") (EApp (EVar "clauseHead") (EVar "chunk"))) (EListLit) (EListLit (EBinOp "-" (EFieldAccess (EVar "chunk") "chLast") (EFieldAccess (EVar "chunk") "chFirst"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "parses")) (EBinOp "++" (EListLit (EVar "own") (EBinOp "-" (EVar "own") (ELit (LInt 1)))) (EVar "ends"))) (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "blankLines") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "+" (EFieldAccess (EVar "chunk") "chFirst") (EVar "at"))))) (EVar "text"))) (arm (PCon "None") () (EVar "otherwise'"))))))
(DTypeSig false "headLine" (TyFun (TyCon "Chunk") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "headLine" ((PVar "chunk")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EFieldAccess (EVar "chunk") "chText"))) (DoLet false false (PVar "above") (EApp (EMethodRef "length") (EApp (EApp (EVar "takeWhile") (EVar "isModifier")) (EVar "rows")))) (DoExpr (ETuple (EVar "above") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "arrayAt") (EVar "above")) (EApp (EVar "arrayFromList") (EVar "rows"))))))))
(DTypeSig false "isSigned" (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSigned" ((PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "name") (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "snd") (EApp (EVar "headLine") (EVar "chunk")))) (EVar "L.head")) (EApp (EVar "optionOr") (ELit (LString ""))))) (DoLet false true (PVar "signs") (ELam ((PVar "line")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " :")))) (EApp (EApp (EVar "optionOr") (EVar "line")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export "))) (EVar "line")))))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EApp (EDictApp "any") (EVar "signs")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")))))))
(DTypeSig false "clauseHead" (TyFun (TyCon "Chunk") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "clauseHead" ((PVar "chunk")) (EBlock (DoLet false false (PVar "head") (EApp (EVar "snd") (EApp (EVar "headLine") (EVar "chunk")))) (DoLet false false (PVar "kept") (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString " ="))) (EBinOp "++" (EVar "head") (ELit (LString " ")))) (arm (PCon "Some" (PTuple (PVar "before") PWild)) () (EVar "before")) (arm (PCon "None") () (EVar "head")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isIdentStart") (EApp (EApp (EVar "S.take") (ELit (LInt 1))) (EVar "kept"))) (EApp (EVar "isNone") (EApp (EVar "errorLine") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kept"))) (ELit (LString " = ()\n")))))) (EApp (EVar "Some") (EVar "kept")) (EVar "None")))))
(DTypeSig false "stubbed" (TyFun (TyCon "String") (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "stubbed" ((PVar "body") (PVar "chunk") (PVar "text")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "fst") (EApp (EVar "headLine") (EVar "chunk")))) (DoLet false false (PVar "blank") (EApp (EApp (EVar "blanked") (EVar "chunk")) (EVar "text"))) (DoExpr (EMatch (EApp (EVar "clauseHead") (EVar "chunk")) (arm (PCon "None") () (EVar "blank")) (arm (PCon "Some" (PVar "head")) () (EBlock (DoLet false true (PVar "put") (ELam ((PTuple (PVar "i") (PVar "line"))) (EIf (EBinOp "==" (EVar "i") (EBinOp "+" (EFieldAccess (EVar "chunk") "chFirst") (EVar "above"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString ""))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "put")) (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "blank"))))))))))))
(DTypeSig false "isIdentStart" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentStart" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString ""))) (EBinOp "==" (EApp (EVar "S.toLower") (EVar "c")) (EVar "c"))) (EBinOp "/=" (EVar "c") (ELit (LString "@")))))
(DTypeSig false "errorLine" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "errorLine" ((PVar "text")) (EMatch (EApp (EVar "parseLocatedResult") (EVar "text")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") PWild PWild PWild) (EApp (EVar "diagnosticLoc") (EApp (EVar "parseErrorDiagnostic") (EVar "e")))) (DoExpr (EApp (EVar "Some") (EBinOp "-" (EVar "line") (ELit (LInt 1)))))))))
(DData Private "Chunk" () ((variant "Chunk" (ConNamed (field "chFirst" (TyCon "Int")) (field "chLast" (TyCon "Int")) (field "chText" (TyCon "String"))))) ())
(DTypeSig false "brokenChunk" (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Chunk")))))
(DFunDef false "brokenChunk" ((PVar "chunks") (PVar "line")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "reverse") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "<=" (EFieldAccess (EVar "c") "chFirst") (EVar "line")))) (EVar "chunks")))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EApp (EVar "isSome") (EApp (EVar "errorLine") (EFieldAccess (EVar "c") "chText"))))) (EVar "above")) (arm (PCon "Some" (PVar "chunk")) () (EApp (EVar "Some") (EVar "chunk"))) (arm (PCon "None") () (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EBinOp "/=" (EApp (EVar "trim") (EFieldAccess (EVar "c") "chText")) (ELit (LString ""))))) (EVar "above")))))))
(DTypeSig false "chunksOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Chunk"))))
(DFunDef false "chunksOf" ((PVar "text")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "done") (PVar "open") (PVar "held")) (PTuple (PVar "i") (PVar "line"))) (EIf (EBinOp "&&" (EApp (EVar "startsChunk") (EVar "line")) (EApp (EVar "not") (EVar "held"))) (ETuple (EApp (EApp (EVar "closed") (EVar "open")) (EVar "done")) (EListLit (ETuple (EVar "i") (EVar "line"))) (EApp (EVar "isModifier") (EVar "line"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "open")) (ETuple (EVar "done") (EListLit) (EVar "False")) (ETuple (EVar "done") (EBinOp "::" (ETuple (EVar "i") (EVar "line")) (EVar "open")) (EBinOp "&&" (EVar "held") (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "startsChunk") (EVar "line")) (EApp (EVar "not") (EApp (EVar "isModifier") (EVar "line")))))))))))) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")))) (DoLet false false (PTuple (PVar "done") (PVar "open") PWild) (EApp (EApp (EApp (EMethodRef "fold") (EVar "step")) (ETuple (EListLit) (EListLit) (EVar "False"))) (EVar "rows"))) (DoExpr (EApp (EVar "reverse") (EApp (EApp (EVar "closed") (EVar "open")) (EVar "done")))))))
(DTypeSig false "closed" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Chunk")) (TyApp (TyCon "List") (TyCon "Chunk")))))
(DFunDef false "closed" ((PVar "open") (PVar "done")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PTuple PWild (PVar "line"))) (EApp (EVar "isBetween") (EVar "line")))) (EApp (EVar "reverse") (EVar "open")))) (DoExpr (EMatch (ETuple (EVar "rows") (EApp (EVar "last") (EVar "rows"))) (arm (PTuple (PCons (PTuple (PVar "first") PWild) PWild) (PCon "Some" (PTuple (PVar "end") PWild))) () (EBinOp "::" (ERecordCreate "Chunk" ((fa "chFirst" (EVar "first")) (fa "chLast" (EVar "end")) (fa "chText" (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "rows"))) (ELit (LString "\n")))))) (EVar "done"))) (arm PWild () (EVar "done"))))))
(DTypeSig false "startsChunk" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsChunk" ((PVar "line")) (EMatch (EApp (EApp (EVar "arrayAt") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "line"))) (arm (PCon "Some" (PVar "c")) () (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "@"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isModifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isModifier" ((PVar "line")) (EBlock (DoLet false false (PVar "word") (EApp (EVar "trim") (EVar "line"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "word") (ELit (LString "export"))) (EBinOp "==" (EVar "word") (ELit (LString "public export")))) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "word"))))))
(DTypeSig false "isBetween" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBetween" ((PVar "line")) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "trim") (EVar "line")) (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "line"))) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "line"))))
(DTypeSig false "blanked" (TyFun (TyCon "Chunk") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "blanked" ((PVar "chunk")) (EApp (EVar "blankLines") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "chunk") "chFirst") (EVar "i")) (EBinOp "<=" (EVar "i") (EFieldAccess (EVar "chunk") "chLast"))))))
(DTypeSig false "blankLines" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "blankLines" ((PVar "isOut") (PVar "text")) (EBlock (DoLet false true (PVar "blank") (ELam ((PTuple (PVar "i") (PVar "line"))) (EIf (EApp (EVar "isOut") (EVar "i")) (EApp (EVar "stringFromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "line")))) (EVar "line")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "blank")) (EApp (EVar "indexed") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text"))))))))
(DTypeSig true "signaturesBut" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "signaturesBut" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src"))) (DoLet false false (PVar "signed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "written") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "row")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EVar "optionOr") (EVar "row")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export "))) (EVar "row")))) (arm (PCons (PVar "name") (PCons (PLit (LString ":")) PWild)) ((GBool (EApp (EVar "startsChunk") (EVar "name")))) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "signed"))) (arm PWild () (ELit LUnit))))) (EVar "rows"))) (DoLet false false (PVar "out") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "chunk")) (EBlock (DoLet false false (PVar "isOwn") (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "chunk") "chFirst") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EBinOp "-" (EVar "line") (ELit (LInt 1))) (EFieldAccess (EVar "chunk") "chLast")))) (DoExpr (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "firstLine") (EFieldAccess (EVar "chunk") "chText"))) (arm (PCons (PVar "name") (PCons (PVar "next") PWild)) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "isOwn")) (EBinOp "/=" (EVar "next") (ELit (LString ":")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "signed")))))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "hmSet") (EVar "i")) (ELit (LString ""))) (EVar "out")))) (ERangeList (EFieldAccess (EVar "chunk") "chFirst") (EFieldAccess (EVar "chunk") "chLast") true))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "written"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "chunk") "chFirst")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = panic \"\"")))) (EVar "out")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))))) (EApp (EVar "chunksOf") (EVar "src")))) (DoLet false true (PVar "row") (ELam ((PTuple (PVar "i") (PVar "text"))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "i")) (EVar "out")) (arm (PCon "None") () (EVar "text")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "stringFromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "stringToChars") (EVar "text"))))) (arm (PCon "Some" (PVar "stub")) () (EVar "stub"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "row")) (EApp (EVar "indexed") (EVar "rows")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EApp (EApp (EApp (EVar "option") (EVar "text")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\n"))) (EVar "text"))))
(DTypeSig true "declarationAlone" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "declarationAlone" ((PVar "line") (PVar "src")) (EBlock (DoLet false false (PVar "at") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "c") "chFirst") (EVar "at")) (EBinOp "<=" (EVar "at") (EFieldAccess (EVar "c") "chLast"))))) (EApp (EVar "chunksOf") (EVar "src"))) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "own")) () (EApp (EApp (EVar "blankLines") (ELam ((PVar "i")) (EBinOp "||" (EBinOp "<" (EVar "i") (EFieldAccess (EVar "own") "chFirst")) (EBinOp ">" (EVar "i") (EFieldAccess (EVar "own") "chLast"))))) (EVar "src")))))))
