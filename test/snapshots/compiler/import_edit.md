# META
source_lines=213
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/import_edit.mdk — the edit of a source that adds an import: to an
-- import of the module that lists names, when there is one, else as a line of its own.
--
-- `medaka fmt` keeps imports and their members in the order they are written, so where
-- they stand in alphabetical order the new one goes to its place in it, and to the end
-- where they do not.

import frontend.ast.{
  Decl(..), Loc(..), UseMember(..), UsePath(..), useMemberOrigin
}
import frontend.lexer.{
  collectComments, commentCol, commentLine, commentText, tokenizeWithOffsetPairs
}
import frontend.parser.{declPosLine, parseWithPositionsOpt, positionsDecls}
import list.{drop, findMap, head, last, reverse, splitAt, takeWhile, zip}
import string.{contains, join, split, stripSuffix}
import support.source_index.{indexSource, sourcePositionToOffset}
import tools.fmt.{formatSourceChecked}
import tools.source_edits.{Replacement(..)}

{- | An import: the module as an import writes it, and the members, `f` or `T(..)`.
   Without a member it is `import m`, which binds the module's qualifier. -}
public export data Import = Import {
  imModule : String,
  imMembers : List String,
} deriving (Eq, Debug)

{- | The import as it is written on a line. -}
export
importText : Import -> String
importText wanted = match wanted.imMembers
  [] => "import \{wanted.imModule}"
  members => "import \{wanted.imModule}.{\{join ", " members}}"

{- | What to replace in [src], from one offset up to another, to add [wanted]: `None` when
   the source does not parse or has the import.

   > importEdit "import list.{sort, take}\n\na = 1\n" (Import { imModule = "list", imMembers = ["sum"] })
   Some (Replacement { from = 0, to = 24, text = "import list.{sort, sum, take}" })

   > importEdit "a = 1\n" (Import { imModule = "map", imMembers = [] })
   Some (Replacement { from = 0, to = 0, text = "import map\n\n" }) -}
export
importEdit : String -> Import -> Option Replacement
importEdit src wanted = do
  (decls, positions) <- parseWithPositionsOpt src
  let index = indexSource src
  let spanOf (Loc _ sl sc el ec) =
    map2
      (from to => (from, to))
      (sourcePositionToOffset index sl sc)
      (sourcePositionToOffset index el ec)
  let listing d = match d
    DUse False (UseGroup path members) loc if join "." path
      == wanted.imModule => Some (loc, members)
    _ => None
  let bare d = match d
    DUse False (UseName path) loc if join "." path == wanted.imModule =>
      Some loc
    _ => None
  match (findMap listing decls, findMap bare decls, wanted.imMembers)
    (Some _, _, []) | (_, Some _, []) => None
    (Some (loc, members), _, names) => do
      (from, to) <- spanOf loc
      places <- traverse ((UseMember _ _ at _) => spanOf at) members
      let held =
        map
          (((a, b), m) => (stringSlice a b src, useMemberOrigin m, b - from))
          (zip places members)
      let start = option 0 (p => fst p - from) (head places)
      let written = stringSlice from to src
      let grown = fold addMember (written, start, held) names
      let (text, _, _) = grown
      if text == written then
        None
      else
        Some (Replacement from to (formattedAs src written text))
    (None, Some loc, names) => do
      (from, to) <- spanOf loc
      let written = stringSlice from to src
      let text = importText wanted
      Some (Replacement from to (formattedAs src written text))
    (None, None, _) => do
      let lines = zip decls (map declPosLine (positionsDecls positions))
      newLine src lines wanted

-- An import's text, the offset of its first member there, and its members: each as it is
-- written, its name, and the offset it ends at.
type Listing = (String, Int, List (String, String, Int))

addMember : Listing -> String -> Listing
addMember (text, start, held) wanted =
  let name = optionOr wanted (stripSuffix "(..)" wanted)
  let size = stringLength text
  let replaced from to written =
    stringConcat [stringSlice 0 from text, written, stringSlice to size text]
  let moved by = map ((t, n, end) => (t, n, end + by))
  match find ((t, _, _) => t == wanted || t == "\{name}(..)") held
    Some _ => (text, start, held)
    None => match takeWhile ((t, _, _) => t /= name) held
      -- the type is listed without its constructors
      before if length before < length held && name /= wanted =>
        let (_, rest) = splitAt (length before) held
        let end = option size ((_, _, e) => e) (head rest)
        (
          replaced end end "(..)",
          start,
          before ++ ((wanted, name, end + 4) :: moved 4 (drop 1 rest)),
        )
      _ =>
        let names = map ((_, n, _) => n) held
        let before =
          if isSorted names then
            takeWhile ((_, n, _) => n <= name) held
          else
            held
        let (_, rest) = splitAt (length before) held
        let grown = stringLength wanted + 2
        match last before
          Some (_, _, end) => (
            replaced end end ", \{wanted}",
            start,
            before ++ ((wanted, name, end + grown) :: moved grown rest),
          )
          None => (
            replaced start start "\{wanted}, ",
            start,
            (wanted, name, start + stringLength wanted) :: moved grown rest,
          )

isSorted : List String -> Bool
isSorted (a :: rest@(b :: _)) = a <= b && isSorted rest
isSorted _ = True

-- [text] in the place of the import [written] of [src], laid out as the formatter lays it
-- out where [written] was.  A source of carriage returns is left as it is typed.
formattedAs : String -> String -> String -> String
formattedAs src written text =
  if not (contains "\r" src) && formatted written == Some written then
    optionOr text (formatted text)
  else
    text

formatted : String -> Option String
formatted text = match tokenizeWithOffsetPairs "\{text}\n"
  (tokens, offsets) =>
    andThen
      (toOption (formatSourceChecked "\{text}\n" tokens offsets))
      (stripSuffix "\n")

-- The import on a line of its own.  [lines] are the declarations with the line each
-- starts on.
newLine : String -> List (Decl, Int) -> Import -> Option Replacement
newLine src lines wanted =
  let index = indexSource src
  let eol = if contains "\r\n" src then "\r\n" else "\n"
  let imports =
    lines
      |> dropToImport
      |> takeWhile ((d, _) => isSome (importedPath d))
      |> filterMap ((d, line) => map (path => (path, line, d)) (importedPath d))
  let text = formattedAs src "import a" (importText wanted)
  let atLine line written = match sourcePositionToOffset index line 0
    Some offset => Some (Replacement offset offset "\{written}\{eol}")
    -- the line before is the last, and has no end
    None =>
      let end = stringLength src
      Some (Replacement end end "\{eol}\{written}")
  let before =
    if isSorted (map ((path, _, _) => path) imports) then
      takeWhile ((path, _, _) => path <= wanted.imModule) imports
    else
      imports
  match (last before, head imports)
    (Some (_, _, d), _) => atLine (endLine d + 1) text
    (None, Some (_, line, _)) => atLine line text
    (None, None) =>
      let top = topLine src (option 1 snd (head lines))
      atLine top "\{text}\{eol}"

dropToImport : List (Decl, Int) -> List (Decl, Int)
dropToImport [] = []
dropToImport (lines@((d, _) :: rest)) =
  if isSome (importedPath d) then lines else dropToImport rest

importedPath : Decl -> Option String
importedPath (DUse _ path _) =
  let segments = match path
    UseName ns => ns
    UseGroup ns _ => ns
    UseWild ns => ns
    UseAlias ns _ => ns
  Some (join "." segments)
importedPath _ = None

endLine : Decl -> Int
endLine (DUse _ _ (Loc _ _ _ line _)) = line
endLine _ = 0

-- The line of the first comment that stands on the declaration at [line], with no blank
-- line between, or [line] itself: a comment over it documents it.
topLine : String -> Int -> Int
topLine src line = go line (reverse (collectComments src))
  where
    go at [] = at
    go at (c :: rest) =
      let end = commentLine c + length (split "\n" (commentText c)) - 1
      if commentCol c == 0 && end + 1 == at then
        go (commentLine c) rest
      else if commentLine c >= at then
        go at rest
      else
        at
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "head" false) (mem "last" false) (mem "reverse" false) (mem "splitAt" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DData Public "Import" () ((variant "Import" (ConNamed (field "imModule" (TyCon "String")) (field "imMembers" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Import")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Import" ((rf "imModule" (PVar "$der$a0")) (rf "imMembers" (PVar "$der$a1"))) false) (PRec "Import" ((rf "imModule" (PVar "$der$b0")) (rf "imMembers" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Import")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Import" ((rf "imModule" (PVar "$der$a0")) (rf "imMembers" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Import {")) (ELit (LString " imModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", imMembers = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "importText" (TyFun (TyCon "Import") (TyCon "String")))
(DFunDef false "importText" ((PVar "wanted")) (EMatch (EFieldAccess (EVar "wanted") "imMembers") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "wanted") "imModule"))) (ELit (LString "")))) (arm (PVar "members") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "wanted") "imModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "members")))) (ELit (LString "}"))))))
(DTypeSig true "importEdit" (TyFun (TyCon "String") (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyCon "Replacement")))))
(DFunDef false "importEdit" ((PVar "src") (PVar "wanted")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decls") (PVar "positions")) () (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (ELet false (PVar "spanOf") (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EVar "map2") (ELam ((PVar "from") (PVar "to")) (ETuple (EVar "from") (EVar "to")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec")))) (ELet false (PVar "listing") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) ((GBool (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path")) (EFieldAccess (EVar "wanted") "imModule")))) (EApp (EVar "Some") (ETuple (EVar "loc") (EVar "members")))) (arm PWild () (EVar "None")))) (ELet false (PVar "bare") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseName" (PVar "path")) (PVar "loc")) ((GBool (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path")) (EFieldAccess (EVar "wanted") "imModule")))) (EApp (EVar "Some") (EVar "loc"))) (arm PWild () (EVar "None")))) (EMatch (ETuple (EApp (EApp (EVar "findMap") (EVar "listing")) (EVar "decls")) (EApp (EApp (EVar "findMap") (EVar "bare")) (EVar "decls")) (EFieldAccess (EVar "wanted") "imMembers")) (arm (POr (PTuple (PCon "Some" PWild) PWild (PList)) (PTuple PWild (PCon "Some" PWild) (PList))) () (EVar "None")) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "members"))) PWild (PVar "names")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PCon "UseMember" PWild PWild (PVar "at") PWild)) (EApp (EVar "spanOf") (EVar "at")))) (EVar "members"))) (ELam ((PVar "places")) (ELet false (PVar "held") (EApp (EApp (EVar "map") (ELam ((PTuple (PTuple (PVar "a") (PVar "b")) (PVar "m"))) (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "a")) (EVar "b")) (EVar "src")) (EApp (EVar "useMemberOrigin") (EVar "m")) (EBinOp "-" (EVar "b") (EVar "from"))))) (EApp (EApp (EVar "zip") (EVar "places")) (EVar "members"))) (ELet false (PVar "start") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (ELam ((PVar "p")) (EBinOp "-" (EApp (EVar "fst") (EVar "p")) (EVar "from")))) (EApp (EVar "head") (EVar "places"))) (ELet false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "src")) (ELet false (PVar "grown") (EApp (EApp (EApp (EVar "fold") (EVar "addMember")) (ETuple (EVar "written") (EVar "start") (EVar "held"))) (EVar "names")) (ELet false (PTuple (PVar "text") PWild PWild) (EVar "grown") (EIf (EBinOp "==" (EVar "text") (EVar "written")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (EVar "written")) (EVar "text"))))))))))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "loc")) (PVar "names")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (ELet false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "src")) (ELet false (PVar "text") (EApp (EVar "importText") (EVar "wanted")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (EVar "written")) (EVar "text"))))))))))) (arm (PTuple (PCon "None") (PCon "None") PWild) () (ELet false (PVar "lines") (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EApp (EVar "map") (EVar "declPosLine")) (EApp (EVar "positionsDecls") (EVar "positions")))) (EApp (EApp (EApp (EVar "newLine") (EVar "src")) (EVar "lines")) (EVar "wanted"))))))))))))))
(DTypeAlias false "Listing" () (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))
(DTypeSig false "addMember" (TyFun (TyCon "Listing") (TyFun (TyCon "String") (TyCon "Listing"))))
(DFunDef false "addMember" ((PTuple (PVar "text") (PVar "start") (PVar "held")) (PVar "wanted")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EVar "wanted")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "(..)"))) (EVar "wanted")))) (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "text"))) (DoLet false true (PVar "replaced") (ELam ((PVar "from")) (ELam ((PVar "to")) (ELam ((PVar "written")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "from")) (EVar "text")) (EVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "to")) (EVar "size")) (EVar "text")))))))) (DoLet false true (PVar "moved") (ELam ((PVar "by")) (EApp (EVar "map") (ELam ((PTuple (PVar "t") (PVar "n") (PVar "end"))) (ETuple (EVar "t") (EVar "n") (EBinOp "+" (EVar "end") (EVar "by"))))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "t") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "wanted")) (EBinOp "==" (EVar "t") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(..)"))))))) (EVar "held")) (arm (PCon "Some" PWild) () (ETuple (EVar "text") (EVar "start") (EVar "held"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "t") PWild PWild)) (EBinOp "/=" (EVar "t") (EVar "name")))) (EVar "held")) (arm (PVar "before") ((GBool (EBinOp "&&" (EBinOp "<" (EApp (EVar "length") (EVar "before")) (EApp (EVar "length") (EVar "held"))) (EBinOp "/=" (EVar "name") (EVar "wanted"))))) (EBlock (DoLet false false (PTuple PWild (PVar "rest")) (EApp (EApp (EVar "splitAt") (EApp (EVar "length") (EVar "before"))) (EVar "held"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "option") (EVar "size")) (ELam ((PTuple PWild PWild (PVar "e"))) (EVar "e"))) (EApp (EVar "head") (EVar "rest")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "end")) (EVar "end")) (ELit (LString "(..)"))) (EVar "start") (EBinOp "++" (EVar "before") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "end") (ELit (LInt 4)))) (EApp (EApp (EVar "moved") (ELit (LInt 4))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "rest"))))))))) (arm PWild () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "n") PWild)) (EVar "n"))) (EVar "held"))) (DoLet false false (PVar "before") (EIf (EApp (EVar "isSorted") (EVar "names")) (EApp (EApp (EVar "takeWhile") (ELam ((PTuple PWild (PVar "n") PWild)) (EBinOp "<=" (EVar "n") (EVar "name")))) (EVar "held")) (EVar "held"))) (DoLet false false (PTuple PWild (PVar "rest")) (EApp (EApp (EVar "splitAt") (EApp (EVar "length") (EVar "before"))) (EVar "held"))) (DoLet false false (PVar "grown") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EVar "last") (EVar "before")) (arm (PCon "Some" (PTuple PWild PWild (PVar "end"))) () (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "end")) (EVar "end")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "")))) (EVar "start") (EBinOp "++" (EVar "before") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "end") (EVar "grown"))) (EApp (EApp (EVar "moved") (EVar "grown")) (EVar "rest")))))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "start")) (EVar "start")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", ")))) (EVar "start") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "wanted")))) (EApp (EApp (EVar "moved") (EVar "grown")) (EVar "rest")))))))))))))))
(DTypeSig false "isSorted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isSorted" ((PCons (PVar "a") (PAs "rest" (PCons (PVar "b") PWild)))) (EBinOp "&&" (EBinOp "<=" (EVar "a") (EVar "b")) (EApp (EVar "isSorted") (EVar "rest"))))
(DFunDef false "isSorted" (PWild) (EVar "True"))
(DTypeSig false "formattedAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "formattedAs" ((PVar "src") (PVar "written") (PVar "text")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "src"))) (EBinOp "==" (EApp (EVar "formatted") (EVar "written")) (EApp (EVar "Some") (EVar "written")))) (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "formatted") (EVar "text"))) (EVar "text")))
(DTypeSig false "formatted" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formatted" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (arm (PTuple (PVar "tokens") (PVar "offsets")) () (EApp (EApp (EVar "andThen") (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "formatSourceChecked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (EVar "tokens")) (EVar "offsets")))) (EApp (EVar "stripSuffix") (ELit (LString "\n")))))))
(DTypeSig false "newLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int"))) (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyCon "Replacement"))))))
(DFunDef false "newLine" ((PVar "src") (PVar "lines") (PVar "wanted")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "eol") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "src")) (ELit (LString "\r\n")) (ELit (LString "\n")))) (DoLet false false (PVar "imports") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "lines") (EVar "dropToImport")) (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "d") PWild)) (EApp (EVar "isSome") (EApp (EVar "importedPath") (EVar "d")))))) (EApp (EVar "filterMap") (ELam ((PTuple (PVar "d") (PVar "line"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EVar "line") (EVar "d")))) (EApp (EVar "importedPath") (EVar "d"))))))) (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (ELit (LString "import a"))) (EApp (EVar "importText") (EVar "wanted")))) (DoLet false true (PVar "atLine") (ELam ((PVar "line")) (ELam ((PVar "written")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (ELit (LInt 0))) (arm (PCon "Some" (PVar "offset")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "offset")) (EVar "offset")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "end") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "end")) (EVar "end")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "")))))))))))) (DoLet false false (PVar "before") (EIf (EApp (EVar "isSorted") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") PWild PWild)) (EVar "path"))) (EVar "imports"))) (EApp (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "path") PWild PWild)) (EBinOp "<=" (EVar "path") (EFieldAccess (EVar "wanted") "imModule")))) (EVar "imports")) (EVar "imports"))) (DoExpr (EMatch (ETuple (EApp (EVar "last") (EVar "before")) (EApp (EVar "head") (EVar "imports"))) (arm (PTuple (PCon "Some" (PTuple PWild PWild (PVar "d"))) PWild) () (EApp (EApp (EVar "atLine") (EBinOp "+" (EApp (EVar "endLine") (EVar "d")) (ELit (LInt 1)))) (EVar "text"))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple PWild (PVar "line") PWild))) () (EApp (EApp (EVar "atLine") (EVar "line")) (EVar "text"))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "topLine") (EVar "src")) (EApp (EApp (EApp (EVar "option") (ELit (LInt 1))) (EVar "snd")) (EApp (EVar "head") (EVar "lines"))))) (DoExpr (EApp (EApp (EVar "atLine") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))))))))))
(DTypeSig false "dropToImport" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int")))))
(DFunDef false "dropToImport" ((PList)) (EListLit))
(DFunDef false "dropToImport" ((PAs "lines" (PCons (PTuple (PVar "d") PWild) (PVar "rest")))) (EIf (EApp (EVar "isSome") (EApp (EVar "importedPath") (EVar "d"))) (EVar "lines") (EApp (EVar "dropToImport") (EVar "rest"))))
(DTypeSig false "importedPath" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedPath" ((PCon "DUse" PWild (PVar "path") PWild)) (EBlock (DoLet false false (PVar "segments") (EMatch (EVar "path") (arm (PCon "UseName" (PVar "ns")) () (EVar "ns")) (arm (PCon "UseGroup" (PVar "ns") PWild) () (EVar "ns")) (arm (PCon "UseWild" (PVar "ns")) () (EVar "ns")) (arm (PCon "UseAlias" (PVar "ns") PWild) () (EVar "ns")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "segments"))))))
(DFunDef false "importedPath" (PWild) (EVar "None"))
(DTypeSig false "endLine" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "endLine" ((PCon "DUse" PWild PWild (PCon "Loc" PWild PWild PWild (PVar "line") PWild))) (EVar "line"))
(DFunDef false "endLine" (PWild) (ELit (LInt 0)))
(DTypeSig false "topLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "topLine" ((PVar "src") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PVar "at") (PList)) (EVar "at")) (clause ((PVar "at") (PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "length") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EVar "at"))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EVar "rest")) (EIf (EBinOp ">=" (EApp (EVar "commentLine") (EVar "c")) (EVar "at")) (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EVar "at")))))))) (EApp (EApp (EVar "go") (EVar "line")) (EApp (EVar "reverse") (EApp (EVar "collectComments") (EVar "src"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "head" false) (mem "last" false) (mem "reverse" false) (mem "splitAt" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DData Public "Import" () ((variant "Import" (ConNamed (field "imModule" (TyCon "String")) (field "imMembers" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Import")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Import" ((rf "imModule" (PVar "$der$a0")) (rf "imMembers" (PVar "$der$a1"))) false) (PRec "Import" ((rf "imModule" (PVar "$der$b0")) (rf "imMembers" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Import")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Import" ((rf "imModule" (PVar "$der$a0")) (rf "imMembers" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Import {")) (ELit (LString " imModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", imMembers = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "importText" (TyFun (TyCon "Import") (TyCon "String")))
(DFunDef false "importText" ((PVar "wanted")) (EMatch (EFieldAccess (EVar "wanted") "imMembers") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "wanted") "imModule"))) (ELit (LString "")))) (arm (PVar "members") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "wanted") "imModule"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "members")))) (ELit (LString "}"))))))
(DTypeSig true "importEdit" (TyFun (TyCon "String") (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyCon "Replacement")))))
(DFunDef false "importEdit" ((PVar "src") (PVar "wanted")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "decls") (PVar "positions")) () (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (ELet false (PVar "spanOf") (ELam ((PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EDictApp "map2") (ELam ((PVar "from") (PVar "to")) (ETuple (EVar "from") (EVar "to")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec")))) (ELet false (PVar "listing") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseGroup" (PVar "path") (PVar "members")) (PVar "loc")) ((GBool (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path")) (EFieldAccess (EVar "wanted") "imModule")))) (EApp (EVar "Some") (ETuple (EVar "loc") (EVar "members")))) (arm PWild () (EVar "None")))) (ELet false (PVar "bare") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseName" (PVar "path")) (PVar "loc")) ((GBool (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "path")) (EFieldAccess (EVar "wanted") "imModule")))) (EApp (EVar "Some") (EVar "loc"))) (arm PWild () (EVar "None")))) (EMatch (ETuple (EApp (EApp (EVar "findMap") (EVar "listing")) (EVar "decls")) (EApp (EApp (EVar "findMap") (EVar "bare")) (EVar "decls")) (EFieldAccess (EVar "wanted") "imMembers")) (arm (POr (PTuple (PCon "Some" PWild) PWild (PList)) (PTuple PWild (PCon "Some" PWild) (PList))) () (EVar "None")) (arm (PTuple (PCon "Some" (PTuple (PVar "loc") (PVar "members"))) PWild (PVar "names")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PCon "UseMember" PWild PWild (PVar "at") PWild)) (EApp (EVar "spanOf") (EVar "at")))) (EVar "members"))) (ELam ((PVar "places")) (ELet false (PVar "held") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PTuple (PVar "a") (PVar "b")) (PVar "m"))) (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "a")) (EVar "b")) (EVar "src")) (EApp (EVar "useMemberOrigin") (EVar "m")) (EBinOp "-" (EVar "b") (EVar "from"))))) (EApp (EApp (EVar "zip") (EVar "places")) (EVar "members"))) (ELet false (PVar "start") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (ELam ((PVar "p")) (EBinOp "-" (EApp (EVar "fst") (EVar "p")) (EVar "from")))) (EApp (EVar "head") (EVar "places"))) (ELet false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "src")) (ELet false (PVar "grown") (EApp (EApp (EApp (EMethodRef "fold") (EVar "addMember")) (ETuple (EVar "written") (EVar "start") (EVar "held"))) (EVar "names")) (ELet false (PTuple (PVar "text") PWild PWild) (EVar "grown") (EIf (EBinOp "==" (EVar "text") (EVar "written")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (EVar "written")) (EVar "text"))))))))))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "loc")) (PVar "names")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "from") (PVar "to")) () (ELet false (PVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "src")) (ELet false (PVar "text") (EApp (EVar "importText") (EVar "wanted")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (EVar "written")) (EVar "text"))))))))))) (arm (PTuple (PCon "None") (PCon "None") PWild) () (ELet false (PVar "lines") (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "declPosLine")) (EApp (EVar "positionsDecls") (EVar "positions")))) (EApp (EApp (EApp (EVar "newLine") (EVar "src")) (EVar "lines")) (EVar "wanted"))))))))))))))
(DTypeAlias false "Listing" () (TyTuple (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))
(DTypeSig false "addMember" (TyFun (TyCon "Listing") (TyFun (TyCon "String") (TyCon "Listing"))))
(DFunDef false "addMember" ((PTuple (PVar "text") (PVar "start") (PVar "held")) (PVar "wanted")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EVar "wanted")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "(..)"))) (EVar "wanted")))) (DoLet false false (PVar "size") (EApp (EVar "stringLength") (EVar "text"))) (DoLet false true (PVar "replaced") (ELam ((PVar "from")) (ELam ((PVar "to")) (ELam ((PVar "written")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "from")) (EVar "text")) (EVar "written") (EApp (EApp (EApp (EVar "stringSlice") (EVar "to")) (EVar "size")) (EVar "text")))))))) (DoLet false true (PVar "moved") (ELam ((PVar "by")) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "t") (PVar "n") (PVar "end"))) (ETuple (EVar "t") (EVar "n") (EBinOp "+" (EVar "end") (EVar "by"))))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "t") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "t") (EVar "wanted")) (EBinOp "==" (EVar "t") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(..)"))))))) (EVar "held")) (arm (PCon "Some" PWild) () (ETuple (EVar "text") (EVar "start") (EVar "held"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "t") PWild PWild)) (EBinOp "/=" (EVar "t") (EVar "name")))) (EVar "held")) (arm (PVar "before") ((GBool (EBinOp "&&" (EBinOp "<" (EApp (EMethodRef "length") (EVar "before")) (EApp (EMethodRef "length") (EVar "held"))) (EBinOp "/=" (EVar "name") (EVar "wanted"))))) (EBlock (DoLet false false (PTuple PWild (PVar "rest")) (EApp (EApp (EVar "splitAt") (EApp (EMethodRef "length") (EVar "before"))) (EVar "held"))) (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "option") (EVar "size")) (ELam ((PTuple PWild PWild (PVar "e"))) (EVar "e"))) (EApp (EVar "head") (EVar "rest")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "end")) (EVar "end")) (ELit (LString "(..)"))) (EVar "start") (EBinOp "++" (EVar "before") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "end") (ELit (LInt 4)))) (EApp (EApp (EVar "moved") (ELit (LInt 4))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "rest"))))))))) (arm PWild () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "n") PWild)) (EVar "n"))) (EVar "held"))) (DoLet false false (PVar "before") (EIf (EApp (EVar "isSorted") (EVar "names")) (EApp (EApp (EVar "takeWhile") (ELam ((PTuple PWild (PVar "n") PWild)) (EBinOp "<=" (EVar "n") (EVar "name")))) (EVar "held")) (EVar "held"))) (DoLet false false (PTuple PWild (PVar "rest")) (EApp (EApp (EVar "splitAt") (EApp (EMethodRef "length") (EVar "before"))) (EVar "held"))) (DoLet false false (PVar "grown") (EBinOp "+" (EApp (EVar "stringLength") (EVar "wanted")) (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EVar "last") (EVar "before")) (arm (PCon "Some" (PTuple PWild PWild (PVar "end"))) () (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "end")) (EVar "end")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "")))) (EVar "start") (EBinOp "++" (EVar "before") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "end") (EVar "grown"))) (EApp (EApp (EVar "moved") (EVar "grown")) (EVar "rest")))))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "replaced") (EVar "start")) (EVar "start")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", ")))) (EVar "start") (EBinOp "::" (ETuple (EVar "wanted") (EVar "name") (EBinOp "+" (EVar "start") (EApp (EVar "stringLength") (EVar "wanted")))) (EApp (EApp (EVar "moved") (EVar "grown")) (EVar "rest")))))))))))))))
(DTypeSig false "isSorted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isSorted" ((PCons (PVar "a") (PAs "rest" (PCons (PVar "b") PWild)))) (EBinOp "&&" (EBinOp "<=" (EVar "a") (EVar "b")) (EApp (EVar "isSorted") (EVar "rest"))))
(DFunDef false "isSorted" (PWild) (EVar "True"))
(DTypeSig false "formattedAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "formattedAs" ((PVar "src") (PVar "written") (PVar "text")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "src"))) (EBinOp "==" (EApp (EVar "formatted") (EVar "written")) (EApp (EVar "Some") (EVar "written")))) (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "formatted") (EVar "text"))) (EVar "text")))
(DTypeSig false "formatted" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formatted" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (arm (PTuple (PVar "tokens") (PVar "offsets")) () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "formatSourceChecked") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\n")))) (EVar "tokens")) (EVar "offsets")))) (EApp (EVar "stripSuffix") (ELit (LString "\n")))))))
(DTypeSig false "newLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int"))) (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyCon "Replacement"))))))
(DFunDef false "newLine" ((PVar "src") (PVar "lines") (PVar "wanted")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "eol") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "src")) (ELit (LString "\r\n")) (ELit (LString "\n")))) (DoLet false false (PVar "imports") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "lines") (EVar "dropToImport")) (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "d") PWild)) (EApp (EVar "isSome") (EApp (EVar "importedPath") (EVar "d")))))) (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "d") (PVar "line"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EVar "line") (EVar "d")))) (EApp (EVar "importedPath") (EVar "d"))))))) (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "formattedAs") (EVar "src")) (ELit (LString "import a"))) (EApp (EVar "importText") (EVar "wanted")))) (DoLet false true (PVar "atLine") (ELam ((PVar "line")) (ELam ((PVar "written")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (ELit (LInt 0))) (arm (PCon "Some" (PVar "offset")) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "offset")) (EVar "offset")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "end") (EApp (EVar "stringLength") (EVar "src"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Replacement") (EVar "end")) (EVar "end")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "")))))))))))) (DoLet false false (PVar "before") (EIf (EApp (EVar "isSorted") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") PWild PWild)) (EVar "path"))) (EVar "imports"))) (EApp (EApp (EVar "takeWhile") (ELam ((PTuple (PVar "path") PWild PWild)) (EBinOp "<=" (EVar "path") (EFieldAccess (EVar "wanted") "imModule")))) (EVar "imports")) (EVar "imports"))) (DoExpr (EMatch (ETuple (EApp (EVar "last") (EVar "before")) (EApp (EVar "head") (EVar "imports"))) (arm (PTuple (PCon "Some" (PTuple PWild PWild (PVar "d"))) PWild) () (EApp (EApp (EVar "atLine") (EBinOp "+" (EApp (EVar "endLine") (EVar "d")) (ELit (LInt 1)))) (EVar "text"))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple PWild (PVar "line") PWild))) () (EApp (EApp (EVar "atLine") (EVar "line")) (EVar "text"))) (arm (PTuple (PCon "None") (PCon "None")) () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "topLine") (EVar "src")) (EApp (EApp (EApp (EVar "option") (ELit (LInt 1))) (EVar "snd")) (EApp (EVar "head") (EVar "lines"))))) (DoExpr (EApp (EApp (EVar "atLine") (EVar "top")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))))))))))
(DTypeSig false "dropToImport" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Int")))))
(DFunDef false "dropToImport" ((PList)) (EListLit))
(DFunDef false "dropToImport" ((PAs "lines" (PCons (PTuple (PVar "d") PWild) (PVar "rest")))) (EIf (EApp (EVar "isSome") (EApp (EVar "importedPath") (EVar "d"))) (EVar "lines") (EApp (EVar "dropToImport") (EVar "rest"))))
(DTypeSig false "importedPath" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedPath" ((PCon "DUse" PWild (PVar "path") PWild)) (EBlock (DoLet false false (PVar "segments") (EMatch (EVar "path") (arm (PCon "UseName" (PVar "ns")) () (EVar "ns")) (arm (PCon "UseGroup" (PVar "ns") PWild) () (EVar "ns")) (arm (PCon "UseWild" (PVar "ns")) () (EVar "ns")) (arm (PCon "UseAlias" (PVar "ns") PWild) () (EVar "ns")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "segments"))))))
(DFunDef false "importedPath" (PWild) (EVar "None"))
(DTypeSig false "endLine" (TyFun (TyCon "Decl") (TyCon "Int")))
(DFunDef false "endLine" ((PCon "DUse" PWild PWild (PCon "Loc" PWild PWild PWild (PVar "line") PWild))) (EVar "line"))
(DFunDef false "endLine" (PWild) (ELit (LInt 0)))
(DTypeSig false "topLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "topLine" ((PVar "src") (PVar "line")) (ELetGroup ((lgb "go" (clause ((PVar "at") (PList)) (EVar "at")) (clause ((PVar "at") (PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EApp (EMethodRef "length") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "commentCol") (EVar "c")) (ELit (LInt 0))) (EBinOp "==" (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EVar "at"))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EVar "rest")) (EIf (EBinOp ">=" (EApp (EVar "commentLine") (EVar "c")) (EVar "at")) (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EVar "at")))))))) (EApp (EApp (EVar "go") (EVar "line")) (EApp (EVar "reverse") (EApp (EVar "collectComments") (EVar "src"))))))
