# META
source_lines=175
stages=DESUGAR,MARK
# SOURCE
{- gate_source.mdk — what the source text of a gate says it reads.

   `medaka gate verify` reads gate scripts and gate modules as text, without
   building them.  Here are the readings that need no registry: a Medaka source
   without its comments, the modules it imports, and the paths a file writes from
   the tree's root.  `gate_inputs.mdk` compares them with the registry's rows. -}

import support.char.{isIdentChar}
import support.util.{endsWith, filterList, splitNl, startsWith}
import string.{contains, fromChars, split, takeWhile}

-- ── the source without its comments ─────────────────────────────────────────

{- | `src` with every comment blanked out, one output line per input line.

   The clause reads source TEXT, so a marker inside a comment answers for
   code that is not there (#2899 route 2), and prose naming `io.runVerb` in a
   module header reads as a spawn site that was never written. String
   literals are kept, so a flag like `"--json"` is not mistaken for the start
   of a line comment; `\{…}` interpolation is blanked down to its contents,
   which is what leaves `\{intToString code}` still matchable. A line that
   starts inside a triple-quoted string is indented, so a program held in one
   never puts a declaration of its own at column 0. -}
export
stripComments : String -> List String
stripComments src = stripLines (splitNl src) 0 Code

-- Where the scan stands outside a block comment.
data ScanMode = Code | InString | InTripleString deriving (Eq)

stripLines : List String -> Int -> ScanMode -> List String
stripLines [] _ _ = []
stripLines (l :: ls) depth mode
  | depth == 0 && mode == Code && isPlainCode l = l :: stripLines ls 0 Code
  | otherwise = stripMarkedLine l ls depth mode

-- A line no comment or string opens on reads as it is written.
isPlainCode : String -> Bool
isPlainCode l =
  not (contains "\"" l) && not (contains "--" l) && not (contains "{-" l)

stripMarkedLine : String -> List String -> Int -> ScanMode -> List String
stripMarkedLine l ls depth mode =
  let cs = stringToChars l
  let indent = if mode == InTripleString then "  " else ""
  match stripLine cs (arrayLength cs) depth mode
    (kept, depth2, mode2) =>
      "\{indent}\{fromChars kept}" :: stripLines ls depth2 mode2

-- Only a triple-quoted string is still open at the end of a line.
stripLine : Array Char -> Int -> Int -> ScanMode -> (List Char, Int, ScanMode)
stripLine cs n depth0 mode0 = go 0 depth0 mode0
  where
    go i depth mode
      | i >= n =
        ([], depth, if mode == InTripleString then InTripleString else Code)
      | otherwise =
        let c = arrayGetUnsafe i cs
        let d = charAtOr cs n (i + 1)
        let tripleQuote = c == '"' && d == '"' && charAtOr cs n (i + 2) == '"'
        if depth > 0 then
          if c == '{' && d == '-' then
            go (i + 2) (depth + 1) Code
          else if c == '-' && d == '}' then
            go (i + 2) (depth - 1) Code
          else
            go (i + 1) depth Code
        else if mode /= Code && c == '\\' then
          keepChars [' ', ' '] (go (i + 2) depth mode)
        else if mode /= InString && tripleQuote then
          keepChars
            ['"', '"', '"']
            (go (i + 3) depth (if mode == Code then InTripleString else Code))
        else if mode == InTripleString then
          keepChars [c] (go (i + 1) depth InTripleString)
        else if c == '"' then
          keepChars
            [c]
            (go (i + 1) depth (if mode == Code then InString else Code))
        else if mode == InString then
          keepChars [c] (go (i + 1) depth InString)
        else if c == '-' && d == '-' then
          ([], depth, Code)
        else if c == '{' && d == '-' then
          go (i + 2) (depth + 1) Code
        else
          keepChars [c] (go (i + 1) depth Code)

keepChars : List Char ->
  (List Char, Int, ScanMode) ->
  (List Char, Int, ScanMode)
keepChars kept (cs, depth, mode) = (kept ++ cs, depth, mode)

-- The character at `i`, a space past the end.
export
charAtOr : Array Char -> Int -> Int -> Char
charAtOr cs n i = if i < n then arrayGetUnsafe i cs else ' '

-- ── imports ─────────────────────────────────────────────────────────────────

{- | The module ids a source file imports, in source order, given its lines as
   `stripComments` leaves them.

   Reads lines rather than the chunk list: an import line is a chunk too, but
   folding is irrelevant here and a module id is a prefix of the line. `import m.{a, b}`, `import m.*` and `import m as
   A` all name `m`; a dotted `import test.oracle_support.{…}` names
   `test.oracle_support`, because the trailing `.{`/`.*` is what ends the id. -}
export
importedModules : List String -> List String
importedModules [] = []
importedModules (l :: ls) = match importModuleId l
  Some m => m :: importedModules ls
  None => importedModules ls

importModuleId : String -> Option String
importModuleId l =
  let rest = afterImportKeyword l
  if stringLength rest == 0 then
    None
  else
    let id = stringTrimDots (takeWhile (c => isIdentChar c || c == '.') rest)
    if stringLength id == 0 then None else Some id

-- The text after a column-0 `import ` (or `export import `), or "" when the
-- line is not an import at all.  Column 0 only: an indented `import` is inside
-- a string or a continuation line, not a declaration.
afterImportKeyword : String -> String
afterImportKeyword l =
  if startsWith "import " l then
    stringSlice 7 (stringLength l) l
  else if startsWith "export import " l then
    stringSlice 14 (stringLength l) l
  else
    ""

-- `map.` (from `map.{X}` / `map.*`) is the module `map`; a bare `map` is
-- itself.
stringTrimDots : String -> String
stringTrimDots s =
  if endsWith "." s then
    stringTrimDots (stringSlice 0 (stringLength s - 1) s)
  else
    s

-- ── paths from the root of the tree ─────────────────────────────────────────

-- How a script, then a gate module, spells the root of the tree before a path.
export
shellRootMarkers : List String
shellRootMarkers = ["ROOT/", "ROOT}/"]

export
nativeRootMarkers : List String
nativeRootMarkers = ["root}/", "Root ()}/", "underRoot \""]

{- | The paths `text` writes from the tree's root, given how it spells the root.

   > rootedPaths ["ROOT/"] "LEDGER=\"$ROOT/test/gates.toml\"; sh $ROOT/test/preflight.sh."
   ["test/gates.toml", "test/preflight.sh"]

   > rootedPaths ["ROOT/"] "echo test/gates.toml $WORK/test/b.txt"
   [] -}
export
rootedPaths : List String -> String -> List String
rootedPaths markers text = flatMap (m => rootedAfter m text) markers

rootedAfter : String -> String -> List String
rootedAfter marker text = match split marker text
  [] => []
  _ :: rest => filterList (/= "") (map pathPrefix rest)

pathPrefix : String -> String
pathPrefix s =
  let isPathChar = c => isIdentChar c || c == '.' || c == '/' || c == '-'
  stringTrimDots (takeWhile isPathChar s)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "filterList" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromChars" false) (mem "split" false) (mem "takeWhile" false))))
(DTypeSig true "stripComments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stripComments" ((PVar "src")) (EApp (EApp (EApp (EVar "stripLines") (EApp (EVar "splitNl") (EVar "src"))) (ELit (LInt 0))) (EVar "Code")))
(DData Private "ScanMode" () ((variant "Code" (ConPos)) (variant "InString" (ConPos)) (variant "InTripleString" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScanMode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Code") (PCon "Code")) () (EVar "True")) (arm (PTuple (PCon "InString") (PCon "InString")) () (EVar "True")) (arm (PTuple (PCon "InTripleString") (PCon "InTripleString")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "stripLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "stripLines" ((PList) PWild PWild) (EListLit))
(DFunDef false "stripLines" ((PCons (PVar "l") (PVar "ls")) (PVar "depth") (PVar "mode")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EVar "mode") (EVar "Code"))) (EApp (EVar "isPlainCode") (EVar "l"))) (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "stripLines") (EVar "ls")) (ELit (LInt 0))) (EVar "Code"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "stripMarkedLine") (EVar "l")) (EVar "ls")) (EVar "depth")) (EVar "mode")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isPlainCode" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPlainCode" ((PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "--"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "l")))))
(DTypeSig false "stripMarkedLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stripMarkedLine" ((PVar "l") (PVar "ls") (PVar "depth") (PVar "mode")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoLet false false (PVar "indent") (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (ELit (LString "  ")) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "stripLine") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "depth")) (EVar "mode")) (arm (PTuple (PVar "kept") (PVar "depth2") (PVar "mode2")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "fromChars") (EVar "kept")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "stripLines") (EVar "ls")) (EVar "depth2")) (EVar "mode2"))))))))
(DTypeSig false "stripLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")))))))
(DFunDef false "stripLine" ((PVar "cs") (PVar "n") (PVar "depth0") (PVar "mode0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "mode")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ETuple (EListLit) (EVar "depth") (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (EVar "InTripleString") (EVar "Code"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "tripleQuote") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "d") (ELit (LChar "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LChar "\""))))) (DoExpr (EIf (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "d") (ELit (LChar "}")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "Code")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "mode") (EVar "Code")) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EApp (EApp (EVar "keepChars") (EListLit (ELit (LChar " ")) (ELit (LChar " ")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EVar "mode"))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "mode") (EVar "InString")) (EVar "tripleQuote")) (EApp (EApp (EVar "keepChars") (EListLit (ELit (LChar "\"")) (ELit (LChar "\"")) (ELit (LChar "\"")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "mode") (EVar "Code")) (EVar "InTripleString") (EVar "Code")))) (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "InTripleString"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "mode") (EVar "Code")) (EVar "InString") (EVar "Code")))) (EIf (EBinOp "==" (EVar "mode") (EVar "InString")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "InString"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (ETuple (EListLit) (EVar "depth") (EVar "Code")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "Code"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "depth0")) (EVar "mode0"))))
(DTypeSig false "keepChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")) (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")))))
(DFunDef false "keepChars" ((PVar "kept") (PTuple (PVar "cs") (PVar "depth") (PVar "mode"))) (ETuple (EBinOp "++" (EVar "kept") (EVar "cs")) (EVar "depth") (EVar "mode")))
(DTypeSig true "charAtOr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Char")))))
(DFunDef false "charAtOr" ((PVar "cs") (PVar "n") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))))
(DTypeSig true "importedModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedModules" ((PList)) (EListLit))
(DFunDef false "importedModules" ((PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EVar "importModuleId") (EVar "l")) (arm (PCon "Some" (PVar "m")) () (EBinOp "::" (EVar "m") (EApp (EVar "importedModules") (EVar "ls")))) (arm (PCon "None") () (EApp (EVar "importedModules") (EVar "ls")))))
(DTypeSig false "importModuleId" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importModuleId" ((PVar "l")) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "afterImportKeyword") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "rest")) (ELit (LInt 0))) (EVar "None") (EBlock (DoLet false false (PVar "id") (EApp (EVar "stringTrimDots") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))) (EVar "rest")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "id")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "id")))))))))
(DTypeSig false "afterImportKeyword" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterImportKeyword" ((PVar "l")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "import "))) (EVar "l")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 7))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "export import "))) (EVar "l")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 14))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")) (ELit (LString "")))))
(DTypeSig false "stringTrimDots" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDots" ((PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "s")) (EApp (EVar "stringTrimDots") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EVar "s")))
(DTypeSig true "shellRootMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "shellRootMarkers" () (EListLit (ELit (LString "ROOT/")) (ELit (LString "ROOT}/"))))
(DTypeSig true "nativeRootMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "nativeRootMarkers" () (EListLit (ELit (LString "root}/")) (ELit (LString "Root ()}/")) (ELit (LString "underRoot \""))))
(DTypeSig true "rootedPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootedPaths" ((PVar "markers") (PVar "text")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "rootedAfter") (EVar "m")) (EVar "text")))) (EVar "markers")))
(DTypeSig false "rootedAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootedAfter" ((PVar "marker") (PVar "text")) (EMatch (EApp (EApp (EVar "split") (EVar "marker")) (EVar "text")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "pathPrefix")) (EVar "rest"))))))
(DTypeSig false "pathPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "isPathChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "/")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))))) (DoExpr (EApp (EVar "stringTrimDots") (EApp (EApp (EVar "takeWhile") (EVar "isPathChar")) (EVar "s"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "filterList" false) (mem "splitNl" false) (mem "startsWith" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromChars" false) (mem "split" false) (mem "takeWhile" false))))
(DTypeSig true "stripComments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "stripComments" ((PVar "src")) (EApp (EApp (EApp (EVar "stripLines") (EApp (EVar "splitNl") (EVar "src"))) (ELit (LInt 0))) (EVar "Code")))
(DData Private "ScanMode" () ((variant "Code" (ConPos)) (variant "InString" (ConPos)) (variant "InTripleString" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScanMode")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Code") (PCon "Code")) () (EVar "True")) (arm (PTuple (PCon "InString") (PCon "InString")) () (EVar "True")) (arm (PTuple (PCon "InTripleString") (PCon "InTripleString")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "stripLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "stripLines" ((PList) PWild PWild) (EListLit))
(DFunDef false "stripLines" ((PCons (PVar "l") (PVar "ls")) (PVar "depth") (PVar "mode")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "==" (EVar "mode") (EVar "Code"))) (EApp (EVar "isPlainCode") (EVar "l"))) (EBinOp "::" (EVar "l") (EApp (EApp (EApp (EVar "stripLines") (EVar "ls")) (ELit (LInt 0))) (EVar "Code"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "stripMarkedLine") (EVar "l")) (EVar "ls")) (EVar "depth")) (EVar "mode")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isPlainCode" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPlainCode" ((PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "l"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "--"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "{-"))) (EVar "l")))))
(DTypeSig false "stripMarkedLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stripMarkedLine" ((PVar "l") (PVar "ls") (PVar "depth") (PVar "mode")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "l"))) (DoLet false false (PVar "indent") (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (ELit (LString "  ")) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "stripLine") (EVar "cs")) (EApp (EVar "arrayLength") (EVar "cs"))) (EVar "depth")) (EVar "mode")) (arm (PTuple (PVar "kept") (PVar "depth2") (PVar "mode2")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "fromChars") (EVar "kept")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "stripLines") (EVar "ls")) (EVar "depth2")) (EVar "mode2"))))))))
(DTypeSig false "stripLine" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ScanMode") (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")))))))
(DFunDef false "stripLine" ((PVar "cs") (PVar "n") (PVar "depth0") (PVar "mode0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "depth") (PVar "mode")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ETuple (EListLit) (EVar "depth") (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (EVar "InTripleString") (EVar "Code"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "tripleQuote") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "d") (ELit (LChar "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "charAtOr") (EVar "cs")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (ELit (LChar "\""))))) (DoExpr (EIf (EBinOp ">" (EVar "depth") (ELit (LInt 0))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "d") (ELit (LChar "}")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "Code")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "mode") (EVar "Code")) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EApp (EApp (EVar "keepChars") (EListLit (ELit (LChar " ")) (ELit (LChar " ")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EVar "mode"))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "mode") (EVar "InString")) (EVar "tripleQuote")) (EApp (EApp (EVar "keepChars") (EListLit (ELit (LChar "\"")) (ELit (LChar "\"")) (ELit (LChar "\"")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "mode") (EVar "Code")) (EVar "InTripleString") (EVar "Code")))) (EIf (EBinOp "==" (EVar "mode") (EVar "InTripleString")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "InTripleString"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EIf (EBinOp "==" (EVar "mode") (EVar "Code")) (EVar "InString") (EVar "Code")))) (EIf (EBinOp "==" (EVar "mode") (EVar "InString")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "InString"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (ETuple (EListLit) (EVar "depth") (EVar "Code")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "d") (ELit (LChar "-")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "Code")) (EApp (EApp (EVar "keepChars") (EListLit (EVar "c"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")) (EVar "Code"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "depth0")) (EVar "mode0"))))
(DTypeSig false "keepChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")) (TyTuple (TyApp (TyCon "List") (TyCon "Char")) (TyCon "Int") (TyCon "ScanMode")))))
(DFunDef false "keepChars" ((PVar "kept") (PTuple (PVar "cs") (PVar "depth") (PVar "mode"))) (ETuple (EBinOp "++" (EVar "kept") (EVar "cs")) (EVar "depth") (EVar "mode")))
(DTypeSig true "charAtOr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Char")))))
(DFunDef false "charAtOr" ((PVar "cs") (PVar "n") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar " "))))
(DTypeSig true "importedModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedModules" ((PList)) (EListLit))
(DFunDef false "importedModules" ((PCons (PVar "l") (PVar "ls"))) (EMatch (EApp (EVar "importModuleId") (EVar "l")) (arm (PCon "Some" (PVar "m")) () (EBinOp "::" (EVar "m") (EApp (EVar "importedModules") (EVar "ls")))) (arm (PCon "None") () (EApp (EVar "importedModules") (EVar "ls")))))
(DTypeSig false "importModuleId" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importModuleId" ((PVar "l")) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "afterImportKeyword") (EVar "l"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "rest")) (ELit (LInt 0))) (EVar "None") (EBlock (DoLet false false (PVar "id") (EApp (EVar "stringTrimDots") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))))) (EVar "rest")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "id")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "id")))))))))
(DTypeSig false "afterImportKeyword" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "afterImportKeyword" ((PVar "l")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "import "))) (EVar "l")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 7))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "export import "))) (EVar "l")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 14))) (EApp (EVar "stringLength") (EVar "l"))) (EVar "l")) (ELit (LString "")))))
(DTypeSig false "stringTrimDots" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringTrimDots" ((PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "."))) (EVar "s")) (EApp (EVar "stringTrimDots") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (EVar "s"))) (EVar "s")))
(DTypeSig true "shellRootMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "shellRootMarkers" () (EListLit (ELit (LString "ROOT/")) (ELit (LString "ROOT}/"))))
(DTypeSig true "nativeRootMarkers" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "nativeRootMarkers" () (EListLit (ELit (LString "root}/")) (ELit (LString "Root ()}/")) (ELit (LString "underRoot \""))))
(DTypeSig true "rootedPaths" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootedPaths" ((PVar "markers") (PVar "text")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "rootedAfter") (EVar "m")) (EVar "text")))) (EVar "markers")))
(DTypeSig false "rootedAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rootedAfter" ((PVar "marker") (PVar "text")) (EMatch (EApp (EApp (EVar "split") (EVar "marker")) (EVar "text")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "pathPrefix")) (EVar "rest"))))))
(DTypeSig false "pathPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathPrefix" ((PVar "s")) (EBlock (DoLet false false (PVar "isPathChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isIdentChar") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "/")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))))) (DoExpr (EApp (EVar "stringTrimDots") (EApp (EApp (EVar "takeWhile") (EVar "isPathChar")) (EVar "s"))))))
