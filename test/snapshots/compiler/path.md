# META
source_lines=207
stages=DESUGAR,MARK
# SOURCE
-- Compiler-private POSIX-"/" path string operations: dirOf / baseOf, chopExt,
-- joinPath, stripMdk and modIdOf, shared by the module-entry mains and the
-- build/test drivers. stdlib/path.mdk is the general path library (dirname,
-- basename, extname, normalize); these helpers cover only what the compiler
-- itself calls, the one canonicalizing helper, and `hostText`, the host's error
-- text without its token for a message the CLI prints.

import fs.{errCode}
import hash_map.{HashMap, new, get, insertInPlace}

-- dirname: the path up to (not including) the final "/"; "." if none.
export
dirOf : String -> String
dirOf path = match stringLastIndexOf "/" path
  Some i => stringSlice 0 i path
  None => "."

-- basename: the text after the final "/" (whole string if none).
export
baseOf : String -> String
baseOf path = match stringLastIndexOf "/" path
  Some i => stringSlice (i + 1) (stringLength path) path
  None => path

-- Alias of baseOf (kept for call sites that read more naturally as baseName).
export
baseName : String -> String
baseName path = baseOf path

-- Drop a trailing ".ext" from the basename (no-op if the dot is before a "/").
export
chopExt : String -> String
chopExt path = match stringLastIndexOf "." path
  Some d => match stringLastIndexOf "/" path
    Some s => if s > d then path else stringSlice 0 d path
    None => stringSlice 0 d path
  None => path

export
joinPath : String -> String -> String
joinPath a b = "\{a}/\{b}"

{- | [path] as an argument another program reads as a path: `./` goes before
   one whose first character would make it an option (`-`) or, to a compiler
   driver, a file of more arguments (`@`).

   > asArgument "@out"
   "./@out"

   > asArgument "-o"
   "./-o"

   > asArgument "out/@x"
   "out/@x" -}
export
asArgument : String -> String
asArgument path =
  if stringStartsWith "@" path || stringStartsWith "-" path then
    "./\{path}"
  else
    path

-- The real paths found while a load is under way (`realPathsOnce`), each under
-- the path that was asked for; `None` outside one.
realPathsFound : Ref (Option (HashMap String String))
realPathsFound = Ref None

-- The real path of `path`, or `path` itself when it has none.  Inside
-- `realPathsOnce` a path that has one is asked of the host once.
export
canonicalOrSelf : (path : String) -> <FileRead path> String
canonicalOrSelf path = match !realPathsFound
  None => resultOr path (canonicalizePath path)
  Some found => match get path found
    Some real => real
    None => match canonicalizePath path
      Ok real =>
        insertInPlace path real found
        real
      Err _ => path

-- Run [body], the load of a program, asking the host for the real path of each
-- path once.  A load walks one state of the file system, and asks for the real
-- path of a root and of a module's file at every import that reaches them.
-- A path that has no real path is asked for again: the load may create it.
-- Nothing is kept past [body], so a process that loads again sees the file
-- system as it is then.
export
realPathsOnce : (Unit -> <e> a) -> <e> a
realPathsOnce body = match !realPathsFound
  Some _ => body ()
  None =>
    realPathsFound := Some (new ())
    let out = body ()
    realPathsFound := None
    out

-- The host's own text of an fs or net `Err`, without its leading error token,
-- for a message the CLI prints as its own (`medaka check x.mdk` on a missing
-- file says `No such file or directory`).  `fs.errCode` is the one parser of
-- the token (`TOKEN: text`); a string without a token comes back unchanged.
-- A string a PROGRAM receives as an `Err` keeps its token, so this is for CLI
-- rendering only.
export
hostText : String -> String
hostText e = match errCode e
  "" => e
  code => stringSlice (stringLength code + 2) (stringLength e) e

-- `hostText` for a message the CLI prints after `path` itself: a host `Err`
-- names the path it failed on (`ENOENT: <path>: <text>`), and the CLI's own
-- `<path>: ` would otherwise say it twice.
export
hostTextAt : String -> String -> String
hostTextAt path e =
  let text = hostText e
  let named = "\{path}: "
  if stringStartsWith named text then
    stringSlice (stringLength named) (stringLength text) text
  else
    text

-- The CLI's one-line refusal for a path it cannot use: `label path: host text`,
-- the host text as `hostTextAt` gives it.
export
pathFailure : String -> String -> String -> String
pathFailure label path e = "\{label} \{path}: \{hostTextAt path e}"

-- The medaka cache directory, from the values of `MEDAKA_CACHE_DIR`,
-- `XDG_CACHE_HOME` and `HOME` as `getEnv` gives them, a variable set to the
-- empty string counting as unset: the first as given, else `medaka` under the
-- second, else `.cache/medaka` under the third, else `None`.  The object cache
-- and the package cache both live here.
-- > cacheRootOf (Some "/c") (Some "/x") (Some "/h")
-- Some "/c"
-- > cacheRootOf (Some "") (Some "/x") (Some "/h")
-- Some "/x/medaka"
-- > cacheRootOf None None (Some "/h")
-- Some "/h/.cache/medaka"
-- > cacheRootOf None (Some "") (Some "")
-- None
export
cacheRootOf : Option String -> Option String -> Option String -> Option String
cacheRootOf explicit xdg home = match (
  nonEmpty explicit,
  nonEmpty xdg,
  nonEmpty home,
)
  (Some dir, _, _) => Some dir
  (_, Some base, _) => Some (joinPath base "medaka")
  (_, _, Some user) => Some (joinPath user ".cache/medaka")
  _ => None

nonEmpty : Option String -> Option String
nonEmpty (Some "") = None
nonEmpty value = value

-- Drop a trailing ".mdk".
export
stripMdk : String -> String
stripMdk s =
  let n = stringLength s
  if n >= 4 && stringSlice (n - 4) n s == ".mdk" then
    stringSlice 0 (n - 4) s
  else
    s

-- A file's basename with the ".mdk" extension stripped.  Not a loader module id
-- (no root, no collision rule): it labels the files a harness entry reads in
-- `compiler/entries/resolve_modules_main.mdk`, which loads no graph.
export
modIdOf : String -> String
modIdOf path = stripMdk (baseName path)

-- The path that leads from the directory [from] to [to], both canonical
-- absolute paths: one `..` for each directory of [from] below their common
-- prefix, then the rest of [to]; `./` leads a path that goes only downward.
export
relativeBetween : String -> String -> String
relativeBetween from to = relativeFrom (pathSegments from) (pathSegments to)

relativeFrom : List String -> List String -> String
relativeFrom (f :: fs) (t :: ts)
  | f == t = relativeFrom fs ts
relativeFrom [] [] = "."
relativeFrom [] ts = "./" ++ joinSegments ts
relativeFrom fs ts = joinSegments (map (_ => "..") fs ++ ts)

joinSegments : List String -> String
joinSegments [] = ""
joinSegments [s] = s
joinSegments (s :: rest) = "\{s}/\{joinSegments rest}"

-- The non-empty segments of a `/`-separated path, as stdlib `path.segments`
-- gives them.  `import path` from this module names this module, not the
-- stdlib's, so that function cannot be imported here.
pathSegments : String -> List String
-- lint-disable-next-line rule-stdlib-reimpl
pathSegments path = match stringIndexOf "/" path
  Some i =>
    keepSegment (stringSlice 0 i path)
      ++ pathSegments (stringSlice (i + 1) (stringLength path) path)
  None => keepSegment path

keepSegment : String -> List String
keepSegment "" = []
keepSegment s = [s]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DTypeSig true "dirOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirOf" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (arm (PCon "None") () (ELit (LString ".")))))
(DTypeSig true "baseOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseOf" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig true "baseName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseName" ((PVar "path")) (EApp (EVar "baseOf") (EVar "path")))
(DTypeSig true "chopExt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "chopExt" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "path")) (arm (PCon "Some" (PVar "d")) () (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EIf (EBinOp ">" (EVar "s") (EVar "d")) (EVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "path"))))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig true "joinPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPath" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DTypeSig true "asArgument" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asArgument" ((PVar "path")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "@"))) (EVar "path")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "-"))) (EVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig false "realPathsFound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "realPathsFound" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "canonicalOrSelf" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "String"))))
(DFunDef false "canonicalOrSelf" ((PVar "path")) (EMatch (EUnOp "!" (EVar "realPathsFound")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (EVar "path")) (EApp (EVar "canonicalizePath") (EVar "path")))) (arm (PCon "Some" (PVar "found")) () (EMatch (EApp (EApp (EVar "get") (EVar "path")) (EVar "found")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "path")) (EVar "real")) (EVar "found"))) (DoExpr (EVar "real")))) (arm (PCon "Err" PWild) () (EVar "path"))))))))
(DTypeSig true "realPathsOnce" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "realPathsOnce" ((PVar "body")) (EMatch (EUnOp "!" (EVar "realPathsFound")) (arm (PCon "Some" PWild) () (EApp (EVar "body") (ELit LUnit))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "realPathsFound")) (EApp (EVar "Some") (EApp (EVar "new") (ELit LUnit))))) (DoLet false false (PVar "out") (EApp (EVar "body") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "realPathsFound")) (EVar "None"))) (DoExpr (EVar "out"))))))
(DTypeSig true "hostText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostText" ((PVar "e")) (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "")) () (EVar "e")) (arm (PVar "code") () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "code")) (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "e"))) (EVar "e")))))
(DTypeSig true "hostTextAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "hostTextAt" ((PVar "path") (PVar "e")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "hostText") (EVar "e"))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (DoExpr (EIf (EApp (EApp (EVar "stringStartsWith") (EVar "named")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "named"))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text")) (EVar "text")))))
(DTypeSig true "pathFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "pathFailure" ((PVar "label") (PVar "path") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "cacheRootOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "cacheRootOf" ((PVar "explicit") (PVar "xdg") (PVar "home")) (EMatch (ETuple (EApp (EVar "nonEmpty") (EVar "explicit")) (EApp (EVar "nonEmpty") (EVar "xdg")) (EApp (EVar "nonEmpty") (EVar "home"))) (arm (PTuple (PCon "Some" (PVar "dir")) PWild PWild) () (EApp (EVar "Some") (EVar "dir"))) (arm (PTuple PWild (PCon "Some" (PVar "base")) PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "base")) (ELit (LString "medaka"))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "user"))) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "user")) (ELit (LString ".cache/medaka"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "nonEmpty" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nonEmpty" ((PCon "Some" (PLit (LString "")))) (EVar "None"))
(DFunDef false "nonEmpty" ((PVar "value")) (EVar "value"))
(DTypeSig true "stripMdk" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripMdk" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 4)))) (EVar "n")) (EVar "s")) (ELit (LString ".mdk")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 4)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "modIdOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "modIdOf" ((PVar "path")) (EApp (EVar "stripMdk") (EApp (EVar "baseName") (EVar "path"))))
(DTypeSig true "relativeBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeBetween" ((PVar "from") (PVar "to")) (EApp (EApp (EVar "relativeFrom") (EApp (EVar "pathSegments") (EVar "from"))) (EApp (EVar "pathSegments") (EVar "to"))))
(DTypeSig false "relativeFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "relativeFrom" ((PCons (PVar "f") (PVar "fs")) (PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "f") (EVar "t")) (EApp (EApp (EVar "relativeFrom") (EVar "fs")) (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "relativeFrom" ((PList) (PList)) (ELit (LString ".")))
(DFunDef false "relativeFrom" ((PList) (PVar "ts")) (EBinOp "++" (ELit (LString "./")) (EApp (EVar "joinSegments") (EVar "ts"))))
(DFunDef false "relativeFrom" ((PVar "fs") (PVar "ts")) (EApp (EVar "joinSegments") (EBinOp "++" (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LString "..")))) (EVar "fs")) (EVar "ts"))))
(DTypeSig false "joinSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSegments" ((PList)) (ELit (LString "")))
(DFunDef false "joinSegments" ((PList (PVar "s"))) (EVar "s"))
(DFunDef false "joinSegments" ((PCons (PVar "s") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSegments") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "pathSegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathSegments" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EApp (EVar "keepSegment") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (EApp (EVar "pathSegments") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "keepSegment") (EVar "path")))))
(DTypeSig false "keepSegment" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keepSegment" ((PLit (LString ""))) (EListLit))
(DFunDef false "keepSegment" ((PVar "s")) (EListLit (EVar "s")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DTypeSig true "dirOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirOf" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (arm (PCon "None") () (ELit (LString ".")))))
(DTypeSig true "baseOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseOf" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig true "baseName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baseName" ((PVar "path")) (EApp (EVar "baseOf") (EVar "path")))
(DTypeSig true "chopExt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "chopExt" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "path")) (arm (PCon "Some" (PVar "d")) () (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "s")) () (EIf (EBinOp ">" (EVar "s") (EVar "d")) (EVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "d")) (EVar "path"))))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig true "joinPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPath" ((PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DTypeSig true "asArgument" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asArgument" ((PVar "path")) (EIf (EBinOp "||" (EApp (EApp (EVar "stringStartsWith") (ELit (LString "@"))) (EVar "path")) (EApp (EApp (EVar "stringStartsWith") (ELit (LString "-"))) (EVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig false "realPathsFound" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")))))
(DFunDef false "realPathsFound" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "canonicalOrSelf" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "String"))))
(DFunDef false "canonicalOrSelf" ((PVar "path")) (EMatch (EUnOp "!" (EVar "realPathsFound")) (arm (PCon "None") () (EApp (EApp (EVar "resultOr") (EVar "path")) (EApp (EVar "canonicalizePath") (EVar "path")))) (arm (PCon "Some" (PVar "found")) () (EMatch (EApp (EApp (EVar "get") (EVar "path")) (EVar "found")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EMatch (EApp (EVar "canonicalizePath") (EVar "path")) (arm (PCon "Ok" (PVar "real")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "path")) (EVar "real")) (EVar "found"))) (DoExpr (EVar "real")))) (arm (PCon "Err" PWild) () (EVar "path"))))))))
(DTypeSig true "realPathsOnce" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyVar "a"))))
(DFunDef false "realPathsOnce" ((PVar "body")) (EMatch (EUnOp "!" (EVar "realPathsFound")) (arm (PCon "Some" PWild) () (EApp (EVar "body") (ELit LUnit))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "realPathsFound")) (EApp (EVar "Some") (EApp (EVar "new") (ELit LUnit))))) (DoLet false false (PVar "out") (EApp (EVar "body") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "realPathsFound")) (EVar "None"))) (DoExpr (EVar "out"))))))
(DTypeSig true "hostText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "hostText" ((PVar "e")) (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "")) () (EVar "e")) (arm (PVar "code") () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EApp (EVar "stringLength") (EVar "code")) (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "e"))) (EVar "e")))))
(DTypeSig true "hostTextAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "hostTextAt" ((PVar "path") (PVar "e")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "hostText") (EVar "e"))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (DoExpr (EIf (EApp (EApp (EVar "stringStartsWith") (EVar "named")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "named"))) (EApp (EVar "stringLength") (EVar "text"))) (EVar "text")) (EVar "text")))))
(DTypeSig true "pathFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "pathFailure" ((PVar "label") (PVar "path") (PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "cacheRootOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "cacheRootOf" ((PVar "explicit") (PVar "xdg") (PVar "home")) (EMatch (ETuple (EApp (EVar "nonEmpty") (EVar "explicit")) (EApp (EVar "nonEmpty") (EVar "xdg")) (EApp (EVar "nonEmpty") (EVar "home"))) (arm (PTuple (PCon "Some" (PVar "dir")) PWild PWild) () (EApp (EVar "Some") (EVar "dir"))) (arm (PTuple PWild (PCon "Some" (PVar "base")) PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "base")) (ELit (LString "medaka"))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "user"))) () (EApp (EVar "Some") (EApp (EApp (EVar "joinPath") (EVar "user")) (ELit (LString ".cache/medaka"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "nonEmpty" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nonEmpty" ((PCon "Some" (PLit (LString "")))) (EVar "None"))
(DFunDef false "nonEmpty" ((PVar "value")) (EVar "value"))
(DTypeSig true "stripMdk" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripMdk" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 4))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 4)))) (EVar "n")) (EVar "s")) (ELit (LString ".mdk")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 4)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "modIdOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "modIdOf" ((PVar "path")) (EApp (EVar "stripMdk") (EApp (EVar "baseName") (EVar "path"))))
(DTypeSig true "relativeBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeBetween" ((PVar "from") (PVar "to")) (EApp (EApp (EVar "relativeFrom") (EApp (EVar "pathSegments") (EVar "from"))) (EApp (EVar "pathSegments") (EVar "to"))))
(DTypeSig false "relativeFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "relativeFrom" ((PCons (PVar "f") (PVar "fs")) (PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "f") (EVar "t")) (EApp (EApp (EVar "relativeFrom") (EVar "fs")) (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "relativeFrom" ((PList) (PList)) (ELit (LString ".")))
(DFunDef false "relativeFrom" ((PList) (PVar "ts")) (EBinOp "++" (ELit (LString "./")) (EApp (EVar "joinSegments") (EVar "ts"))))
(DFunDef false "relativeFrom" ((PVar "fs") (PVar "ts")) (EApp (EVar "joinSegments") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LString "..")))) (EVar "fs")) (EVar "ts"))))
(DTypeSig false "joinSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSegments" ((PList)) (ELit (LString "")))
(DFunDef false "joinSegments" ((PList (PVar "s"))) (EVar "s"))
(DFunDef false "joinSegments" ((PCons (PVar "s") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSegments") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "pathSegments" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathSegments" ((PVar "path")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EApp (EVar "keepSegment") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "path"))) (EApp (EVar "pathSegments") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "path"))) (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "keepSegment") (EVar "path")))))
(DTypeSig false "keepSegment" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "keepSegment" ((PLit (LString ""))) (EListLit))
(DFunDef false "keepSegment" ((PVar "s")) (EListLit (EVar "s")))
