# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/text_edits.mdk — edits of one file, bound to the text they were
-- computed from.  Nothing here writes: a caller hands the edits on with the digest of
-- that text, and whoever applies them checks it first.

import frontend.ast.{Loc(..)}
import frontend.syntax_source.{SourceSpan(..)}
import diff.{Edit(..), editScript}
import list.{groupBy, mapWithIndex, sortOn}
import string.{contains, indexOf, split}
import support.content_digest.{sha256Hex}
import support.source_index.{
  SourceIndex, indexSource, offsetToSourcePosition, sourcePositionToOffset
}
import tools.source_edits.{EditError(..), SourceEdit(..), applySourceEdits}
import tools.source_snapshot.{makeSnapshot, snapshotId}

-- One replacement.  [teFrom] and [teTo] count codepoints of the text before the edit,
-- and [teAt] is the same span as a place.
public export data TextEdit = TextEdit {
  teFrom : Int,
  teTo : Int,
  teAt : Loc,
  teOld : String,
  teNew : String,
}

-- [feEdits] are in source order and do not overlap.
public export data FileEdit = FileEdit {
  fePath : String,
  feDigest : String,
  feBefore : String,
  feAfter : String,
  feEdits : List TextEdit,
}

-- The precondition of an edit: the SHA-256 of the file's bytes, in hexadecimal.
export
textDigest : String -> String
textDigest = sha256Hex

-- The edits `(from, to, replacement)` of the file [path] holding [text].
export
editFile : String ->
  String ->
  List (Int, Int, String) ->
  Result EditError FileEdit
editFile path text parts =
  let snapshot = makeSnapshot path None 0 text
  let index = indexSource text
  let edits = map (textEdit index text) (sortOn ((a, b, _) => (a, b)) parts)
  let sources =
    map
      (e =>
        SourceEdit
          (snapshotId snapshot)
          (SourceSpan e.teFrom e.teTo)
          e.teOld
          e.teNew)
      edits
  do
    after <- applySourceEdits snapshot sources
    Ok FileEdit {
      fePath = path,
      feDigest = textDigest text,
      feBefore = text,
      feAfter = after,
      feEdits = edits,
    }

textEdit : SourceIndex -> String -> (Int, Int, String) -> TextEdit
textEdit index text (from, to, replacement) =
  let (sl, sc) = optionOr (0, 0) (offsetToSourcePosition index from)
  let (el, ec) = optionOr (0, 0) (offsetToSourcePosition index to)
  let inside = 0 <= from && from <= to && to <= stringLength text
  TextEdit {
    teFrom = from,
    teTo = to,
    teAt = Loc "" sl sc el ec,
    teOld = if inside then stringSlice from to text else "",
    teNew = replacement,
  }

-- Where a span of the text before [edit] is after it.  A span the edits cut into has no
-- such place; one that holds whole edits keeps its ends.
export
movedLoc : FileEdit -> Loc -> Option Loc
movedLoc edit =
  let before = indexSource edit.feBefore
  let after = indexSource edit.feAfter
  let place offset = offsetToSourcePosition after offset
  (Loc file sl sc el ec) => do
    from <- sourcePositionToOffset before sl sc
    to <- sourcePositionToOffset before el ec
    if any (cuts from to) edit.feEdits then
      None
    else do
      (l1, c1) <- place (from + shiftOf (e => e.teTo <= from) edit.feEdits)
      (l2, c2) <- place
        (to + shiftOf (e => e.teTo <= from || e.teFrom < to) edit.feEdits)
      Some (Loc file l1 c1 l2 c2)

-- Where a span of the text before [edit] may be after it when each edit writes another
-- name over a whole name: a span that ends at such a name still does.  An edit that is
-- the span itself may write the name with a label beside it (`x = px`), and then the span
-- may be either word.
export
renamedLocs : FileEdit -> Loc -> List Loc
renamedLocs edit =
  let before = indexSource edit.feBefore
  let after = indexSource edit.feAfter
  let placed (from, to) = do
    (l1, c1) <- offsetToSourcePosition after from
    (l2, c2) <- offsetToSourcePosition after to
    Some (Loc "" l1 c1 l2 c2)
  let spans from to =
    let start = from + shiftOf (e => e.teTo <= from) edit.feEdits
    let end = to + shiftOf (e => e.teFrom < to) edit.feEdits
    match find (e => e.teFrom == from && e.teTo == to) edit.feEdits
      Some e if contains " = " e.teNew =>
        let label = optionOr 0 (indexOf " = " e.teNew)
        [(start, end), (start, start + label), (start + label + 3, end)]
      _ => [(start, end)]
  (Loc _ sl sc el ec) => optionOr [] (do
    from <- sourcePositionToOffset before sl sc
    to <- sourcePositionToOffset before el ec
    Some (filterMap placed (spans from to)))

-- Whether an edit changes text at the span's own ends, or is where an empty span is.
cuts : Int -> Int -> TextEdit -> Bool
cuts from to e =
  let apart =
    e.teTo <= from && not (from == to && e.teTo == from) || e.teFrom >= to
  let within = from < e.teFrom && e.teTo < to
  not apart && not within

shiftOf : (TextEdit -> Bool) -> List TextEdit -> Int
shiftOf counts edits =
  sum
    (map
      (e => stringLength e.teNew - (e.teTo - e.teFrom))
      (filter counts edits))

-- The line replacements that turn [before] into [after], as `editFile` takes them.
export
lineEdits : String -> String -> List (Int, Int, String)
lineEdits before after =
  editScript (linesWithEnds before) (linesWithEnds after)
    |> groupBy (a b => isKept a == isKept b)
    |> hunksFrom 0

isKept : Edit a -> Bool
isKept (Keep _) = True
isKept _ = False

hunksFrom : Int -> List (List (Edit String)) -> List (Int, Int, String)
hunksFrom _ [] = []
hunksFrom at (group :: rest) =
  let end = at + sum (map lengthBefore group)
  if all isKept group then
    hunksFrom end rest
  else
    (at, end, stringConcat (filterMap insertedLine group)) :: hunksFrom end rest

lengthBefore : Edit String -> Int
lengthBefore (Keep line) = stringLength line
lengthBefore (Delete line) = stringLength line
lengthBefore (Insert _) = 0

insertedLine : Edit String -> Option String
insertedLine (Insert line) = Some line
insertedLine _ = None

-- The lines of a text, each with its own line feed, so that they join to the text.
-- lint-disable-next-line rule-stdlib-reimpl
linesWithEnds : String -> List String
linesWithEnds text = match split "\n" text
  [] => []
  rows =>
    let size = length rows
    filter
      (/= "")
      (mapWithIndex (i row => if i + 1 < size then "\{row}\n" else row) rows)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "mapWithIndex" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "split" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "EditError" true) (mem "SourceEdit" true) (mem "applySourceEdits" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "makeSnapshot" false) (mem "snapshotId" false))))
(DData Public "TextEdit" () ((variant "TextEdit" (ConNamed (field "teFrom" (TyCon "Int")) (field "teTo" (TyCon "Int")) (field "teAt" (TyCon "Loc")) (field "teOld" (TyCon "String")) (field "teNew" (TyCon "String"))))) ())
(DData Public "FileEdit" () ((variant "FileEdit" (ConNamed (field "fePath" (TyCon "String")) (field "feDigest" (TyCon "String")) (field "feBefore" (TyCon "String")) (field "feAfter" (TyCon "String")) (field "feEdits" (TyApp (TyCon "List") (TyCon "TextEdit")))))) ())
(DTypeSig true "textDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textDigest" () (EVar "sha256Hex"))
(DTypeSig true "editFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "EditError")) (TyCon "FileEdit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "text") (PVar "parts")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "path")) (EVar "None")) (ELit (LInt 0))) (EVar "text"))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "edits") (EApp (EApp (EVar "map") (EApp (EApp (EVar "textEdit") (EVar "index")) (EVar "text"))) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "a") (PVar "b") PWild)) (ETuple (EVar "a") (EVar "b")))) (EVar "parts")))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "SourceEdit") (EApp (EVar "snapshotId") (EVar "snapshot"))) (EApp (EApp (EVar "SourceSpan") (EFieldAccess (EVar "e") "teFrom")) (EFieldAccess (EVar "e") "teTo"))) (EFieldAccess (EVar "e") "teOld")) (EFieldAccess (EVar "e") "teNew")))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "applySourceEdits") (EVar "snapshot")) (EVar "sources"))) (ELam ((PVar "after")) (EApp (EVar "Ok") (ERecordCreate "FileEdit" ((fa "fePath" (EVar "path")) (fa "feDigest" (EApp (EVar "textDigest") (EVar "text"))) (fa "feBefore" (EVar "text")) (fa "feAfter" (EVar "after")) (fa "feEdits" (EVar "edits"))))))))))
(DTypeSig false "textEdit" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "TextEdit")))))
(DFunDef false "textEdit" ((PVar "index") (PVar "text") (PTuple (PVar "from") (PVar "to") (PVar "replacement"))) (EBlock (DoLet false false (PTuple (PVar "sl") (PVar "sc")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "from")))) (DoLet false false (PTuple (PVar "el") (PVar "ec")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "to")))) (DoLet false false (PVar "inside") (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (ELit (LInt 0)) (EVar "from")) (EBinOp "<=" (EVar "from") (EVar "to"))) (EBinOp "<=" (EVar "to") (EApp (EVar "stringLength") (EVar "text"))))) (DoExpr (ERecordCreate "TextEdit" ((fa "teFrom" (EVar "from")) (fa "teTo" (EVar "to")) (fa "teAt" (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))) (fa "teOld" (EIf (EVar "inside") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "text")) (ELit (LString "")))) (fa "teNew" (EVar "replacement")))))))
(DTypeSig true "movedLoc" (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "movedLoc" ((PVar "edit")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoLet false false (PVar "after") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feAfter"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "offset")))) (DoExpr (ELam ((PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EIf (EApp (EApp (EVar "any") (EApp (EApp (EVar "cuts") (EVar "from")) (EVar "to"))) (EFieldAccess (EVar "edit") "feEdits")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "place") (EBinOp "+" (EVar "from") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")))) (EFieldAccess (EVar "edit") "feEdits"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l1") (PVar "c1")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "place") (EBinOp "+" (EVar "to") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")) (EBinOp "<" (EFieldAccess (EVar "e") "teFrom") (EVar "to"))))) (EFieldAccess (EVar "edit") "feEdits"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l2") (PVar "c2")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "l1")) (EVar "c1")) (EVar "l2")) (EVar "c2"))))))))))))))))))))
(DTypeSig true "renamedLocs" (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))))
(DFunDef false "renamedLocs" ((PVar "edit")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoLet false false (PVar "after") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feAfter"))) (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l1") (PVar "c1")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l2") (PVar "c2")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "l1")) (EVar "c1")) (EVar "l2")) (EVar "c2"))))))))))))) (DoLet false true (PVar "spans") (ELam ((PVar "from")) (ELam ((PVar "to")) (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "from") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")))) (EFieldAccess (EVar "edit") "feEdits")))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "to") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<" (EFieldAccess (EVar "e") "teFrom") (EVar "to")))) (EFieldAccess (EVar "edit") "feEdits")))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "teFrom") (EVar "from")) (EBinOp "==" (EFieldAccess (EVar "e") "teTo") (EVar "to"))))) (EFieldAccess (EVar "edit") "feEdits")) (arm (PCon "Some" (PVar "e")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString " = "))) (EFieldAccess (EVar "e") "teNew")))) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "indexOf") (ELit (LString " = "))) (EFieldAccess (EVar "e") "teNew")))) (DoExpr (EListLit (ETuple (EVar "start") (EVar "end")) (ETuple (EVar "start") (EBinOp "+" (EVar "start") (EVar "label"))) (ETuple (EBinOp "+" (EBinOp "+" (EVar "start") (EVar "label")) (ELit (LInt 3))) (EVar "end")))))) (arm PWild () (EListLit (ETuple (EVar "start") (EVar "end")))))))))) (DoExpr (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (EApp (EApp (EVar "filterMap") (EVar "placed")) (EApp (EApp (EVar "spans") (EVar "from")) (EVar "to")))))))))))))
(DTypeSig false "cuts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "TextEdit") (TyCon "Bool")))))
(DFunDef false "cuts" ((PVar "from") (PVar "to") (PVar "e")) (EBlock (DoLet false false (PVar "apart") (EBinOp "||" (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "from") (EVar "to")) (EBinOp "==" (EFieldAccess (EVar "e") "teTo") (EVar "from"))))) (EBinOp ">=" (EFieldAccess (EVar "e") "teFrom") (EVar "to")))) (DoLet false false (PVar "within") (EBinOp "&&" (EBinOp "<" (EVar "from") (EFieldAccess (EVar "e") "teFrom")) (EBinOp "<" (EFieldAccess (EVar "e") "teTo") (EVar "to")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "apart")) (EApp (EVar "not") (EVar "within"))))))
(DTypeSig false "shiftOf" (TyFun (TyFun (TyCon "TextEdit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "TextEdit")) (TyCon "Int"))))
(DFunDef false "shiftOf" ((PVar "counts") (PVar "edits")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "-" (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")) (EBinOp "-" (EFieldAccess (EVar "e") "teTo") (EFieldAccess (EVar "e") "teFrom"))))) (EApp (EApp (EVar "filter") (EVar "counts")) (EVar "edits")))))
(DTypeSig true "lineEdits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "lineEdits" ((PVar "before") (PVar "after")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "editScript") (EApp (EVar "linesWithEnds") (EVar "before"))) (EApp (EVar "linesWithEnds") (EVar "after"))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "isKept") (EVar "a")) (EApp (EVar "isKept") (EVar "b")))))) (EApp (EVar "hunksFrom") (ELit (LInt 0)))))
(DTypeSig false "isKept" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isKept" ((PCon "Keep" PWild)) (EVar "True"))
(DFunDef false "isKept" (PWild) (EVar "False"))
(DTypeSig false "hunksFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "hunksFrom" (PWild (PList)) (EListLit))
(DFunDef false "hunksFrom" ((PVar "at") (PCons (PVar "group") (PVar "rest"))) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "at") (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "lengthBefore")) (EVar "group"))))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "isKept")) (EVar "group")) (EApp (EApp (EVar "hunksFrom") (EVar "end")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "at") (EVar "end") (EApp (EVar "stringConcat") (EApp (EApp (EVar "filterMap") (EVar "insertedLine")) (EVar "group")))) (EApp (EApp (EVar "hunksFrom") (EVar "end")) (EVar "rest")))))))
(DTypeSig false "lengthBefore" (TyFun (TyApp (TyCon "Edit") (TyCon "String")) (TyCon "Int")))
(DFunDef false "lengthBefore" ((PCon "Keep" (PVar "line"))) (EApp (EVar "stringLength") (EVar "line")))
(DFunDef false "lengthBefore" ((PCon "Delete" (PVar "line"))) (EApp (EVar "stringLength") (EVar "line")))
(DFunDef false "lengthBefore" ((PCon "Insert" PWild)) (ELit (LInt 0)))
(DTypeSig false "insertedLine" (TyFun (TyApp (TyCon "Edit") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "insertedLine" ((PCon "Insert" (PVar "line"))) (EApp (EVar "Some") (EVar "line")))
(DFunDef false "insertedLine" (PWild) (EVar "None"))
(DTypeSig false "linesWithEnds" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linesWithEnds" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")) (arm (PList) () (EListLit)) (arm (PVar "rows") () (EBlock (DoLet false false (PVar "size") (EApp (EVar "length") (EVar "rows"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "row")) (EIf (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "size")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "\n"))) (EVar "row")))) (EVar "rows"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "mapWithIndex" false) (mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "split" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "EditError" true) (mem "SourceEdit" true) (mem "applySourceEdits" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "makeSnapshot" false) (mem "snapshotId" false))))
(DData Public "TextEdit" () ((variant "TextEdit" (ConNamed (field "teFrom" (TyCon "Int")) (field "teTo" (TyCon "Int")) (field "teAt" (TyCon "Loc")) (field "teOld" (TyCon "String")) (field "teNew" (TyCon "String"))))) ())
(DData Public "FileEdit" () ((variant "FileEdit" (ConNamed (field "fePath" (TyCon "String")) (field "feDigest" (TyCon "String")) (field "feBefore" (TyCon "String")) (field "feAfter" (TyCon "String")) (field "feEdits" (TyApp (TyCon "List") (TyCon "TextEdit")))))) ())
(DTypeSig true "textDigest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textDigest" () (EVar "sha256Hex"))
(DTypeSig true "editFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "EditError")) (TyCon "FileEdit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "text") (PVar "parts")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EApp (EApp (EVar "makeSnapshot") (EVar "path")) (EVar "None")) (ELit (LInt 0))) (EVar "text"))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoLet false false (PVar "edits") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "textEdit") (EMethodRef "index")) (EVar "text"))) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "a") (PVar "b") PWild)) (ETuple (EVar "a") (EVar "b")))) (EVar "parts")))) (DoLet false false (PVar "sources") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EVar "SourceEdit") (EApp (EVar "snapshotId") (EVar "snapshot"))) (EApp (EApp (EVar "SourceSpan") (EFieldAccess (EVar "e") "teFrom")) (EFieldAccess (EVar "e") "teTo"))) (EFieldAccess (EVar "e") "teOld")) (EFieldAccess (EVar "e") "teNew")))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "applySourceEdits") (EVar "snapshot")) (EVar "sources"))) (ELam ((PVar "after")) (EApp (EVar "Ok") (ERecordCreate "FileEdit" ((fa "fePath" (EVar "path")) (fa "feDigest" (EApp (EVar "textDigest") (EVar "text"))) (fa "feBefore" (EVar "text")) (fa "feAfter" (EVar "after")) (fa "feEdits" (EVar "edits"))))))))))
(DTypeSig false "textEdit" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "TextEdit")))))
(DFunDef false "textEdit" ((PVar "index") (PVar "text") (PTuple (PVar "from") (PVar "to") (PVar "replacement"))) (EBlock (DoLet false false (PTuple (PVar "sl") (PVar "sc")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "from")))) (DoLet false false (PTuple (PVar "el") (PVar "ec")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "to")))) (DoLet false false (PVar "inside") (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (ELit (LInt 0)) (EVar "from")) (EBinOp "<=" (EVar "from") (EVar "to"))) (EBinOp "<=" (EVar "to") (EApp (EVar "stringLength") (EVar "text"))))) (DoExpr (ERecordCreate "TextEdit" ((fa "teFrom" (EVar "from")) (fa "teTo" (EVar "to")) (fa "teAt" (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))) (fa "teOld" (EIf (EVar "inside") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "text")) (ELit (LString "")))) (fa "teNew" (EVar "replacement")))))))
(DTypeSig true "movedLoc" (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "movedLoc" ((PVar "edit")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoLet false false (PVar "after") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feAfter"))) (DoLet false true (PVar "place") (ELam ((PVar "offset")) (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "offset")))) (DoExpr (ELam ((PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EIf (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "cuts") (EVar "from")) (EVar "to"))) (EFieldAccess (EVar "edit") "feEdits")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "place") (EBinOp "+" (EVar "from") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")))) (EFieldAccess (EVar "edit") "feEdits"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l1") (PVar "c1")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "place") (EBinOp "+" (EVar "to") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")) (EBinOp "<" (EFieldAccess (EVar "e") "teFrom") (EVar "to"))))) (EFieldAccess (EVar "edit") "feEdits"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l2") (PVar "c2")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "l1")) (EVar "c1")) (EVar "l2")) (EVar "c2"))))))))))))))))))))
(DTypeSig true "renamedLocs" (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))))
(DFunDef false "renamedLocs" ((PVar "edit")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoLet false false (PVar "after") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feAfter"))) (DoLet false true (PVar "placed") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l1") (PVar "c1")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "after")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "l2") (PVar "c2")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "l1")) (EVar "c1")) (EVar "l2")) (EVar "c2"))))))))))))) (DoLet false true (PVar "spans") (ELam ((PVar "from")) (ELam ((PVar "to")) (EBlock (DoLet false false (PVar "start") (EBinOp "+" (EVar "from") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")))) (EFieldAccess (EVar "edit") "feEdits")))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "to") (EApp (EApp (EVar "shiftOf") (ELam ((PVar "e")) (EBinOp "<" (EFieldAccess (EVar "e") "teFrom") (EVar "to")))) (EFieldAccess (EVar "edit") "feEdits")))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "teFrom") (EVar "from")) (EBinOp "==" (EFieldAccess (EVar "e") "teTo") (EVar "to"))))) (EFieldAccess (EVar "edit") "feEdits")) (arm (PCon "Some" (PVar "e")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString " = "))) (EFieldAccess (EVar "e") "teNew")))) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "indexOf") (ELit (LString " = "))) (EFieldAccess (EVar "e") "teNew")))) (DoExpr (EListLit (ETuple (EVar "start") (EVar "end")) (ETuple (EVar "start") (EBinOp "+" (EVar "start") (EVar "label"))) (ETuple (EBinOp "+" (EBinOp "+" (EVar "start") (EVar "label")) (ELit (LInt 3))) (EVar "end")))))) (arm PWild () (EListLit (ETuple (EVar "start") (EVar "end")))))))))) (DoExpr (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "from")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "before")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "to")) (EApp (EVar "Some") (EApp (EApp (EMethodRef "filterMap") (EVar "placed")) (EApp (EApp (EVar "spans") (EVar "from")) (EVar "to")))))))))))))
(DTypeSig false "cuts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "TextEdit") (TyCon "Bool")))))
(DFunDef false "cuts" ((PVar "from") (PVar "to") (PVar "e")) (EBlock (DoLet false false (PVar "apart") (EBinOp "||" (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "e") "teTo") (EVar "from")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EVar "from") (EVar "to")) (EBinOp "==" (EFieldAccess (EVar "e") "teTo") (EVar "from"))))) (EBinOp ">=" (EFieldAccess (EVar "e") "teFrom") (EVar "to")))) (DoLet false false (PVar "within") (EBinOp "&&" (EBinOp "<" (EVar "from") (EFieldAccess (EVar "e") "teFrom")) (EBinOp "<" (EFieldAccess (EVar "e") "teTo") (EVar "to")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "apart")) (EApp (EVar "not") (EVar "within"))))))
(DTypeSig false "shiftOf" (TyFun (TyFun (TyCon "TextEdit") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "TextEdit")) (TyCon "Int"))))
(DFunDef false "shiftOf" ((PVar "counts") (PVar "edits")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "-" (EApp (EVar "stringLength") (EFieldAccess (EVar "e") "teNew")) (EBinOp "-" (EFieldAccess (EVar "e") "teTo") (EFieldAccess (EVar "e") "teFrom"))))) (EApp (EApp (EMethodRef "filter") (EVar "counts")) (EVar "edits")))))
(DTypeSig true "lineEdits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "lineEdits" ((PVar "before") (PVar "after")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "editScript") (EApp (EVar "linesWithEnds") (EVar "before"))) (EApp (EVar "linesWithEnds") (EVar "after"))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "isKept") (EVar "a")) (EApp (EVar "isKept") (EVar "b")))))) (EApp (EVar "hunksFrom") (ELit (LInt 0)))))
(DTypeSig false "isKept" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isKept" ((PCon "Keep" PWild)) (EVar "True"))
(DFunDef false "isKept" (PWild) (EVar "False"))
(DTypeSig false "hunksFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "hunksFrom" (PWild (PList)) (EListLit))
(DFunDef false "hunksFrom" ((PVar "at") (PCons (PVar "group") (PVar "rest"))) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "at") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EVar "lengthBefore")) (EVar "group"))))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "isKept")) (EVar "group")) (EApp (EApp (EVar "hunksFrom") (EVar "end")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "at") (EVar "end") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "filterMap") (EVar "insertedLine")) (EVar "group")))) (EApp (EApp (EVar "hunksFrom") (EVar "end")) (EVar "rest")))))))
(DTypeSig false "lengthBefore" (TyFun (TyApp (TyCon "Edit") (TyCon "String")) (TyCon "Int")))
(DFunDef false "lengthBefore" ((PCon "Keep" (PVar "line"))) (EApp (EVar "stringLength") (EVar "line")))
(DFunDef false "lengthBefore" ((PCon "Delete" (PVar "line"))) (EApp (EVar "stringLength") (EVar "line")))
(DFunDef false "lengthBefore" ((PCon "Insert" PWild)) (ELit (LInt 0)))
(DTypeSig false "insertedLine" (TyFun (TyApp (TyCon "Edit") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "insertedLine" ((PCon "Insert" (PVar "line"))) (EApp (EVar "Some") (EVar "line")))
(DFunDef false "insertedLine" (PWild) (EVar "None"))
(DTypeSig false "linesWithEnds" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "linesWithEnds" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "text")) (arm (PList) () (EListLit)) (arm (PVar "rows") () (EBlock (DoLet false false (PVar "size") (EApp (EMethodRef "length") (EVar "rows"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "row")) (EIf (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "size")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString "\n"))) (EVar "row")))) (EVar "rows"))))))))
