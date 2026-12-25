# META
source_lines=218
stages=DESUGAR,MARK
# SOURCE
{- | Reading and writing delimiter-separated text: CSV, and TSV by choosing a
   tab as the delimiter.

   A table is a `List (List String)`: one inner list per row, one `String`
   per field. `parse` and `parseWith` read RFC 4180 quoting: a field may be
   wrapped in double quotes, a doubled quote inside it stands for one quote,
   and a quoted field may contain the delimiter and line breaks. LF and CRLF
   both end a row, and a final line break does not add an empty row. An empty
   line is the row `[]`, and the empty string has no rows.

   `render` and `renderWith` write a table back, quoting a field only when it
   has to be, and ending every row with LF, never CRLF. A row holding a single
   empty field is written as `""`, so that it does not read back as the empty
   row: `parse (render rows)` is `Ok rows` for any table.

   Reading is lenient in the way Python's csv reader is. Whitespace around a
   field is kept. A quote inside an unquoted field is an ordinary character.
   Text after the closing quote of a quoted field joins the field, so a quoted
   "a" followed directly by b reads as the one field "ab". A lone CR is an
   ordinary character, except a CR that ends the input, which ends the
   row as it does in Python. The one error is a quoted field that never
   closes. -}

import core.{Result(..)}
import list.{reverse}
import string.{fromChar, contains, replaceAll, join, concat, stripCR}

-- # Reading

{- | Reads comma-separated text into rows of fields.

   > parse "a,b\r\n1,2\r\n"
   Ok [["a", "b"], ["1", "2"]]
   > parse "name,note\nann,\"hello, world\"\n"
   Ok [["name", "note"], ["ann", "hello, world"]]
   > parse "a,\"b"
   Err "line 1: unterminated quoted field" -}
export
parse : String -> Result String (List (List String))
parse = parseWith ','

{- | Reads delimiter-separated text with the given delimiter, with the same
   quoting rules as `parse`. A tab reads TSV.

   The delimiter may not be a double quote, LF or CR: those give an `Err`.
   An unterminated quote gives `Err "line N: unterminated quoted field"`,
   where `N` is the 1-based line holding that field's opening quote.

   > parseWith '\t' "a\tb\n\"x\ty\"\tz\n"
   Ok [["a", "b"], ["x\ty", "z"]] -}
export
parseWith : Char -> String -> Result String (List (List String))
parseWith d text = map (map snd) (rowsAt d text)

{- | Reads delimiter-separated text as `parseWith` does, pairing each row with
   the 1-based line it starts on, so a later check can name where a row is.
   A quoted field that holds line breaks moves the rows after it further
   down, and an empty line keeps its number.

   > parseWithLines ',' "a,b\n\"x\ny\",z\n\nc\n"
   Ok [(1, ["a", "b"]), (2, ["x\ny", "z"]), (4, []), (5, ["c"])] -}
export
parseWithLines : Char -> String -> Result String (List (Int, List String))
parseWithLines d text = map (numberRows text) (rowsAt d text)

rowsAt : Char -> String -> Result String (List (Int, List String))
rowsAt d text
  | d == '"' = Err "delimiter cannot be a double quote"
  | d == '\n' = Err "delimiter cannot be a line feed"
  | d == '\r' = Err "delimiter cannot be a carriage return"
  | otherwise = readRows (fromChar d) text

-- Each row's starting byte offset turned into its line: the offsets rise, so
-- one count of LFs carried from row to row covers the text once.
numberRows : String -> List (Int, List String) -> List (Int, List String)
numberRows text rows = go 0 1 rows
  where
    go _ _ [] = []
    go from line ((at, fs) :: rest) =
      let here = line + lfsBetween text from at
      (here, fs) :: go at here rest

-- The number of LFs in the bytes of `text` from `from` up to `to`.
lfsBetween : String -> Int -> Int -> Int
lfsBetween text from to = count from 0
  where
    count i k =
      let j = stringFindBytesFrom "\n" text i
      if j < 0 || j >= to then k else count (j + 1) (k + 1)

-- What reading one row gives: its fields in order, the offset where the next
-- row starts and the two search answers to carry on with (see `readRows`), or
-- the offset of the quote that opens a field which never closes.
data RowRead = RowDone (List String) Int Int Int | RowOpen Int

-- One pass over the text by byte offset. Every position is on a character
-- boundary: it is 0, just past a one-byte LF or quote, or just past a
-- delimiter found by a byte search, and the delimiter is valid UTF-8. The
-- searches for the delimiter and for LF remember their last answer (`dlAt`,
-- `lfAt`, the text length when there is none), so each runs over the text
-- once however many fields lie before the next hit.
--
-- `rowsFrom` reads the rows from a byte offset, newest first, and returns them
-- unreversed so that the reversal runs once this loop has returned. An LF, or a
-- CR that ends a line, where a row starts is the empty row; the end of the text
-- ends the table. `readRow` reads the fields of one row, `fs` holding those so
-- far, newest first; past the end of the text is the empty field after a final
-- delimiter. `quotedBody` reads inside a quoted field opened at `open`, from
-- `s` on, with `acc` holding the pieces of its body so far, newest first, each
-- ending where a doubled quote gave one quote. `afterQuote` starts past the
-- closing quote at `t - 1`: whatever follows up to the next delimiter or the
-- end of the line joins the field, quotes and all, and a CR that ends the line
-- is dropped.
--
-- `rowsFrom` is the only loop that goes deeper with the number of rows: the
-- loops over the fields of a row hand the row back, so the tree-walking
-- evaluator, which has no tail calls, spends one call frame per row and not
-- one per field.
--
-- The line number an error reports is not tracked while reading: only the last
-- quote that opened can be unterminated, and its line is one more than the
-- number of LFs before it, which `lineOf` counts.
readRows : String -> String -> Result String (List (Int, List String))
readRows dl text = map reverse (rowsFrom 0 (0 - 1) (0 - 1) [])
  where
    n = stringByteLength text
    dlLen = stringByteLength dl
    codeAt i = stringCodepointAtByte text i / 8
    piece a b = if a >= b then "" else stringSliceBytes a b text
    nextAt needle from =
      let i = stringFindBytesFrom needle text from
      if i < 0 then n else i
    lineOf open = countLf open 0 1
    countLf open from k =
      let i = stringFindBytesFrom "\n" text from
      if i < 0 || i >= open then k else countLf open (i + 1) (k + 1)
    rowsFrom pos dlAt lfAt rows
      | pos >= n = Ok rows
      | otherwise =
        let c = codeAt pos
        if c == 10 then
          rowsFrom (pos + 1) dlAt lfAt ((pos, []) :: rows)
        else if c == 13 && (pos + 1 >= n || codeAt (pos + 1) == 10) then
          rowsFrom (min n (pos + 2)) dlAt lfAt ((pos, []) :: rows)
        else match readRow pos [] dlAt lfAt
          RowDone fs next d l => rowsFrom next d l ((pos, fs) :: rows)
          RowOpen at => Err "line \{lineOf at}: unterminated quoted field"
    readRow pos fs dlAt lfAt
      | pos >= n = RowDone (reverse ("" :: fs)) n dlAt lfAt
      | codeAt pos == 34 = quotedBody pos (pos + 1) [] fs dlAt lfAt
      | otherwise =
        let d = if dlAt < pos then nextAt dl pos else dlAt
        let l = if lfAt < pos then nextAt "\n" pos else lfAt
        if d < l then
          readRow (d + dlLen) (piece pos d :: fs) d l
        else
          RowDone (reverse (stripCR (piece pos l) :: fs)) (min n (l + 1)) d l
    quotedBody open s acc fs dlAt lfAt =
      let q = stringFindBytesFrom "\"" text s
      if q < 0 then
        RowOpen open
      else if q + 1 < n && codeAt (q + 1) == 34 then
        quotedBody open (q + 2) (piece s (q + 1) :: acc) fs dlAt lfAt
      else
        afterQuote (piece s q) acc (q + 1) fs dlAt lfAt
    afterQuote body acc t fs dlAt lfAt =
      let d = if dlAt < t then nextAt dl t else dlAt
      let l = if lfAt < t then nextAt "\n" t else lfAt
      let lineEnds = l <= d
      let e = if lineEnds then l else d
      let after = if e == t then "" else piece t e
      let tail = if lineEnds then stripCR after else after
      let value = match acc
        [] => if tail == "" then body else body ++ tail
        _ => concat (reverse (tail :: body :: acc))
      if lineEnds then
        RowDone (reverse (value :: fs)) (min n (l + 1)) d l
      else
        readRow (d + dlLen) (value :: fs) d l

-- # Writing

{- | Writes rows as comma-separated text, one LF-terminated line per row.

   A field is quoted when it contains a comma, a double quote, CR or LF, and
   its inner quotes are doubled. Every row ends in LF, not CRLF, so that the
   output compares cleanly with Unix tools. A row with one empty field is
   written as `""`, because an empty line reads back as the empty row.

   > render [["a", "b"], ["x,y", "say \"hi\""]]
   "a,b\n\"x,y\",\"say \"\"hi\"\"\"\n"
   > render [[""], []]
   "\"\"\n\n" -}
export
render : List (List String) -> String
render = renderWith ','

{- | Writes rows with the given delimiter. A tab writes TSV.

   A double quote, LF or CR as the delimiter gives output that does not read
   back; this is unspecified.

   > renderWith '\t' [["a", "b c"], ["x\ty", "z"]]
   "a\tb c\n\"x\ty\"\tz\n" -}
export
renderWith : Char -> List (List String) -> String
renderWith d rows = concat (map (renderRow (fromChar d)) rows)

renderRow : String -> List String -> String
renderRow _ [""] = "\"\"\n"
renderRow dl row = join dl (map (quoteField dl) row) ++ "\n"

quoteField : String -> String -> String
quoteField dl f =
  if contains dl f || contains "\"" f || contains "\r" f || contains "\n" f then
    "\"" ++ replaceAll "\"" "\"\"" f ++ "\""
  else
    f
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromChar" false) (mem "contains" false) (mem "replaceAll" false) (mem "join" false) (mem "concat" false) (mem "stripCR" false))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "parse" () (EApp (EVar "parseWith") (ELit (LChar ","))))
(DTypeSig true "parseWith" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "parseWith" ((PVar "d") (PVar "text")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "snd"))) (EApp (EApp (EVar "rowsAt") (EVar "d")) (EVar "text"))))
(DTypeSig true "parseWithLines" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "parseWithLines" ((PVar "d") (PVar "text")) (EApp (EApp (EVar "map") (EApp (EVar "numberRows") (EVar "text"))) (EApp (EApp (EVar "rowsAt") (EVar "d")) (EVar "text"))))
(DTypeSig false "rowsAt" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rowsAt" ((PVar "d") (PVar "text")) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\""))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a double quote"))) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\n"))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a line feed"))) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\r"))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a carriage return"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "readRows") (EApp (EVar "fromChar") (EVar "d"))) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "numberRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "numberRows" ((PVar "text") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "from") (PVar "line") (PCons (PTuple (PVar "at") (PVar "fs")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EBinOp "+" (EVar "line") (EApp (EApp (EApp (EVar "lfsBetween") (EVar "text")) (EVar "from")) (EVar "at")))) (DoExpr (EBinOp "::" (ETuple (EVar "here") (EVar "fs")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "here")) (EVar "rest")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "rows"))))
(DTypeSig false "lfsBetween" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lfsBetween" ((PVar "text") (PVar "from") (PVar "to")) (ELetGroup ((lgb "count" (clause ((PVar "i") (PVar "k")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EVar "to"))) (EVar "k") (EApp (EApp (EVar "count") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "count") (EVar "from")) (ELit (LInt 0)))))
(DData Private "RowRead" () ((variant "RowDone" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "RowOpen" (ConPos (TyCon "Int")))) ())
(DTypeSig false "readRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "readRows" ((PVar "dl") (PVar "text")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "text")))) (lgb "dlLen" (clause () (EApp (EVar "stringByteLength") (EVar "dl")))) (lgb "codeAt" (clause ((PVar "i")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "i")) (ELit (LInt 8))))) (lgb "piece" (clause ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "text"))))) (lgb "nextAt" (clause ((PVar "needle") (PVar "from")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "needle")) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "n") (EVar "i")))))) (lgb "lineOf" (clause ((PVar "open")) (EApp (EApp (EApp (EVar "countLf") (EVar "open")) (ELit (LInt 0))) (ELit (LInt 1))))) (lgb "countLf" (clause ((PVar "open") (PVar "from") (PVar "k")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EVar "open"))) (EVar "k") (EApp (EApp (EApp (EVar "countLf") (EVar "open")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (lgb "rowsFrom" (clause ((PVar "pos") (PVar "dlAt") (PVar "lfAt") (PVar "rows")) (EIf (EBinOp ">=" (EVar "pos") (EVar "n")) (EApp (EVar "Ok") (EVar "rows")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EVar "codeAt") (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "dlAt")) (EVar "lfAt")) (EBinOp "::" (ETuple (EVar "pos") (EListLit)) (EVar "rows"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 13))) (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EVar "codeAt") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 10))))) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "dlAt")) (EVar "lfAt")) (EBinOp "::" (ETuple (EVar "pos") (EListLit)) (EVar "rows"))) (EMatch (EApp (EApp (EApp (EApp (EVar "readRow") (EVar "pos")) (EListLit)) (EVar "dlAt")) (EVar "lfAt")) (arm (PCon "RowDone" (PVar "fs") (PVar "next") (PVar "d") (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EVar "next")) (EVar "d")) (EVar "l")) (EBinOp "::" (ETuple (EVar "pos") (EVar "fs")) (EVar "rows")))) (arm (PCon "RowOpen" (PVar "at")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "lineOf") (EVar "at")))) (ELit (LString ": unterminated quoted field")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "readRow" (clause ((PVar "pos") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EIf (EBinOp ">=" (EVar "pos") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (ELit (LString "")) (EVar "fs")))) (EVar "n")) (EVar "dlAt")) (EVar "lfAt")) (EIf (EBinOp "==" (EApp (EVar "codeAt") (EVar "pos")) (ELit (LInt 34))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "quotedBody") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EListLit)) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "d") (EIf (EBinOp "<" (EVar "dlAt") (EVar "pos")) (EApp (EApp (EVar "nextAt") (EVar "dl")) (EVar "pos")) (EVar "dlAt"))) (DoLet false false (PVar "l") (EIf (EBinOp "<" (EVar "lfAt") (EVar "pos")) (EApp (EApp (EVar "nextAt") (ELit (LString "\n"))) (EVar "pos")) (EVar "lfAt"))) (DoExpr (EIf (EBinOp "<" (EVar "d") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readRow") (EBinOp "+" (EVar "d") (EVar "dlLen"))) (EBinOp "::" (EApp (EApp (EVar "piece") (EVar "pos")) (EVar "d")) (EVar "fs"))) (EVar "d")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EVar "piece") (EVar "pos")) (EVar "l"))) (EVar "fs")))) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "l") (ELit (LInt 1))))) (EVar "d")) (EVar "l"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "quotedBody" (clause ((PVar "open") (PVar "s") (PVar "acc") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\""))) (EVar "text")) (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "q") (ELit (LInt 0))) (EApp (EVar "RowOpen") (EVar "open")) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EVar "codeAt") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (ELit (LInt 34)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "quotedBody") (EVar "open")) (EBinOp "+" (EVar "q") (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EVar "piece") (EVar "s")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "acc"))) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "afterQuote") (EApp (EApp (EVar "piece") (EVar "s")) (EVar "q"))) (EVar "acc")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")))))))) (lgb "afterQuote" (clause ((PVar "body") (PVar "acc") (PVar "t") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EBlock (DoLet false false (PVar "d") (EIf (EBinOp "<" (EVar "dlAt") (EVar "t")) (EApp (EApp (EVar "nextAt") (EVar "dl")) (EVar "t")) (EVar "dlAt"))) (DoLet false false (PVar "l") (EIf (EBinOp "<" (EVar "lfAt") (EVar "t")) (EApp (EApp (EVar "nextAt") (ELit (LString "\n"))) (EVar "t")) (EVar "lfAt"))) (DoLet false false (PVar "lineEnds") (EBinOp "<=" (EVar "l") (EVar "d"))) (DoLet false false (PVar "e") (EIf (EVar "lineEnds") (EVar "l") (EVar "d"))) (DoLet false false (PVar "after") (EIf (EBinOp "==" (EVar "e") (EVar "t")) (ELit (LString "")) (EApp (EApp (EVar "piece") (EVar "t")) (EVar "e")))) (DoLet false false (PVar "tail") (EIf (EVar "lineEnds") (EApp (EVar "stripCR") (EVar "after")) (EVar "after"))) (DoLet false false (PVar "value") (EMatch (EVar "acc") (arm (PList) () (EIf (EBinOp "==" (EVar "tail") (ELit (LString ""))) (EVar "body") (EBinOp "++" (EVar "body") (EVar "tail")))) (arm PWild () (EApp (EVar "concat") (EApp (EVar "reverse") (EBinOp "::" (EVar "tail") (EBinOp "::" (EVar "body") (EVar "acc")))))))) (DoExpr (EIf (EVar "lineEnds") (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (EVar "value") (EVar "fs")))) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "l") (ELit (LInt 1))))) (EVar "d")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readRow") (EBinOp "+" (EVar "d") (EVar "dlLen"))) (EBinOp "::" (EVar "value") (EVar "fs"))) (EVar "d")) (EVar "l")))))))) (EApp (EApp (EVar "map") (EVar "reverse")) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit)))))
(DTypeSig true "render" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "render" () (EApp (EVar "renderWith") (ELit (LChar ","))))
(DTypeSig true "renderWith" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "renderWith" ((PVar "d") (PVar "rows")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (EApp (EVar "renderRow") (EApp (EVar "fromChar") (EVar "d")))) (EVar "rows"))))
(DTypeSig false "renderRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderRow" (PWild (PList (PLit (LString "")))) (ELit (LString "\"\"\n")))
(DFunDef false "renderRow" ((PVar "dl") (PVar "row")) (EBinOp "++" (EApp (EApp (EVar "join") (EVar "dl")) (EApp (EApp (EVar "map") (EApp (EVar "quoteField") (EVar "dl"))) (EVar "row"))) (ELit (LString "\n"))))
(DTypeSig false "quoteField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "quoteField" ((PVar "dl") (PVar "f")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "dl")) (EVar "f")) (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "f"))) (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "f"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "f"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\""))) (ELit (LString "\"\""))) (EVar "f"))) (ELit (LString "\""))) (EVar "f")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "fromChar" false) (mem "contains" false) (mem "replaceAll" false) (mem "join" false) (mem "concat" false) (mem "stripCR" false))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "parse" () (EApp (EVar "parseWith") (ELit (LChar ","))))
(DTypeSig true "parseWith" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "parseWith" ((PVar "d") (PVar "text")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "snd"))) (EApp (EApp (EVar "rowsAt") (EVar "d")) (EVar "text"))))
(DTypeSig true "parseWithLines" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "parseWithLines" ((PVar "d") (PVar "text")) (EApp (EApp (EMethodRef "map") (EApp (EVar "numberRows") (EVar "text"))) (EApp (EApp (EVar "rowsAt") (EVar "d")) (EVar "text"))))
(DTypeSig false "rowsAt" (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rowsAt" ((PVar "d") (PVar "text")) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\""))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a double quote"))) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\n"))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a line feed"))) (EIf (EBinOp "==" (EVar "d") (ELit (LChar "\r"))) (EApp (EVar "Err") (ELit (LString "delimiter cannot be a carriage return"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "readRows") (EApp (EVar "fromChar") (EVar "d"))) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "numberRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "numberRows" ((PVar "text") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (EListLit)) (clause ((PVar "from") (PVar "line") (PCons (PTuple (PVar "at") (PVar "fs")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EBinOp "+" (EVar "line") (EApp (EApp (EApp (EVar "lfsBetween") (EVar "text")) (EVar "from")) (EVar "at")))) (DoExpr (EBinOp "::" (ETuple (EVar "here") (EVar "fs")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "here")) (EVar "rest")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "rows"))))
(DTypeSig false "lfsBetween" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lfsBetween" ((PVar "text") (PVar "from") (PVar "to")) (ELetGroup ((lgb "count" (clause ((PVar "i") (PVar "k")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "i"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EVar "to"))) (EVar "k") (EApp (EApp (EDictApp "count") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EApp (EDictApp "count") (EVar "from")) (ELit (LInt 0)))))
(DData Private "RowRead" () ((variant "RowDone" (ConPos (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "RowOpen" (ConPos (TyCon "Int")))) ())
(DTypeSig false "readRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "readRows" ((PVar "dl") (PVar "text")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "text")))) (lgb "dlLen" (clause () (EApp (EVar "stringByteLength") (EVar "dl")))) (lgb "codeAt" (clause ((PVar "i")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "text")) (EVar "i")) (ELit (LInt 8))))) (lgb "piece" (clause ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (ELit (LString "")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "text"))))) (lgb "nextAt" (clause ((PVar "needle") (PVar "from")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "needle")) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "n") (EVar "i")))))) (lgb "lineOf" (clause ((PVar "open")) (EApp (EApp (EApp (EVar "countLf") (EVar "open")) (ELit (LInt 0))) (ELit (LInt 1))))) (lgb "countLf" (clause ((PVar "open") (PVar "from") (PVar "k")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "text")) (EVar "from"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EVar "open"))) (EVar "k") (EApp (EApp (EApp (EVar "countLf") (EVar "open")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))) (lgb "rowsFrom" (clause ((PVar "pos") (PVar "dlAt") (PVar "lfAt") (PVar "rows")) (EIf (EBinOp ">=" (EVar "pos") (EVar "n")) (EApp (EVar "Ok") (EVar "rows")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EVar "codeAt") (EVar "pos"))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EVar "dlAt")) (EVar "lfAt")) (EBinOp "::" (ETuple (EVar "pos") (EListLit)) (EVar "rows"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LInt 13))) (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "pos") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EVar "codeAt") (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (ELit (LInt 10))))) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "dlAt")) (EVar "lfAt")) (EBinOp "::" (ETuple (EVar "pos") (EListLit)) (EVar "rows"))) (EMatch (EApp (EApp (EApp (EApp (EVar "readRow") (EVar "pos")) (EListLit)) (EVar "dlAt")) (EVar "lfAt")) (arm (PCon "RowDone" (PVar "fs") (PVar "next") (PVar "d") (PVar "l")) () (EApp (EApp (EApp (EApp (EVar "rowsFrom") (EVar "next")) (EVar "d")) (EVar "l")) (EBinOp "::" (ETuple (EVar "pos") (EVar "fs")) (EVar "rows")))) (arm (PCon "RowOpen" (PVar "at")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "lineOf") (EVar "at")))) (ELit (LString ": unterminated quoted field")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "readRow" (clause ((PVar "pos") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EIf (EBinOp ">=" (EVar "pos") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (ELit (LString "")) (EVar "fs")))) (EVar "n")) (EVar "dlAt")) (EVar "lfAt")) (EIf (EBinOp "==" (EApp (EVar "codeAt") (EVar "pos")) (ELit (LInt 34))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "quotedBody") (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))) (EListLit)) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "d") (EIf (EBinOp "<" (EVar "dlAt") (EVar "pos")) (EApp (EApp (EVar "nextAt") (EVar "dl")) (EVar "pos")) (EVar "dlAt"))) (DoLet false false (PVar "l") (EIf (EBinOp "<" (EVar "lfAt") (EVar "pos")) (EApp (EApp (EVar "nextAt") (ELit (LString "\n"))) (EVar "pos")) (EVar "lfAt"))) (DoExpr (EIf (EBinOp "<" (EVar "d") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readRow") (EBinOp "+" (EVar "d") (EVar "dlLen"))) (EBinOp "::" (EApp (EApp (EVar "piece") (EVar "pos")) (EVar "d")) (EVar "fs"))) (EVar "d")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EVar "piece") (EVar "pos")) (EVar "l"))) (EVar "fs")))) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "l") (ELit (LInt 1))))) (EVar "d")) (EVar "l"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "quotedBody" (clause ((PVar "open") (PVar "s") (PVar "acc") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\""))) (EVar "text")) (EVar "s"))) (DoExpr (EIf (EBinOp "<" (EVar "q") (ELit (LInt 0))) (EApp (EVar "RowOpen") (EVar "open")) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "q") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EVar "codeAt") (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (ELit (LInt 34)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "quotedBody") (EVar "open")) (EBinOp "+" (EVar "q") (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EVar "piece") (EVar "s")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "acc"))) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "afterQuote") (EApp (EApp (EVar "piece") (EVar "s")) (EVar "q"))) (EVar "acc")) (EBinOp "+" (EVar "q") (ELit (LInt 1)))) (EVar "fs")) (EVar "dlAt")) (EVar "lfAt")))))))) (lgb "afterQuote" (clause ((PVar "body") (PVar "acc") (PVar "t") (PVar "fs") (PVar "dlAt") (PVar "lfAt")) (EBlock (DoLet false false (PVar "d") (EIf (EBinOp "<" (EVar "dlAt") (EVar "t")) (EApp (EApp (EVar "nextAt") (EVar "dl")) (EVar "t")) (EVar "dlAt"))) (DoLet false false (PVar "l") (EIf (EBinOp "<" (EVar "lfAt") (EVar "t")) (EApp (EApp (EVar "nextAt") (ELit (LString "\n"))) (EVar "t")) (EVar "lfAt"))) (DoLet false false (PVar "lineEnds") (EBinOp "<=" (EVar "l") (EVar "d"))) (DoLet false false (PVar "e") (EIf (EVar "lineEnds") (EVar "l") (EVar "d"))) (DoLet false false (PVar "after") (EIf (EBinOp "==" (EVar "e") (EVar "t")) (ELit (LString "")) (EApp (EApp (EVar "piece") (EVar "t")) (EVar "e")))) (DoLet false false (PVar "tail") (EIf (EVar "lineEnds") (EApp (EVar "stripCR") (EVar "after")) (EVar "after"))) (DoLet false false (PVar "value") (EMatch (EVar "acc") (arm (PList) () (EIf (EBinOp "==" (EVar "tail") (ELit (LString ""))) (EVar "body") (EBinOp "++" (EVar "body") (EVar "tail")))) (arm PWild () (EApp (EVar "concat") (EApp (EVar "reverse") (EBinOp "::" (EVar "tail") (EBinOp "::" (EVar "body") (EVar "acc")))))))) (DoExpr (EIf (EVar "lineEnds") (EApp (EApp (EApp (EApp (EVar "RowDone") (EApp (EVar "reverse") (EBinOp "::" (EVar "value") (EVar "fs")))) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "l") (ELit (LInt 1))))) (EVar "d")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "readRow") (EBinOp "+" (EVar "d") (EVar "dlLen"))) (EBinOp "::" (EVar "value") (EVar "fs"))) (EVar "d")) (EVar "l")))))))) (EApp (EApp (EMethodRef "map") (EVar "reverse")) (EApp (EApp (EApp (EApp (EVar "rowsFrom") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit)))))
(DTypeSig true "render" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String")))
(DFunDef false "render" () (EApp (EVar "renderWith") (ELit (LChar ","))))
(DTypeSig true "renderWith" (TyFun (TyCon "Char") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "renderWith" ((PVar "d") (PVar "rows")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (EApp (EVar "renderRow") (EApp (EVar "fromChar") (EVar "d")))) (EVar "rows"))))
(DTypeSig false "renderRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "renderRow" (PWild (PList (PLit (LString "")))) (ELit (LString "\"\"\n")))
(DFunDef false "renderRow" ((PVar "dl") (PVar "row")) (EBinOp "++" (EApp (EApp (EVar "join") (EVar "dl")) (EApp (EApp (EMethodRef "map") (EApp (EVar "quoteField") (EVar "dl"))) (EVar "row"))) (ELit (LString "\n"))))
(DTypeSig false "quoteField" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "quoteField" ((PVar "dl") (PVar "f")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "dl")) (EVar "f")) (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "f"))) (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "f"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "f"))) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\""))) (ELit (LString "\"\""))) (EVar "f"))) (ELit (LString "\""))) (EVar "f")))
