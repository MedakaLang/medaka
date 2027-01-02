# META
source_lines=203
stages=DESUGAR,MARK
# SOURCE
-- What to say of an import that names no module: the module it is likely to mean,
-- what an `import a.b` was read as, and the modules there are.

import support.path.{canonicalOrSelf}
import frontend.ast.{Decl(..), UsePath(..)}
import frontend.visibility.{useModId}
import frontend.resolve_suggest.{nearestAmong}
import string as Str
import list.{dropEnd, last}
import support.util.{
  anyList,
  contains,
  orElseOpt,
  startsWith,
  endsWith,
  joinDot,
  joinWith,
  sortUniqS,
}

import driver.module_path.{fileOfModuleId, isImportSegment, joinSlash}

-- What to add to "unknown module: [mid]" when the import that named it is
-- `import a.b` and one of [roots] holds a directory `a`: the form reads the
-- module `a.b` first, so the miss is of a module under `a/`.
export
nestedImportNote : List String -> String -> List Decl -> <IO> String
nestedImportNote roots mid decls = match dottedImportOf mid decls
  Some ns if holdsModules mid roots =>
    let whole = joinDot ns
    "; `import \{whole}` reads the module `\{whole}`, or else the name `\{optionOr "" (last ns)}` from a module `\{mid}`, and there is neither: `\{mid}` is a directory of modules"
  _ => ""

-- The name the import that missed module [mid] writes: `a.b` of `import a.b`,
-- which was read as the name `b` of a module `a` once no module `a.b` was found.
export
importWritten : String -> List Decl -> String
importWritten mid decls = option mid joinDot (dottedImportOf mid decls)

-- The segments of the first `import a.b` whose module is [mid].
dottedImportOf : String -> List Decl -> Option (List String)
dottedImportOf _ [] = None
dottedImportOf mid ((DUse _ (path@(UseName (ns@(_ :: _ :: _)))) _) :: rest) =
  if useModId path == mid then Some ns else dottedImportOf mid rest
dottedImportOf mid ((DAttrib _ d) :: rest) = dottedImportOf mid (d :: rest)
dottedImportOf mid (_ :: rest) = dottedImportOf mid rest

holdsModules : String -> List String -> <IO> Bool
holdsModules mid roots =
  any (root => isOk (listDir "\{root}/\{joinSlash (Str.split "." mid)}")) roots

-- The importable modules of the stdlib, sorted, for the "available modules"
-- help of an unknown module: `crypto/hmac.mdk` is `crypto.hmac`, and `core` and
-- `runtime` are left out, since no import writes them.  The project's own files
-- are not listed.
export
availableModuleIds : String -> <IO> List String
availableModuleIds stdlibDir =
  sortUniqS (moduleIdsUnder ["core", "runtime"] stdlibDir "")

-- The module ids under `dir`, each spelled with `prefix` in front, leaving out
-- the module names in [hidden] at any depth.  An entry that is neither a `.mdk`
-- file nor a listable directory contributes nothing.
export
moduleIdsUnder : List String -> String -> String -> <IO> List String
moduleIdsUnder hidden dir prefix = match listDir dir
  Err _ => []
  Ok entries => entryModuleIds hidden dir prefix entries

entryModuleIds : List String ->
  String ->
  String ->
  List String ->
  <IO> List String
entryModuleIds hidden dir prefix xs0 = go xs0
  where
    go [] = []
    go (name :: rest) =
      let here = match mdkBaseName hidden name
        Some base => ["\{prefix}\{base}"]
        None =>
          if startsWith "." name then
            []
          else
            moduleIdsUnder hidden "\{dir}/\{name}" "\{prefix}\{name}."
      here ++ go rest

-- `foo.mdk` -> `Some "foo"`; dotfiles, non-`.mdk` entries, the names in
-- [hidden], and a `*_test.mdk` sibling (a module's tests, never an import to
-- suggest) are dropped.
mdkBaseName : List String -> String -> Option String
mdkBaseName hidden name =
  if endsWith ".mdk" name && not (startsWith "." name) then
    let base = stringSlice 0 (stringLength name - 4) name
    if contains base hidden || endsWith "_test" base then None else Some base
  else
    None

-- The import that names, from the directory [root] of a package, what the import
-- [written] would read beside the importing file in [dir], and the directory on the way
-- whose name no import can write, if there is one.  [mid] is the module [written] reads:
-- `a` of an `import a.b` that takes the name `b`.  `None` when [dir] is [root], or
-- there is no such file.
export
spellingFromRoot : String ->
  String ->
  String ->
  String ->
  <IO> Option (String, Option String)
spellingFromRoot root dir mid written = do
  below <- Str.stripPrefix "\{canonicalOrSelf root}/" (canonicalOrSelf dir)
  let way = Str.split "/" below
  if any (m => fileExists (fileOfModuleId dir m)) [written, mid] then
    Some (joinDot (way ++ [written]), find (s => not (isImportSegment s)) way)
  else
    None

-- What to say of an import `spellingFromRoot` has an answer for.
export
fromRootText : String -> (String, Option String) -> String
fromRootText _ (spelled, None) =
  "an import starts at the directory of medaka.toml, not of this file: write `import \{spelled}`"
fromRootText written (_, Some dir) =
  "an import starts at the directory of medaka.toml, and no import can write the directory `\{dir}` on the way to the `\{written}` beside this file: rename `\{dir}` to an identifier, or put a medaka.toml beside this file to make its directory a project of its own"

-- What to say of [written], an import of the module [mid] nothing answers, in a file in
-- the directory [here] of the project at [projectRoot], `None` for a text of no project:
-- how the project spells the file beside it, else the module it is likely to mean, else,
-- for a dotted name under no directory of the standard library, where that module was
-- looked for.
-- `None` leaves the list of the standard library's modules to say.
export
missingModuleHelp : Option String ->
  Option String ->
  Option String ->
  String ->
  String ->
  <IO> Option String
missingModuleHelp projectRoot here stdlibDir mid written =
  let beside = do
    root <- projectRoot
    dir <- here
    spellingFromRoot root dir mid written
  match beside
    Some found => Some (fromRootText written found)
    None => nearModuleHelp projectRoot stdlibDir written

nearModuleHelp : Option String -> Option String -> String -> <IO> Option String
nearModuleHelp projectRoot stdlibDir written =
  let ids = option [] availableModuleIds stdlibDir
  match nearModule projectRoot ids written
    Some near => Some "did you mean `\{near}`?"
    None => match Str.split "." written
      top :: _ :: _ if isSome projectRoot
        && not (anyList (startsWith "\{top}.") ids) =>
        Some
          "this project has no file `\{joinSlash (Str.split "." written)}.mdk`, and no dependency `\{top}` that holds one"
      _ => None

-- The nearest module beside the place [written] names in the project, or the
-- one of the standard library it spells as another language does, as `HashMap`
-- or `Data.List`, or nearly.
nearModule : Option String -> List String -> String -> <IO> Option String
nearModule projectRoot ids written =
  let segments = Str.split "." written
  let bare = plainName (optionOr written (last segments))
  let inside = dropEnd 1 segments
  let entries = root => resultOr [] (listDir (joinSlash (root :: inside)))
  let beside =
    filterMap (mdkBaseName []) (sortUniqS (option [] entries projectRoot))
  match nearName beside (optionOr written (last segments))
    Some base => Some (joinDot (inside ++ [base]))
    None =>
      orElseOpt
        (find (id => plainName id == bare) ids)
        (nearestAmong ids written)

-- The name of [names] that is [written] in other capitals, else the nearest.
nearName : List String -> String -> Option String
nearName names written =
  orElseOpt
    (find (n => plainName n == plainName written) names)
    (nearestAmong names written)

-- A module's name without its capitals and underscores: `HashMap` and
-- `hash_map` are one module's in two languages.
plainName : String -> String
plainName name = Str.toLower (Str.replaceAll "_" "" name)

-- The stdlib's modules as the help of a diagnostic lists them, "available modules:
-- array, list, map"; "" when the stdlib directory cannot be read.
export
availableModulesText : String -> <IO> String
availableModulesText stdlibDir = match availableModuleIds stdlibDir
  [] => ""
  ids => stringConcat ["available modules: ", joinWith ", " ids]

-- `availableModulesText` as what follows "unknown module: <id>" on one line.
export
availableModulesHint : String -> <IO> String
availableModulesHint stdlibDir = match availableModulesText stdlibDir
  "" => ""
  txt => "; " ++ txt
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "nearestAmong" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "dropEnd" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "orElseOpt" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "isImportSegment" false) (mem "joinSlash" false))))
(DTypeSig true "nestedImportNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "nestedImportNote" ((PVar "roots") (PVar "mid") (PVar "decls")) (EMatch (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls")) (arm (PCon "Some" (PVar "ns")) ((GBool (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "roots")))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "joinDot") (EVar "ns"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "` reads the module `"))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "`, or else the name `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))) (ELit (LString "` from a module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`, and there is neither: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is a directory of modules")))))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "importWritten" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "importWritten" ((PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "option") (EVar "mid")) (EVar "joinDot")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls"))))
(DTypeSig false "dottedImportOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dottedImportOf" (PWild (PList)) (EVar "None"))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DUse" PWild (PAs "path" (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) PWild) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "ns")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest")))
(DTypeSig false "holdsModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsModules" ((PVar "mid") (PVar "roots")) (EApp (EApp (EVar "any") (ELam ((PVar "root")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "mid"))))) (ELit (LString ""))))))) (EVar "roots")))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig true "moduleIdsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleIdsUnder" ((PVar "hidden") (PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "hidden")) (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "entryModuleIds" ((PVar "hidden") (PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "mdkBaseName") (EVar "hidden")) (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EApp (EVar "moduleIdsUnder") (EVar "hidden")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mdkBaseName" ((PVar "hidden") (PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "base")) (EVar "hidden")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "spellingFromRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "spellingFromRoot" ((PVar "root") (PVar "dir") (PVar "mid") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "root")))) (ELit (LString "/")))) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "below")) (ELet false (PVar "way") (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "dir")) (EVar "m"))))) (EListLit (EVar "written") (EVar "mid"))) (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EBinOp "++" (EVar "way") (EListLit (EVar "written")))) (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "s"))))) (EVar "way")))) (EVar "None"))))))
(DTypeSig true "fromRootText" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "fromRootText" (PWild (PTuple (PVar "spelled") (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "an import starts at the directory of medaka.toml, not of this file: write `import ")) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "`"))))
(DFunDef false "fromRootText" ((PVar "written") (PTuple PWild (PCon "Some" (PVar "dir")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an import starts at the directory of medaka.toml, and no import can write the directory `")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` on the way to the `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` beside this file: rename `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` to an identifier, or put a medaka.toml beside this file to make its directory a project of its own"))))
(DTypeSig true "missingModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "missingModuleHelp" ((PVar "projectRoot") (PVar "here") (PVar "stdlibDir") (PVar "mid") (PVar "written")) (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "$core.andThen") (EVar "projectRoot")) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EVar "here")) (ELam ((PVar "dir")) (EApp (EApp (EApp (EApp (EVar "spellingFromRoot") (EVar "root")) (EVar "dir")) (EVar "mid")) (EVar "written"))))))) (DoExpr (EMatch (EVar "beside") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EApp (EApp (EVar "fromRootText") (EVar "written")) (EVar "found")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "nearModuleHelp") (EVar "projectRoot")) (EVar "stdlibDir")) (EVar "written")))))))
(DTypeSig false "nearModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModuleHelp" ((PVar "projectRoot") (PVar "stdlibDir") (PVar "written")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "availableModuleIds")) (EVar "stdlibDir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "nearModule") (EVar "projectRoot")) (EVar "ids")) (EVar "written")) (arm (PCon "Some" (PVar "near")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "near"))) (ELit (LString "`?"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written")) (arm (PCons (PVar "top") (PCons PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "projectRoot")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "."))))) (EVar "ids")))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this project has no file `")) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written"))))) (ELit (LString ".mdk`, and no dependency `"))) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "` that holds one"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "nearModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModule" ((PVar "projectRoot") (PVar "ids") (PVar "written")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written"))) (DoLet false false (PVar "bare") (EApp (EVar "plainName") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments"))))) (DoLet false false (PVar "inside") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "segments"))) (DoLet false false (PVar "entries") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EApp (EVar "joinSlash") (EBinOp "::" (EVar "root") (EVar "inside"))))))) (DoLet false false (PVar "beside") (EApp (EApp (EVar "filterMap") (EApp (EVar "mdkBaseName") (EListLit))) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "entries")) (EVar "projectRoot"))))) (DoExpr (EMatch (EApp (EApp (EVar "nearName") (EVar "beside")) (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments")))) (arm (PCon "Some" (PVar "base")) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EBinOp "++" (EVar "inside") (EListLit (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "find") (ELam ((PVar "id")) (EBinOp "==" (EApp (EVar "plainName") (EVar "id")) (EVar "bare")))) (EVar "ids"))) (EApp (EApp (EVar "nearestAmong") (EVar "ids")) (EVar "written"))))))))
(DTypeSig false "nearName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearName" ((PVar "names") (PVar "written")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "find") (ELam ((PVar "n")) (EBinOp "==" (EApp (EVar "plainName") (EVar "n")) (EApp (EVar "plainName") (EVar "written"))))) (EVar "names"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "written"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "name")) (EApp (EVar "Str.toLower") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "name"))))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "nearestAmong" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "dropEnd" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "orElseOpt" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("driver" "module_path") ((mem "fileOfModuleId" false) (mem "isImportSegment" false) (mem "joinSlash" false))))
(DTypeSig true "nestedImportNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "nestedImportNote" ((PVar "roots") (PVar "mid") (PVar "decls")) (EMatch (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls")) (arm (PCon "Some" (PVar "ns")) ((GBool (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "roots")))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "joinDot") (EVar "ns"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "` reads the module `"))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "`, or else the name `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))) (ELit (LString "` from a module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`, and there is neither: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is a directory of modules")))))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "importWritten" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "importWritten" ((PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "option") (EVar "mid")) (EVar "joinDot")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls"))))
(DTypeSig false "dottedImportOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dottedImportOf" (PWild (PList)) (EVar "None"))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DUse" PWild (PAs "path" (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) PWild) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "ns")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest")))
(DTypeSig false "holdsModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsModules" ((PVar "mid") (PVar "roots")) (EApp (EApp (EDictApp "any") (ELam ((PVar "root")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "mid"))))) (ELit (LString ""))))))) (EVar "roots")))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig true "moduleIdsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleIdsUnder" ((PVar "hidden") (PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "hidden")) (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "entryModuleIds" ((PVar "hidden") (PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "mdkBaseName") (EVar "hidden")) (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EApp (EVar "moduleIdsUnder") (EVar "hidden")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mdkBaseName" ((PVar "hidden") (PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "base")) (EVar "hidden")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "spellingFromRoot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "spellingFromRoot" ((PVar "root") (PVar "dir") (PVar "mid") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "root")))) (ELit (LString "/")))) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "below")) (ELet false (PVar "way") (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "dir")) (EVar "m"))))) (EListLit (EVar "written") (EVar "mid"))) (EApp (EVar "Some") (ETuple (EApp (EVar "joinDot") (EBinOp "++" (EVar "way") (EListLit (EVar "written")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "s"))))) (EVar "way")))) (EVar "None"))))))
(DTypeSig true "fromRootText" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "fromRootText" (PWild (PTuple (PVar "spelled") (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "an import starts at the directory of medaka.toml, not of this file: write `import ")) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "`"))))
(DFunDef false "fromRootText" ((PVar "written") (PTuple PWild (PCon "Some" (PVar "dir")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "an import starts at the directory of medaka.toml, and no import can write the directory `")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` on the way to the `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` beside this file: rename `"))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "` to an identifier, or put a medaka.toml beside this file to make its directory a project of its own"))))
(DTypeSig true "missingModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "missingModuleHelp" ((PVar "projectRoot") (PVar "here") (PVar "stdlibDir") (PVar "mid") (PVar "written")) (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "$core.andThen") (EVar "projectRoot")) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EVar "here")) (ELam ((PVar "dir")) (EApp (EApp (EApp (EApp (EVar "spellingFromRoot") (EVar "root")) (EVar "dir")) (EVar "mid")) (EVar "written"))))))) (DoExpr (EMatch (EVar "beside") (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EApp (EApp (EVar "fromRootText") (EVar "written")) (EVar "found")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "nearModuleHelp") (EVar "projectRoot")) (EVar "stdlibDir")) (EVar "written")))))))
(DTypeSig false "nearModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModuleHelp" ((PVar "projectRoot") (PVar "stdlibDir") (PVar "written")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "availableModuleIds")) (EVar "stdlibDir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "nearModule") (EVar "projectRoot")) (EVar "ids")) (EVar "written")) (arm (PCon "Some" (PVar "near")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "near"))) (ELit (LString "`?"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written")) (arm (PCons (PVar "top") (PCons PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "projectRoot")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "."))))) (EVar "ids")))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this project has no file `")) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written"))))) (ELit (LString ".mdk`, and no dependency `"))) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "` that holds one"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "nearModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModule" ((PVar "projectRoot") (PVar "ids") (PVar "written")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "written"))) (DoLet false false (PVar "bare") (EApp (EVar "plainName") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments"))))) (DoLet false false (PVar "inside") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "segments"))) (DoLet false false (PVar "entries") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EApp (EVar "joinSlash") (EBinOp "::" (EVar "root") (EVar "inside"))))))) (DoLet false false (PVar "beside") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "mdkBaseName") (EListLit))) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "entries")) (EVar "projectRoot"))))) (DoExpr (EMatch (EApp (EApp (EVar "nearName") (EVar "beside")) (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments")))) (arm (PCon "Some" (PVar "base")) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EBinOp "++" (EVar "inside") (EListLit (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EDictApp "find") (ELam ((PVar "id")) (EBinOp "==" (EApp (EVar "plainName") (EVar "id")) (EVar "bare")))) (EVar "ids"))) (EApp (EApp (EVar "nearestAmong") (EVar "ids")) (EVar "written"))))))))
(DTypeSig false "nearName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearName" ((PVar "names") (PVar "written")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EDictApp "find") (ELam ((PVar "n")) (EBinOp "==" (EApp (EVar "plainName") (EVar "n")) (EApp (EVar "plainName") (EVar "written"))))) (EVar "names"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "written"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "name")) (EApp (EVar "Str.toLower") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "name"))))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
